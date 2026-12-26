# Which page of the statement each extracted transaction is printed on, for the review. Worked out
# from the document's text (its text layer, or local OCR of a scan) by looking for the amount and,
# when several pages print it or a page couldn't be read, the description. A transaction that can't
# be placed on one page gets none: a wrong page is worse than no page.
class PdfImport::SourcePages
  # A number with an amount's decimals: 1,23,456.78, 1,234.56, 1.234,56, 1 234,56 or 12.50.
  AMOUNT = /(?<![\d.,])\d{1,2}(?:,\d{2})+,\d{3}\.\d{2}(?!\d)|(?<![\d.,])\d{1,3}(?:[., '’\u00A0\u202F]\d{3})*[.,]\d{2}(?!\d)|(?<![\d.,])\d+[.,]\d{2}(?!\d)/

  # file: the DocumentFile, to tell a blank page that has nothing on it from one not read.
  def initialize(pages, file: nil)
    @pages = pages
    @file = file
  end

  # The transactions (string keys), each with its "page" where one is certain.
  def call(transactions)
    return transactions if pages.size < 2

    transactions.map { |transaction| transaction.merge("page" => page_of(transaction)) }
  end

  private
    attr_reader :pages, :file

    def page_of(transaction)
      amount = format("%.2f", transaction["amount"].to_d.abs).delete(".").to_i
      candidates = amounts.each_index.select { amounts[_1].include?(amount) }
      if candidates.many? || unread_page?
        name = squish(transaction["original_name"].presence || transaction["name"])
        candidates = name.present? ? candidates.select { texts[_1].include?(name) } : []
      end
      candidates.first + 1 if candidates.one?
    end

    def unread_page?
      return @unread_page if defined?(@unread_page)

      blank = texts.each_index.select { texts[_1].blank? }.map(&:succ)
      @unread_page = blank.any? && (blank - (file&.empty_page_numbers || [])).any?
    end

    # Every amount each page prints, in hundredths. A space may group thousands or separate the
    # amount from a number before it ("REF 123 456.78"), so both readings count.
    def amounts
      @amounts ||= pages.map do |text|
        text.to_s.scan(AMOUNT).flat_map { |number| readings(number) }.to_set { _1.gsub(/\D/, "").to_i }
      end
    end

    def readings(number)
      parts = number.split(/[ \u00A0\u202F]/)
      parts.each_index.map { parts.drop(_1).join }
    end

    def texts = @texts ||= pages.map { squish(_1) }

    def squish(text) = text.to_s.squish.downcase
end

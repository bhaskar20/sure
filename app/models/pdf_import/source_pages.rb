# Which page of the statement each extracted transaction is printed on, for the review. Worked out
# from the document's text (its text layer, or local OCR of a scan) by looking for the amount and,
# when several pages print it, the description. A transaction that can't be placed on one page gets
# none: a wrong page is worse than no page.
class PdfImport::SourcePages
  # A number with an amount's decimals: 1,234.56, 1.234,56, 1 234,56 or 12.50.
  AMOUNT = /(?<![\d.,])\d{1,3}(?:[., '’\u00A0\u202F]\d{3})*[.,]\d{2}(?!\d)|(?<![\d.,])\d+[.,]\d{2}(?!\d)/

  def initialize(pages)
    @pages = pages
  end

  # The transactions (string keys), each with its "page" where one is certain.
  def call(transactions)
    return transactions if pages.size < 2

    transactions.map { |transaction| transaction.merge("page" => page_of(transaction)) }
  end

  private
    attr_reader :pages

    def page_of(transaction)
      amount = format("%.2f", transaction["amount"].to_d.abs).delete(".").to_i
      candidates = amounts.each_index.select { amounts[_1].include?(amount) }
      if candidates.many?
        name = squish(transaction["original_name"].presence || transaction["name"])
        candidates = name.present? ? candidates.select { texts[_1].include?(name) } : []
      end
      candidates.first + 1 if candidates.one?
    end

    # Every amount each page prints, in hundredths.
    def amounts = @amounts ||= pages.map { |text| text.to_s.scan(AMOUNT).to_set { _1.gsub(/\D/, "").to_i } }

    def texts = @texts ||= pages.map { squish(_1) }

    def squish(text) = text.to_s.squish.downcase
end

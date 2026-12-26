# Reads transactions from the text of a bank or credit card statement without
# an LLM. Statements print one transaction per line (date, description,
# amount, often a running balance), which rules read exactly and quickly where
# a small local model is slow and can loop on runs of identical rows.
#
# The result counts only when it reconciles: every running balance agrees with
# its row and the last one with the closing balance, or opening balance plus
# the rows equals the closing balance. Dates must also be unambiguous. Any
# other result returns nil and the caller falls back to LLM extraction.
#
# A multi-currency account prints one section per currency ("CURRENCY: US
# DOLLAR"), each with its own balances. Every section must reconcile on its
# own, and its rows carry its currency. The result's balances are those of the
# first section that has rows.
#
# Amounts follow the extractor convention: negative for money out of a bank
# account or a charge on a card, positive for money in or a card credit.
class DocumentFile::StatementParser
  MONTHS = %w[jan feb mar apr may jun jul aug sep oct nov dec].freeze
  MONTH = "(jan|feb|mar|apr|may|jun|jul|aug|sept?|oct|nov|dec)[a-z]*\\.?"
  NUMERIC_DATE = %r{\A(\d{1,2})[/\-.](\d{1,2})[/\-.](\d{4}|\d{2})(?!\d)}
  ISO_DATE = %r{\A(\d{4})-(\d{2})-(\d{2})(?!\d)}
  NAMED_DATE = /\A(\d{1,2})[ \-]#{MONTH}(?:[ \-,]+(\d{4}))?(?![a-z\d])/i
  FULL_NAMED_DATE = /\b(\d{1,2}) #{MONTH},? (\d{4})\b/i
  MONEY = /\(?-?(?:[$€£₹]|S\$|RM)?\s?\d{1,3}(?:,\d{3})*\.\d{2}\)?(?:\s?(?:CR|DR)\b|-)?/i
  TRAILING_AMOUNTS = /(?:\s{2,}|\s(?=\S*\d\.\d{2}))(#{MONEY})(?:\s+(#{MONEY}))?\s*\z/i

  OPENING = /previous\s+balance|balance\s+(?:brought\s+)?forward|opening\s+balance|balance\s+b\/?f\b|balance\s+from\s+previous/i
  CLOSING_PATTERNS = [
    /grand\s+total|total\s+outstanding|new\s+balance|statement\s+balance|closing\s+balance/i,
    /balance\s+carried\s+forward|balance\s+c\/?f\b/i,
    /\Atotal\b/i
  ].freeze
  SECTION_TOTAL = /\A(?:sub-?\s?total|total)\b/i
  DEBIT_HEADER = /withdrawals?|debits?|paid\s+out|money\s+out/i
  CREDIT_HEADER = /deposits?|credits?|paid\s+in|money\s+in/i
  CURRENCY_HEADER = /\Acurrency\s*:\s*(?<name>\S+(?: \S+)*)?/i
  # A header field naming the whole statement's currency: "BRANCH: Main   CURRENCY : INR".
  STATEMENT_CURRENCY = /\bcurrency\s*:\s*([A-Z]{3})\b/i
  # The code printed with a section's balances: "USD 10.00", "Carried Forward in USD:".
  BALANCE_CURRENCY = /\b(?:in\s+(?<label>[A-Z]{3})\s*:|(?<code>[A-Z]{3})\s+(?=\d))/
  NOT_DESCRIPTION = /\Apage\s+\d|\d+\s+of\s+\d+\z|\Avalue\s+date|\APDS_|carried\s+forward|brought\s+forward|\Atotal|sub-?total|currency\s*:|new\s+transactions|card\s+no/i

  # Lines that name a row's counterparty or reference, which banks print as
  # detail lines under the row, sometimes after a blank line: a labelled line,
  # or a bare dashed account number ("094-27742-6:IB").
  DETAIL_LINE = /\A(?:(?:from|to|by|beneficiary|payee)\s*:|(?:ref|incoming|outgoing|paynow|fund\s+transfer|top-?up)\b|other\z|\d{3}-\d{4,7}-\d{1,3}(?::[A-Z]{1,4})?\z)/i

  Result = Data.define(:transactions, :opening_balance, :closing_balance, :period)

  # The part of a statement in one currency. rows also holds { reset: } marks:
  # the balance a page brings forward.
  Section = Struct.new(:name, :currency, :opening, :closing, :closing_rank, :rows, :resets_consistent) do
    def transactions = rows.reject { |row| row.key?(:reset) }
  end

  # A statement covers about a month; rows without a year must fall within
  # this many days before the header date they are anchored to.
  YEARLESS_WINDOW = 75

  # pages: the text of each page, as pdf-reader lays it out.
  # liability: true for a credit card statement (no running balance; a "CR"
  # suffix or a minus sign marks a payment or refund).
  def self.parse(pages, liability: false)
    new(pages, liability: liability).parse
  end

  def initialize(pages, liability: false)
    page_lines = Array(pages).map { |page| page.to_s.split("\n") }
    @lines = page_lines.flatten
    # Index of each page's first line after the first page: a row never
    # continues across a page break.
    @page_starts = page_lines.each_with_object([ 0 ]) { |page, starts| starts << starts.last + page.size }[1...-1].to_set
    @liability = liability
  end

  # Tries every reading the text allows (day order when no date settles it,
  # each header date as the year anchor) and returns a result only when the
  # readings that pass all agree.
  def parse
    orders = detect_date_orders
    ambiguous_order = orders.size > 1
    anchors = detect_anchor_dates.presence || [ nil ]
    # Every reading that reconciles is kept, so two that disagree (day-first
    # and month-first with nothing to tell them apart) leave no answer.
    results = orders.product(anchors).filter_map do |order, anchor|
      attempt(order, anchor, ambiguous_order: ambiguous_order)
    end.uniq
    results.one? ? results.first : nil
  end

  private
    attr_reader :lines, :liability

    def attempt(order, anchor, ambiguous_order:)
      @order = order
      @anchor = anchor
      @yearless_dates = []
      sections = read_sections
      # Balances that differ with no row between them: the rows were not read.
      return nil if sections.any? { |section| section.name && section.rows.empty? && section.opening && section.closing && section.opening != section.closing }

      sections = sections.select { |section| section.transactions.any? }
      return nil if sections.empty?
      # Rows of several sections can only be told apart by currency.
      return nil if sections.many? && (sections.any? { |section| section.currency.nil? || section.opening.nil? } || sections.map(&:currency).uniq!)
      return nil if sections.one? && sections.first.transactions.size < 2 && sections.first.opening.nil?

      sections.each { |section| resolve_directions(section) }
      rows = sections.flat_map(&:transactions)
      return nil unless rows.all? { |row| row[:direction] }
      return nil unless sections.all? { |section| reconciled?(section) }
      return nil unless @yearless_dates.all? { |date| date.between?(anchor - YEARLESS_WINDOW, anchor) }
      # Day-first and month-first readings both parse. A statement's rows fall
      # shortly before the date in its header, so a reading that puts them
      # elsewhere is not the statement's.
      return nil if ambiguous_order && anchor && rows.any? { |row| !row[:date].between?(anchor - YEARLESS_WINDOW, anchor) }

      dates = rows.map { |row| row[:date] }.sort
      Result.new(
        transactions: sections.flat_map { |section| section.transactions.map { |row| to_transaction(row, section.currency || statement_currency) } },
        opening_balance: sections.first.opening,
        closing_balance: sections.first.closing,
        period: { start_date: dates.first.iso8601, end_date: dates.last.iso8601 }
      )
    end

    def read_sections
      sections = [ Section.new(rows: []) ]
      section = sections.first
      current = nil
      continuation = 0
      columns = nil

      blank_run = 0
      # Set after a blank line or a stray margin character inside a row: only a
      # labelled detail line may still continue it, so a page footer or the
      # next page's header is never folded into the last row.
      gap = false

      lines.each_with_index do |raw, index|
        # A row can continue at the top of the next page, but only with a
        # detail line, so the next page's header never joins it.
        if @page_starts.include?(index)
          gap = true
          blank_run = 0
        end

        line = strip_margin(raw)
        text = line.strip
        if text.empty?
          blank_run += 1
          gap = true
          current = nil if blank_run > 1
          next
        end
        # DBS-style rotated margin text: one or two characters on a line of
        # their own, between a row's detail lines.
        if current && text.length <= 2 && text.match?(/\A[[:alnum:][:punct:]]+\z/)
          gap = true
          next
        end

        blank_run = 0
        if gap && current && !text.match?(DETAIL_LINE)
          current = nil
        end
        gap = false

        if (heading = CURRENCY_HEADER.match(text))
          name = heading[:name].to_s.upcase
          # What comes before the first heading belongs to its section, and a
          # page may print the current section's heading again.
          if section.name.nil? && section.rows.empty?
            section.name = name
          elsif section.name != name
            sections << (section = Section.new(name: name, rows: []))
          end
          section.currency ||= PdfImport.iso_currency(name)
          current = nil
          next
        end

        if (header = header_columns(line))
          columns = header
          current = nil
          next
        end

        date, rest = leading_date(text)
        amounts = trailing_amounts(text)

        if date.nil? && amounts.any?
          value = signed_balance(amounts.last)
          if text.match?(OPENING)
            open_section(section, text, value)
          elsif (rank = CLOSING_PATTERNS.index { |pattern| text.match?(pattern) }) && (section.closing_rank.nil? || rank <= section.closing_rank)
            section.closing_rank = rank
            section.closing = value
            section.currency ||= balance_currency(text)
          end
          current = nil
          next
        end

        # "01 Nov 2026  BALANCE FORWARD  2,067.45": an opening balance on a dated line.
        if date && amounts.any? && rest.match?(OPENING)
          open_section(section, text, signed_balance(amounts.last))
          current = nil
          next
        end

        if date && amounts.any? && !text.match?(SECTION_TOTAL)
          description = description_from(rest, amounts)
          amount, balance = amounts.size >= 2 ? [ amounts[0], amounts[1] ] : [ amounts[0], nil ]
          current = {
            date: date,
            name: description,
            notes: [],
            amount: amount[:value],
            marker: amount[:marker],
            column: columns && nearest_column(columns, line, amount[:text]),
            balance: balance && signed_balance(balance)
          }
          section.rows << current
          continuation = 0
          next
        end

        if current && date.nil? && amounts.empty? && (continuation < 3 || (continuation < 4 && text.match?(DETAIL_LINE))) && text.length.between?(3, 100) && !text.match?(NOT_DESCRIPTION)
          current[:notes] << text.squeeze(" ")
          continuation += 1
        else
          current = nil
        end
      end

      sections
    end

    # The first opening balance is the section's; a later one is what the next
    # page brings forward.
    def open_section(section, text, value)
      section.opening ||= value
      section.rows << { reset: value } if section.rows.any?
      section.currency ||= balance_currency(text)
    end

    # nil when the text names none, or several.
    def statement_currency
      codes = lines.filter_map { |line| PdfImport.iso_currency(line[STATEMENT_CURRENCY, 1]) }.uniq
      codes.first if codes.one?
    end

    def balance_currency(text)
      match = BALANCE_CURRENCY.match(text)
      match && PdfImport.iso_currency(match[:label] || match[:code])
    end

    # DBS-style statements print rotated margin text, which pdf-reader places
    # as a stray character before the real line, or a few before a row's date.
    def strip_margin(line)
      line.sub(/\A\s*(?:\S\s{2,}(?=\S)|\S{2,3}\s{2,}(?=\d{1,2}[\/\-.]\d{1,2}[\/\-.]\d{2}))/, "")
    end

    def leading_date(text)
      if (m = ISO_DATE.match(text))
        date = safe_date(m[1].to_i, m[2].to_i, m[3].to_i)
      elsif (m = NUMERIC_DATE.match(text))
        a, b = m[1].to_i, m[2].to_i
        day, month = @order == :mdy ? [ b, a ] : [ a, b ]
        date = safe_date(full_year(m[3]), month, day)
      elsif (m = NAMED_DATE.match(text))
        month = month_number(m[2])
        if m[3] && plausible_year?(m[3].to_i)
          date = safe_date(m[3].to_i, month, m[1].to_i)
        else
          # "07 OCT 7011 SHELL": four digits after a yearless date are the
          # description's (a store number), not a year.
          date = yearless_date(month, m[1].to_i)
          return [ date, text[m.begin(3)..].to_s ] if date && m[3]
        end
      end
      return [ nil, text ] unless date

      [ date, text[m[0].length..].to_s ]
    end

    # A year a statement row can carry: recent, and not after the header date
    # this reading is anchored to.
    def plausible_year?(year)
      return false unless year.between?(Date.current.year - 30, Date.current.year + 1)

      @anchor.nil? || year <= @anchor.year
    end

    def trailing_amounts(text)
      match = TRAILING_AMOUNTS.match(text)
      return [] unless match

      [ match[1], match[2] ].compact.map { |token| parse_money(token).merge(text: token) }
    end

    def parse_money(token)
      t = token.strip
      marker =
        if t.match?(/CR\z/i) then :cr
        elsif t.match?(/DR\z/i) then :dr
        elsif t.start_with?("-", "(") || t.end_with?("-") then :minus
        end
      { value: t.scan(/\d[\d,]*\.\d{2}/).first.delete(",").to_d, marker: marker }
    end

    def signed_balance(amount)
      negative = liability ? amount[:marker].in?([ :cr, :minus ]) : amount[:marker].in?([ :dr, :minus ])
      negative ? -amount[:value] : amount[:value]
    end

    def description_from(rest, amounts)
      text = rest.dup
      amounts.reverse_each do |amount|
        index = text.rindex(amount[:text])
        text = text[0...index] if index
      end
      # A value-date column straight after the transaction date.
      value_date, after = leading_date(text.strip)
      text = after if value_date
      text.strip.squeeze(" ")
    end

    def header_columns(line)
      return nil if leading_date(line.strip).first
      return nil unless line.match?(DEBIT_HEADER) && line.match?(CREDIT_HEADER)

      debit = line =~ DEBIT_HEADER
      debit_end = debit + Regexp.last_match[0].length
      credit = line =~ CREDIT_HEADER
      credit_end = credit + Regexp.last_match[0].length
      { debit: debit_end, credit: credit_end }
    end

    def nearest_column(columns, line, token)
      index = line.rindex(token.strip)
      return nil unless index

      right = index + token.strip.length
      columns.min_by { |_, column_end| (column_end - right).abs }.first
    end

    # Running balance first, then the column the amount sits in, then a
    # CR/DR or minus marker. A card statement without markers is a charge.
    def resolve_directions(section)
      previous = section.opening
      section.resets_consistent = true
      section.rows.each do |row|
        if row.key?(:reset)
          # A brought-forward balance that differs from the last one printed
          # means rows between them were not read.
          section.resets_consistent = false if previous && (row[:reset] - previous).abs >= 0.005
          previous = row[:reset]
          next
        end

        # The column the amount sits in, or a CR/DR or minus marker on it.
        printed = { credit: :in, debit: :out }[row[:column]] || (marker_direction(row[:marker]) if row[:marker])
        if row[:balance] && previous
          delta = row[:balance] - previous
          if (delta.abs - row[:amount]).abs < 0.005
            rises_with_inflow = !liability
            from_balance = (delta.positive? == rises_with_inflow) ? :in : :out
            # A balance change that only happens to equal the amount (a day's
            # balance after an unbalanced row) must not override what the
            # row itself prints.
            if printed.nil? || printed == from_balance
              row[:direction] = from_balance
              row[:checked] = true
            end
          end
        end
        row[:direction] ||= printed
        row[:direction] ||= marker_direction(row[:marker])
        previous = row[:balance] if row[:balance]
      end
    end

    def marker_direction(marker)
      if liability
        marker.in?([ :cr, :minus ]) ? :in : :out
      else
        { cr: :in, dr: :out, minus: :out }[marker]
      end
    end

    def reconciled?(section)
      rows = section.transactions
      return false if section.closing.nil?

      # Every row agrees with its running balance, nothing was skipped at a
      # page break, and nothing was skipped after the last row read.
      if rows.all? { |row| row[:checked] }
        return section.resets_consistent && (rows.last[:balance] - section.closing).abs < 0.005
      end
      return false if section.opening.nil?

      net = rows.sum { |row| row[:direction] == :in ? row[:amount] : -row[:amount] }
      expected = liability ? section.opening - net : section.opening + net
      (expected - section.closing).abs < 0.005
    end

    def to_transaction(row, currency)
      # Wrapped lines usually carry the payee ("TOP-UP TO PAYLAH! : JACK123").
      name = [ row[:name], *row[:notes] ].compact_blank.join(" ").squeeze(" ").truncate(255)
      {
        date: row[:date].iso8601,
        amount: (row[:direction] == :in ? row[:amount] : -row[:amount]).to_f,
        name: name.presence || "Statement entry",
        category: nil,
        notes: nil,
        currency: currency
      }
    end

    # The day orders the numeric dates allow: one when a day above 12 settles
    # it, both when every date reads either way.
    def detect_date_orders
      numeric = dmy = mdy = 0
      lines.each do |line|
        m = NUMERIC_DATE.match(strip_margin(line).strip) or next
        numeric += 1
        dmy += 1 if m[1].to_i > 12
        mdy += 1 if m[2].to_i > 12
      end
      return %i[dmy mdy] if numeric.positive? && dmy.zero? && mdy.zero?

      mdy > dmy ? [ :mdy ] : [ :dmy ]
    end

    # Rows like "07 OCT" carry no year. A full date in the header (statement
    # date, payment due date) anchors them: a month after it belongs to the
    # previous year. Each one is tried, since the header can also print an
    # unrelated date.
    def detect_anchor_dates
      header = lines.first(60).join("\n")
      header.scan(FULL_NAMED_DATE).filter_map { |day, month, year| safe_date(year.to_i, month_number(month), day.to_i) }.uniq.sort
    end

    def yearless_date(month, day)
      return nil unless @anchor

      date = safe_date(@anchor.year, month, day)
      date = safe_date(@anchor.year - 1, month, day) if date && date > @anchor
      @yearless_dates << date if date
      date
    end

    def month_number(name)
      MONTHS.index(name.to_s.downcase[0, 3]) + 1
    end

    def full_year(year)
      year.to_s.length == 2 ? 2000 + year.to_i : year.to_i
    end

    def safe_date(year, month, day)
      Date.new(year, month, day)
    rescue Date::Error, TypeError
      nil
    end
end

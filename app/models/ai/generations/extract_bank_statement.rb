# A bank statement's transactions, period and balances, from every page, batched by
# Ai::Batch with no page limit.
#
# #checks says, without knowing the answer, whether an extraction looks right. On every recorded
# extraction they passed all 14 right ones and failed all 12 wrong ones:
# - reconciles: the opening balance plus every row makes the closing balance. It catches
#   missing, merged, invented and sign-flipped rows, not dates. The balances come from the text
#   (#4054's parser) when it found them, the model's otherwise, since models write figures to fit.
#   nil when neither has both: the extraction is flagged as unchecked, and no other way of reading
#   would do better;
# - amounts_in_source: every amount appears in the text the model read (the text layer or an OCR
#   transcription), at least as many times as there are rows with it, so a row returned twice
#   fails; nil when it read images or the PDF;
# - dates_anchored: the share of rows whose date is the last date printed within DATE_WINDOW
#   characters before that row's amount. Right extractions scored 0.62-0.77, wrong dates under
#   0.2. A heuristic tuned on two statements, not a rule; nil without text;
# - complete: false when pages were skipped (no route could read them) or are still pending
#   after an outage, since rows missing from both sides can still reconcile, or when a run of
#   identical printed lines came back as fewer rows; nil when not known.
# Rows with a zero amount ("Balance brought forward") are ignored; a row with no date or amount is
# kept and fails the checks (dates_anchored, reconciles). A period check was dropped:
# models write the period to fit their dates.
class Ai::Generations::ExtractBankStatement < Ai::Generation
  include Ai::PdfReading::Pages

  feature :extract_pdf
  prompt "extract_bank_statement"
  schema_name "bank_statement"

  # Tokens of statement text or page images in one request. Every row is written out in the
  # answer, so a window-sized request can take a slow local model past its timeout (Ai::PdfReading
  # cuts the text into units of EXTRACT_CHUNK_CHARS; this stops the batches packing many of them).
  BATCH_TOKEN_LIMIT = 3_000
  DATE_WINDOW = 120
  # Balance-checked rows needed before the balance column overrides the model's signs.
  MIN_BALANCE_CHECKS = 3
  # Share of a bank account's balance-checked rows that must disagree with the balance column
  # before the column is taken to be printed the other way round.
  INVERTED_SHARE = 0.9
  MIN_DATES_ANCHORED = 0.5
  # A yearless date may resolve this far outside the printed period: rows post a few days either side.
  PERIOD_SLACK = 7.days
  DATE_FORMATS = %w[%m/%d %-m/%-d %d/%m %-d/%-m %d.%m %-d.%-m %-d%B %-d%b %B%-d %b%-d %Y-%m-%d].freeze
  # strftime's %B/%b are English; statements use whichever locale the bank prints. Build the
  # month names once from Rails' locale data instead of keeping an English-only list.
  LOCALIZED_MONTH_NAMES = I18n.available_locales.each_with_object({}) do |locale, names|
    %w[month_names abbr_month_names].each do |key|
      month_names = I18n.t("date.#{key}", locale:, default: nil)
      next unless month_names.is_a?(Array)

      month_names.each_with_index do |name, month|
        next if month.zero? || name.blank?

        (names[month] ||= []) << name.downcase.gsub(/\s+/, "")   # as the source text is normalized
      end
    end
  end.transform_values(&:uniq).freeze

  schema({
    type: "object",
    properties: {
      bank_name: NULLABLE_STRING, account_holder: NULLABLE_STRING, account_number: NULLABLE_STRING, currency: NULLABLE_STRING,
      statement_period: {
        type: %w[object null],
        properties: { start_date: NULLABLE_STRING, end_date: NULLABLE_STRING },
        required: %w[start_date end_date],
        additionalProperties: false
      },
      opening_balance: NULLABLE_NUMBER,
      closing_balance: NULLABLE_NUMBER,
      transactions: {
        type: "array",
        items: {
          type: "object",
          properties: {
            date: { type: "string", description: "YYYY-MM-DD, or --MM-DD when the part given shows no year" },
            description: { type: "string" },
            amount: { type: "number", description: "Negative for money out, positive for money in." },
            reference: NULLABLE_STRING,
            category: NULLABLE_STRING,
            balance: { type: %w[string null], description: "The running balance printed on the row, as printed, or null" }
          },
          required: %w[date description amount reference category balance],
          additionalProperties: false
        }
      }
    },
    required: %w[bank_name account_holder account_number currency statement_period opening_balance closing_balance transactions],
    additionalProperties: false
  }.freeze)

  aliases transactions: %w[rows entries], description: %w[name merchant]

  # liability: true for a credit card statement, false for a bank account, nil when the caller
  # doesn't know. It sets which way the running balance moves with money in, so the balance column
  # can correct the model's signs (.with_signs_from_balances).
  #
  # context: what is known about the whole statement before any batch is read (institution,
  # currency, last four digits, period, the balances printed in its text, a summary). Every batch
  # is sent it, with what the earlier batches found (#carried_context), so a batch that shows
  # only part of the statement reads it as part of the whole: the year, the currency, which way
  # the running balance moves, where the previous batch stopped. The merge falls back on it too.
  def initialize(units:, file:, family:, user: nil, all_pages: true, liability: nil, context: {})
    super(units:, file:, family:, user:, all_pages:)
    @liability = liability
    @context = context.to_h.compact_blank.symbolize_keys
  end

  attr_reader :context

  def batch_token_limit = BATCH_TOKEN_LIMIT

  def prompt_locals = super.merge(context: context_text)

  Checks = Data.define(:reconciles, :amounts_in_source, :dates_anchored, :complete) do
    def initialize(reconciles:, amounts_in_source:, dates_anchored:, complete: nil) = super

    # From the hash PdfImport#extraction_checks stores.
    def self.from_h(hash) = new(**members.index_with { hash.to_h.symbolize_keys[_1] })

    # The names of the checks that failed. `balances` fails when there were none to reconcile
    # with; the other two pass when there was no text to check against (nil).
    def failed = results.reject { |_, passed| passed }.keys

    def passed? = failed.empty?

    # Whether reading the statement another way could pass more: not when all that failed is
    # balances the statement doesn't print.
    def worth_another_way? = (failed - %i[balances]).any?

    # How many checks passed, to pick the best of several failing extractions.
    def score = results.count { |_, passed| passed }

    # `settled`: Auto stopped here, so PdfImport.last_passing_way learns from it.
    def to_h = super.merge(passed: passed?, settled: !worth_another_way?)

    private
      def results
        { balances: !reconciles.nil?, reconciles: reconciles != false, amounts_in_source: amounts_in_source != false,
          dates_anchored: dates_anchored.nil? || dates_anchored >= MIN_DATES_ANCHORED, complete: complete != false }
      end
  end

  # Batches in document order: rows concatenated, the first row of a batch dropped when it repeats
  # the last row of the batch before (#846: a chunk boundary can cut a table, and both sides read
  # the cut row), the first batch's opening figures and the last batch's closing ones. Equal rows
  # anywhere else are two purchases, and both are kept, as they are at a boundary when the text
  # prints the amount for each of them.
  def merge_values(values)
    # A run with every slice skipped is not an empty statement: no model answered. Fail the way
    # so Auto can try another, and keep an explicit empty transactions list from a real answer.
    raise Ai::Error::InvalidOutput, "no extraction answered" if values.empty?

    periods = values.filter_map { _1[:statement_period] }
    # What no batch read comes from the statement's own context, so the batches agree with the
    # whole: a yearless date resolves against the full period, not whichever batch printed one.
    period = { start_date: periods.lazy.map { _1[:start_date] }.find(&:present?) || context.dig(:period, :start_date),
               end_date: periods.reverse.lazy.map { _1[:end_date] }.find(&:present?) || context.dig(:period, :end_date) }
    batches = values.map { Array(_1[:transactions]) }
    kept = batches.each_with_index.flat_map do |rows, i|
      previous = i.positive? ? batches[i - 1].last : nil
      repeated = rows.first && previous && same_row?(rows.first, previous, period:) && !each_printed?(rows.first, batches.flatten(1))
      repeated ? rows.drop(1) : rows
    end

    first = ->(key) { values.lazy.map { _1[key] }.find(&:present?) }
    last = ->(key) { values.reverse.lazy.map { _1[key] }.find(&:present?) }
    {
      bank_name: first.(:bank_name) || context[:institution], account_holder: first.(:account_holder) || context[:account_holder],
      account_number: first.(:account_number) || context[:account_last4],
      currency: first.(:currency) || context[:currency],
      opening_balance: first.(:opening_balance) || context[:opening_balance],
      closing_balance: last.(:closing_balance) || context[:closing_balance],
      statement_period: period,
      transactions: kept
    }.then { self.class.with_signs_from_balances(_1, liability: @liability) }
  end

  # The prompt's statement context: what is known of the whole statement, then where the batches
  # already read left off. nil when there is nothing to say (a lone batch with no context).
  def context_text
    lines = whole_statement_lines + carried_context
    lines.join("\n").presence
  end

  def whole_statement_lines
    period = context[:period]
    [ ("Summary: #{context[:summary]}" if context[:summary]),
      ("Institution: #{context[:institution]}" if context[:institution]),
      ("Account holder: #{context[:account_holder]}" if context[:account_holder]),
      ("Currency: #{context[:currency]}" if context[:currency]),
      ("Account ends in: #{context[:account_last4]}" if context[:account_last4]),
      ("Statement period: #{period[:start_date]} to #{period[:end_date]}" if period.present?),
      ("Printed opening balance: #{context[:opening_balance]}" if context[:opening_balance]),
      ("Printed closing balance: #{context[:closing_balance]}" if context[:closing_balance]),
      (@liability.nil? ? nil : "Account type: #{@liability ? 'credit card or loan (the balance rises with charges)' : 'bank account (the balance rises with money in)'}") ]
      .compact
  end

  # What the batches before this one found: the details they read, how many rows, and the last
  # row with its running balance, so this batch continues from there.
  def carried_context
    rows = answered.flat_map { Array(_1[:transactions]) }
    return [] if rows.empty? && answered.none? { _1[:bank_name] || _1[:statement_period] }

    found = answered.lazy.filter_map { _1[:statement_period] }.find { _1[:start_date] || _1[:end_date] }
    last = rows.last
    [ ("Read so far: #{rows.size} transactions, before this part." if rows.any?),
      ("Period read so far: #{found[:start_date]} to #{found[:end_date]}" if found),
      ("Last transaction read so far: #{last.values_at(:date, :description, :amount).join(' | ')}#{" | balance #{last[:balance]}" if last[:balance].present?}" if last) ]
      .compact
  end

  # The cut row can carry its year on one side only ("2026-01-05" and "--01-05"), so dates
  # compare as resolved against the statement period.
  def same_row?(row, other, period:)
    key = ->(r) { [ self.class.normal_date(r[:date], period:) || r[:date], *r.values_at(:amount, :description, :reference) ] }
    key.(row) == key.(other)
  end

  # Whether the text prints the row's amount for every row that has it. false for images and the PDF.
  def each_printed?(row, rows)
    text = self.class.normalized(@units.filter_map(&:text).join("\n"))
    return false if text.blank? || row[:amount].nil?

    self.class.printed_count(row[:amount], text) >= rows.count { _1[:amount]&.abs == row[:amount].abs }
  end

  # source: the text the model read, or nil for images and the PDF. balances: the opening and
  # closing balances read from the text layer (AccountStatement::TextMetadataParser), when found.
  def self.checks(value, source: nil, balances: {})
    rows = transactions(value)
    period = value[:statement_period]
    dated = rows.map { _1.merge(date: normal_date(_1[:date], period:)) }
    invalid_date = dated.any? { _1[:date].nil? }
    opening = balances[:opening_balance] || value[:opening_balance]
    closing = balances[:closing_balance] || value[:closing_balance]
    reconciles = if rows.any? { _1[:amount].nil? }
      false
    elsif !(opening.nil? || closing.nil?)
      rows.any? && (opening.to_d + rows.sum { _1[:amount].to_d }).round(2) == closing.to_d.round(2)
    end
    text = normalized(source)
    return Checks.new(reconciles:, amounts_in_source: nil, dates_anchored: invalid_date ? 0.0 : nil) if text.blank? || rows.empty?

    dates = dated.flat_map { |row| printed_dates(row[:date]).map { [ _1, row[:date] ] } }.uniq
                 .map { |form, date| [ form_pattern(form), form.length, date ] }
    Checks.new(reconciles:, amounts_in_source: amounts_printed?(rows, text), complete: (false if repeats_lost?(rows, source)),
               dates_anchored: invalid_date ? 0.0 : (dated.count { date_anchored?(_1, dates, text) } / dated.size.to_f).round(2))
  end

  # The value in the shape PdfImport#extracted_data holds.
  def self.statement(value)
    period = value[:statement_period]
    {
      transactions: transactions(value).map do |row|
        { date: normal_date(row[:date], period:), amount: row[:amount]&.to_f, name: row[:description], category: row[:category], notes: row[:reference] }
      end,
      period: { start_date: normal_date(value.dig(:statement_period, :start_date)), end_date: normal_date(value.dig(:statement_period, :end_date)) },
      account_holder: value[:account_holder], account_number: value[:account_number], bank_name: value[:bank_name],
      currency: value[:currency], opening_balance: value[:opening_balance], closing_balance: value[:closing_balance]
    }
  end

  # The rows, without zero-amount lines ("Balance brought forward"), which aren't transactions.
  # A row with no amount stays, so the checks see it.
  def self.transactions(value) = Array(value[:transactions]).reject { _1[:amount]&.zero? }

  # The running balance settles each row's direction more reliably than the model, which can be
  # misled by wording ("FAST Collection" is money out) or lose the columns on a page whose heading
  # didn't survive as text. Rows whose balance change equals their amount are balance-checked, and
  # those whose sign disagrees with it are flipped: a bank balance rises with money in and a card
  # balance with charges. The signs are left alone when the caller doesn't know the account type,
  # when fewer than MIN_BALANCE_CHECKS rows can be checked, and when the statement seems to print
  # its balance the other way round (.balance_inverted?). Rows without a usable balance keep the
  # model's sign.
  # Rows keep their :balance; .statement drops it.
  def self.with_signs_from_balances(value, liability:)
    rows = Array(value[:transactions])
    return value if liability.nil? || rows.size < MIN_BALANCE_CHECKS

    # Balances run forward in time: a newest-first list is checked oldest first, from the
    # opening balance.
    period = value[:statement_period]
    first_date, last_date = [ rows.first, rows.last ].map { normal_date(_1[:date], period:) }
    newest_first = first_date && last_date && first_date > last_date
    ordered = newest_first ? rows.reverse : rows

    corrected = corrected_signs(ordered, parse_balance(value[:opening_balance], liability:), liability:)
    return value unless corrected

    value.merge(transactions: newest_first ? corrected.reverse : corrected)
  end

  class << self
    # Text as the checks search it. Whitespace goes, so "1 February" reads as "1february", except
    # between two digits, where it keeps the numbers apart: "120.00 -100.00" is two amounts,
    # neither of them 20.00.
    def normalized(source) = source&.downcase&.gsub(/(?<=\d)\s+(?=\d)/, "|")&.gsub(/\s+/, "")

    # How many times normalized text prints an amount.
    def printed_count(amount, text) = text.scan(amount_pattern(amount)).size

    # A batch can print "1 February" or "02/01" without the year, and the prompt asks for --MM-DD
    # then. Resolve it against the whole statement period: for a December-to-January statement,
    # "1 January" belongs to the closing year, not the opening one. When the period doesn't
    # identify a single year for the date, or the date falls outside the period, leave it
    # unresolved so the checks flag it rather than guessing.
    def normal_date(text, period: nil)
      string = text.to_s.strip.sub(/\A0000-/, "--")   # a placeholder year, not year 0
      return if string.blank?
      return Date.parse(string).iso8601 if string.match?(/(?<!\d)\d{4}(?!\d)/)

      bounds = period_bounds(period)
      window = period_window(bounds)
      date = year_for(string, bounds, window)&.then { in_year(string, _1) }
      date&.iso8601 if window.nil? || window.cover?(date)
    rescue ArgumentError
      nil
    end

    private
      # Whether every row has an amount, printed at least once for each row with it.
      def amounts_printed?(rows, text)
        return false if rows.any? { _1[:amount].nil? }

        rows.map { _1[:amount].to_d.abs }.tally.all? { |amount, count| printed_count(amount, text) >= count }
      end

      # Whether a run of identical printed lines, each a transaction, came back as fewer rows: a
      # model loses count in a long one. Only lines next to each other count, since a statement can
      # list the same transactions again in another section, and only amounts the rows have.
      def repeats_lost?(rows, source)
        counts = rows.map { _1[:amount].to_d.abs }.tally
        lines = source.lines.map(&:squish).reject(&:blank?)
        lines.chunk_while { |line, following| line == following }.select(&:many?).any? do |run|
          text = normalized(run.first)
          counts.any? { |amount, count| count < run.size && text.match?(/#{amount_pattern(amount)}\D*\z/) }
        end
      end

      # The rows with the disagreeing signs flipped, or nil when nothing changes.
      def corrected_signs(rows, opening, liability:)
        previous = opening
        deltas = rows.map do |row|
          balance = parse_balance(row[:balance], liability:)
          delta = balance && previous && (balance - previous).round(2)
          previous = balance if balance
          amount = row[:amount]
          next unless delta && amount && amount.nonzero? && (delta.abs - amount.abs).abs < 0.005

          delta
        end

        checked = deltas.each_index.select { deltas[_1] }
        return if checked.size < MIN_BALANCE_CHECKS

        rises_with_inflow = !liability
        disagreeing = checked.reject do |i|
          rows[i][:amount].positive? == (rises_with_inflow ? deltas[i].positive? : deltas[i].negative?)
        end
        return if disagreeing.empty? || balance_inverted?(rows.values_at(*checked), disagreeing.size, liability:)

        rows.each_with_index.map { |row, i| disagreeing.include?(i) ? row.merge(amount: -row[:amount]) : row }
      end

      # Whether the disagreement is the statement's way of printing its balance, not the model's
      # mistakes. A card may print what is owed as a negative number, so most rows disagreeing is
      # enough. A bank account does so only when overdrawn (what is owed, as a positive number):
      # then nearly every row disagrees. A model can get most of a page wrong, so a mere majority
      # says nothing there, and neither do amounts with no minus sign at all.
      def balance_inverted?(checked_rows, disagreeing, liability:)
        return disagreeing * 2 >= checked_rows.size if liability

        disagreeing >= checked_rows.size * INVERTED_SHARE && checked_rows.any? { _1[:amount].negative? }
      end

      # A balance as printed: "1,050.00 DR", "35.00Dr." or OD is overdrawn on a bank account and
      # "50.00 CR" is in credit on a card; "35.00-" and "(35.00)" are below zero.
      def parse_balance(balance, liability:)
        return if balance.nil? || balance.to_s.strip.empty?
        return balance.to_f if balance.is_a?(Numeric)

        text = balance.to_s.strip
        digits = text.gsub(/[^0-9.\-]/, "").delete_suffix(".")
        return if digits.blank? || !digits.match?(/\d/)

        value = digits.to_f
        if (marker = text[/(DR|OD|CR)\.?\z/i, 1]&.upcase)
          below_zero = liability ? marker == "CR" : marker.in?(%w[DR OD])
          return below_zero ? -value.abs : value.abs
        end
        return -value.abs if text.end_with?("-") || (text.start_with?("(") && text.end_with?(")"))

        value
      end


      # Date.parse ignores a year after --MM-DD and reads "02-14 2023" or "XXXX-02-14 2023" as
      # 2 December of this year, so a month and day, with or without a placeholder year (XXXX,
      # YYYY), is built from its parts. Any other parse that lands outside the year is left
      # unresolved; inside the year, the period window catches it.
      def in_year(string, year)
        month_day = string.match(/\A(?:--|[XY?]{4}-)?(\d\d)-(\d\d)\z/i)
        date = month_day ? Date.new(year, month_day[1].to_i, month_day[2].to_i) : parse_month_day(string, year)
        date if date&.year == year
      end

      # "14-02-xx" parses as the 14th of the current month: a parse that found no month or no
      # day didn't read what was printed.
      def parse_month_day(string, year)
        text = "#{string} #{year}"
        Date.parse(text) if Date._parse(text).values_at(:mon, :mday).all?
      end

      def period_bounds(period) = [ period&.[](:start_date), period&.[](:end_date) ].filter_map { normal_date(_1) }.map { Date.iso8601(_1) }

      # The dates a yearless date may resolve to, when the period has both ends; nil otherwise.
      def period_window(bounds)
        (bounds.min - PERIOD_SLACK)..(bounds.max + PERIOD_SLACK) if bounds.size == 2
      end

      # With both ends, any year the window reaches: "--12-28" in a January period is the
      # December before, inside the slack. Without, the one year the ends share, if they do.
      def year_for(string, bounds, window)
        if window.nil?
          years = bounds.map(&:year).uniq
          return years.first if years.size == 1
          return
        end

        matches = (window.begin.year..window.end.year).filter_map { |year| in_year(string, year) rescue nil }.select { window.cover?(_1) }.uniq
        matches.first.year if matches.size == 1
      end

      # Some occurrence of the row's amount has, as the last date printed in the DATE_WINDOW
      # characters before it, the row's own date. `dates`: every row's printed forms, as
      # [form_pattern, the form's length, the row's date]. Where two forms end at the same place,
      # the longer one is the printed date.
      def date_anchored?(row, dates, text)
        positions(text, amount_pattern(row[:amount])).any? do |at|
          before = text[[ at - DATE_WINDOW, 0 ].max...at]
          dates.filter_map { |pattern, length, date| (index = before.rindex(pattern)) && [ index, length, date ] }
               .max_by { |index, length, _| [ index, length ] }&.last == row[:date]
        end
      end

      # Date forms must not be part of a longer number ("1february" isn't the
      # "11february" printed on the row), but a letter-form may sit beside other
      # letters.
      def form_pattern(form)
        pattern = Regexp.escape(form)
        pattern = "(?<!\\d)#{pattern}" if form.match?(/\A\d/)
        pattern = "#{pattern}(?!\\d)" if form.match?(/\d\z/)
        Regexp.new(pattern)
      end

      def positions(text, pattern) = text.enum_for(:scan, pattern).map { Regexp.last_match.begin(0) }

      # The amount as a whole number in the text, not part of a longer one: "20.00" isn't in
      # "120.00", "1,020.00" or "20.005"; after a word or a comma ("Ford, 50.00") it is. Whole
      # groups of three digits after a space may be the tail of a space-grouped number: "234,56"
      # isn't in "1 234,56", but is in "120.00 234,56", after a whole amount.
      def amount_pattern(amount)
        whole = format("%.2f", amount.to_f.abs).split(".").first
        group_tail = "(?:(?<!\\d\\|)|(?<=[.,]\\d\\d\\|))" if whole.length % 3 == 0
        /(?<!\d)(?<!\d[.,])#{group_tail}(?:#{printed_amounts(amount).map { Regexp.escape(_1) }.join("|")})(?!\d)/
      end

      # 2575.0 as "2575.00", "2,575.00" or "1.234,56", with spaces between digits normalized to
      # "|" upstream; 0.26 also as ".26" or ",26". Dot-decimal forms stay first.
      def printed_amounts(amount)
        whole, cents = format("%.2f", amount.to_f.abs).split(".")
        grouped = ->(separator) { whole.gsub(/(?<=\d)(?=(\d{3})+\z)/, separator) }
        [ "#{whole}.#{cents}", "#{grouped.call(',')}.#{cents}", "#{grouped.call('|')}.#{cents}", (".#{cents}" if whole == "0"),
          "#{whole},#{cents}", "#{grouped.call('.')},#{cents}", "#{grouped.call('|')},#{cents}", (",#{cents}" if whole == "0") ].compact.uniq
      end

      # 2019-02-01 as "02/01", "2/1", "01/02", "05.01", "1february", "1feb", "5janvier"...
      def printed_dates(date)
        day = Date.iso8601(date.to_s)
        localized = LOCALIZED_MONTH_NAMES.fetch(day.month, []).flat_map { |name| [ "#{day.day}#{name}", "#{name}#{day.day}" ] }
        (DATE_FORMATS.map { day.strftime(_1).downcase } + localized).uniq
      rescue Date::Error
        []
      end
  end
end

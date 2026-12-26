# Fills what a statement's extraction left out, with extract_pdf's models: the statement's and
# account's own details (balances, period, currency, bank, account number, subtype, card terms;
# Ai::Generations::FillStatementGaps), then a readable name for each transaction
# (Ai::Generations::CleanTransactionNames). Rules and the extraction model stay authoritative;
# the model here only answers for fields that are still empty.
#
# The model reads the document's text (an OCR transcription for a scan, from
# PdfImport#pdf_reading), and its answers are checked against it:
# a figure must be printed in the document, a currency must be a real one, a
# subtype one Sure knows. A balance that disagrees with the rows is replaced by
# one worked out from the other balance, as the rows are what gets imported.
class PdfImport::Enricher
  MAX_TEXT_CHARS = 60_000
  MAX_NAME_LENGTH = 80
  BALANCE_TOLERANCE = BigDecimal("0.01")
  # What a card can still spend, which its header prints like a balance.
  SPENDABLE_LABEL = /available\s+(?:balance|credit|limit)|credit\s+limit/i
  OWED_LABEL = /balance|outstanding|owed|due|payment/i
  PRINTED_AMOUNT = /\d[\d,]*\.\d{2}(?!\d)/
  CARD_FIELDS = Ai::Generations::FillStatementGaps::CARD_FIELDS

  # cancelled: the job's Stop check, passed to each generation.
  def initialize(pdf_import, cancelled: nil)
    @pdf_import = pdf_import
    @cancelled = cancelled
  end

  # Returns the data with the gaps it could fill, and the names of the fields
  # it filled under "ai_filled". A failed request leaves the data as it was;
  # a Stop raises Ai::Error::Cancelled.
  def enrich(data)
    data = data.deep_dup
    filled = []
    @text = document_text

    filled.concat(fill_statement_gaps(data)) if @text.present?
    filled << "transaction_names" if clean_transaction_names(data)

    data["ai_filled"] = (Array(data["ai_filled"]) | filled) if filled.any?
    data
  end

  private
    attr_reader :pdf_import, :cancelled, :text

    def liability?
      pdf_import.credit_card_statement?
    end

    def document_text
      text = pdf_import.pdf_reading.text_pages.join("\n\f\n")
      return text if text.length <= MAX_TEXT_CHARS

      # Balances and card terms sit in a statement's first and last pages.
      head = text[0, MAX_TEXT_CHARS * 3 / 4]
      tail = text[-(MAX_TEXT_CHARS / 4)..]
      "#{head}\n…\n#{tail}"
    rescue StandardError => e
      log_failure("read the document text", e)
      nil
    end

    # -- Statement and account details ---------------------------------------

    def fill_statement_gaps(data)
      missing = missing_fields(data)
      return [] if missing.empty?

      generation = Ai::Generations::FillStatementGaps.new(
        fields: missing, text:, known: known_details(data), liability: liability?, family: pdf_import.family
      )
      answer = ask("fill_statement_gaps", generation)
      return [] unless answer

      apply_gaps(data, answer.slice(*missing))
    end

    def missing_fields(data)
      statement = pdf_import.account_statement
      parser_output = statement&.sanitized_parser_output || {}
      fields = []
      fields << "currency" if data["currency"].blank? && parser_output["extracted_currency"].blank?
      fields << "institution_name" if data["bank_name"].blank? && parser_output["extracted_institution"].blank?
      fields << "account_name"
      fields << "account_last4" if data["account_number"].blank? && statement&.account_last4_hint.blank?
      fields << "account_subtype" if pdf_import.bank_statement?
      fields << "period_start" if data.dig("period", "start_date").blank?
      fields << "period_end" if data.dig("period", "end_date").blank?
      fields << "opening_balance" if data["opening_balance"].nil?
      fields << "closing_balance" if data["closing_balance"].nil?
      fields.concat(CARD_FIELDS + %w[payment_due_date]) if liability?
      fields
    end

    def known_details(data)
      {
        "document_type" => pdf_import.document_type,
        "period" => data["period"],
        "opening_balance" => data["opening_balance"],
        "closing_balance" => data["closing_balance"],
        "transaction_count" => Array(data["transactions"]).size
      }.compact
    end

    def apply_gaps(data, answer)
      filled = []
      details = (data["account_details"] || {}).dup

      if (code = PdfImport.iso_currency(answer["currency"]))
        data["currency"] = code
        filled << "currency"
      end
      if (name = bounded_string(answer["institution_name"]))
        data["bank_name"] = name
        filled << "institution_name"
      end
      if (name = bounded_string(answer["account_name"]))
        details["account_name"] = name
        filled << "account_name"
      end
      last4 = answer["account_last4"].to_s[/\A\d{4}\z/]
      # Account numbers are printed grouped ("271-142964-0", "**** 1234").
      if last4 && text.gsub(/(?<=\d)[\s-](?=\d)/, "").include?(last4)
        data["account_number"] = last4
        filled << "account_last4"
      end
      if Depository::SUBTYPES.key?(answer["account_subtype"])
        details["subtype"] = answer["account_subtype"]
        filled << "account_subtype"
      end

      filled.concat(apply_period(data, answer))
      filled.concat(apply_balances(data, answer))

      CARD_FIELDS.each do |field|
        value = printed_number(answer[field])
        next unless value && value >= 0

        details[field] = value.to_f
        filled << field
      end
      if (due = statement_date(answer["payment_due_date"], future: true))
        details["due_day"] = due.day
        filled << "payment_due_date"
      end

      data["account_details"] = details if details.any?
      filled
    end

    def apply_period(data, answer)
      period = (data["period"] || {}).dup
      read_start = period["start_date"].blank? ? statement_date(answer["period_start"]) : nil
      read_end = period["end_date"].blank? ? statement_date(answer["period_end"]) : nil
      start_on = read_start || safe_date(period["start_date"])
      end_on = read_end || safe_date(period["end_date"])
      return [] if start_on && end_on && start_on > end_on

      filled = []
      if read_start
        period["start_date"] = read_start.iso8601
        filled << "period_start"
      end
      if read_end
        period["end_date"] = read_end.iso8601
        filled << "period_end"
      end
      data["period"] = period if filled.any?
      filled
    end

    # A balance the model read is kept only when the rows agree with it. With
    # one balance known, the other follows from the rows: a bank balance rises
    # with money in, the amount owed on a card falls with it.
    def apply_balances(data, answer)
      known_opening = data["opening_balance"]&.to_d
      known_closing = data["closing_balance"]&.to_d
      return [] if known_opening && known_closing

      opening = known_opening || printed_balance(answer["opening_balance"])
      closing = known_closing || printed_balance(answer["closing_balance"])
      rows = Array(data["transactions"])

      if rows.any?
        delta = rows.sum { |row| row["amount"].to_d }
        delta = -delta if liability?

        if opening && closing && (opening + delta - closing).abs > BALANCE_TOLERANCE
          # Keep the balance that did not come from this answer; when both
          # did, keep the closing one, which a history export prints.
          if known_opening
            closing = opening + delta
          else
            opening = closing - delta
          end
        elsif closing && opening.nil?
          opening = closing - delta
        elsif opening && closing.nil?
          closing = opening + delta
        end
      end

      filled = []
      if known_opening.nil? && opening
        data["opening_balance"] = opening.to_f
        filled << "opening_balance"
      end
      if known_closing.nil? && closing
        data["closing_balance"] = closing.to_f
        filled << "closing_balance"
      end
      filled
    end

    # -- Transaction names ----------------------------------------------------

    # Turns bank text ("TRF TOP-UP TO PAYLAH! : 93415445 TF58...") into a name
    # a person would write. The original stays in the notes, ahead of any
    # reference already there, so account numbers are not lost, and in
    # "original_name", which classifying the line reads.
    def clean_transaction_names(data)
      rows = Array(data["transactions"])
      return false if rows.empty?

      rows.each { |row| row["original_name"] = row["original_name"].presence || row["name"].to_s.strip }
      generation = Ai::Generations::CleanTransactionNames.new(
        rows: rows.each_with_index.map { |row, i| { id: i, name: row["name"].to_s } }, family: pdf_import.family
      )
      # Rows the model skipped keep their names; the rest are still used.
      answer = ask("clean_transaction_names", generation)
      return false unless answer

      changed = false
      Array(answer["names"]).each do |item|
        next unless item.is_a?(Hash)
        index = Integer(item["id"], exception: false)
        next unless index && index >= 0 && index < rows.size

        name = bounded_string(item["name"], MAX_NAME_LENGTH)
        row = rows[index]
        next if name.nil? || name == row["name"].to_s.strip

        original = row["original_name"]
        notes = row["notes"].to_s.strip
        row["notes"] = notes.start_with?(original) ? notes : [ original, notes ].compact_blank.join(" ")
        row["name"] = name
        changed = true
      end
      changed
    end

    # -- Checks ---------------------------------------------------------------

    # The generation's answer with string keys, or nil when it failed (logged). A Stop raises, and
    # so does Ai::Error::Busy, which runs the job again later.
    def ask(step, generation)
      result = generation.call(cancelled:)
      raise result.error if result.cancelled?
      return result.value.deep_stringify_keys if result.success? && result.value.is_a?(Hash)

      log_failure(step, result.error || Ai::Error::Unavailable.new(result.availability&.reason))
      nil
    rescue Ai::Error::Cancelled, Ai::Error::Busy
      raise
    rescue StandardError => e
      log_failure(step, e)
      nil
    end

    # A balance the model reported: printed, and on a card not the credit still available.
    def printed_balance(value)
      number = printed_number(value)
      number unless number && liability? && spendable_amounts.include?(number.abs)
    end

    # The amounts printed beside or on the line below a card's available credit and limit, unless
    # that line also labels something owed.
    def spendable_amounts
      @spendable_amounts ||= begin
        lines = text.lines.map(&:strip).reject(&:empty?)
        lines.each_with_index.flat_map do |line, i|
          next [] unless line.match?(SPENDABLE_LABEL) && !line.gsub(SPENDABLE_LABEL, "").match?(OWED_LABEL)

          amounts = line.scan(PRINTED_AMOUNT)
          amounts = lines[i + 1, 2].lazy.map { _1.scan(PRINTED_AMOUNT) }.find(&:any?) || [] if amounts.empty?
          amounts.map { _1.delete(",").to_d }
        end.to_set
      end
    end

    # A number the model reported, when the document prints it ("23,974.01",
    # "23974.01", "S$ 23,974"). Anything not printed is a guess and dropped.
    def printed_number(value)
      return unless value.is_a?(Numeric) || value.to_s.strip.match?(/\A-?\d+(?:\.\d+)?\z/)

      number = value.to_d
      plain = number.abs.to_s("F").sub(/\.0\z/, "")
      forms = [ plain, format("%.2f", number.abs) ]
      forms << plain.sub(/\.\d+\z/, "") if plain.end_with?(".00")
      digits = text.gsub(/(?<=\d),(?=\d{3}\b)/, "")
      number if forms.uniq.any? { |form| digits.match?(/(?<![\d.])#{Regexp.escape(form)}(?![\d])/) }
    end

    def statement_date(value, future: false)
      date = safe_date(value)
      return unless date
      latest = future ? Date.current + 90 : Date.current + 1
      date if date.between?(Date.current - 15.years, latest)
    end

    def safe_date(value)
      value.present? ? Date.iso8601(value.to_s) : nil
    rescue Date::Error
      nil
    end

    def bounded_string(value, max = 120)
      string = value.to_s.squish
      string.presence && string.length <= max ? string : nil
    end

    # Enrichment is best effort: the import goes on with what extraction read. The error's message
    # can quote the statement, so only its class (and an unavailable route's reason) is recorded.
    def log_failure(step, error)
      reason = error.reason.to_s if error.is_a?(Ai::Error::Unavailable)
      DebugLogEntry.capture(
        category: "import",
        level: "info",
        message: "PdfImport enrichment could not #{step}: #{error&.class&.name}#{" (#{reason})" if reason.present?}",
        source: "pdf_import",
        family: pdf_import.family,
        account: pdf_import.account,
        metadata: { import_id: pdf_import.id, step: step, error_class: error&.class&.name, reason: reason }.compact
      )
    end
end

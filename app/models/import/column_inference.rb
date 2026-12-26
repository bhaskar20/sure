# Configures a CSV import's columns from what Ai::Generations::InferCsvColumns makes of the file,
# for the user to confirm on the configuration step. Every header it names is checked against the
# file's real headers and every format against the importer's, so a wrong guess leaves a field
# unset rather than breaking the import. Its state lives in imports.column_inference:
# { "status" => "pending" | "applied" | "failed", "token" => "...", "confidence" => 0.9 }.
# The token names one upload: an answer is applied only while it is still the import's, so a
# replaced file or a configuration the user saved in the meantime wins over a late answer.
class Import::ColumnInference
  SAMPLE_LINES = 25
  MAX_LINE_CHARS = 2_000
  MAX_SAMPLE_CHARS = 16_000

  FIELD_DESCRIPTIONS = {
    "date" => "the transaction or trade date",
    "amount" => "the money amount of the row",
    "inflow" => "the money-in column, only when money in and money out have a column each (`amount` is then the money-out column)",
    "name" => "the description, payee or merchant",
    "category" => "a category the file assigns",
    "tags" => "tags or labels",
    "account" => "the account name, when the file holds several accounts",
    "notes" => "free-text notes or memo",
    "currency" => "the currency code of the row",
    "qty" => "the number of shares or units traded",
    "ticker" => "the security's ticker symbol",
    "price" => "the price per share or unit",
    "entity_type" => "the activity or row type (buy, sell, dividend, debit, credit)",
    "exchange_operating_mic" => "the exchange's MIC code"
  }.freeze

  KINDS = { "TransactionImport" => "bank or card transactions", "TradeImport" => "investment trades" }.freeze

  LABELS = FIELD_DESCRIPTIONS.keys.map { "#{_1}_col_label" }.freeze

  class << self
    # The file's rows below its first `rows_to_skip` lines, empty when they can't be parsed.
    def table_after(import, rows_to_skip)
      content = import.raw_file_str.to_s.lines.drop(rows_to_skip.to_i).join
      Import.parse_csv_str(content, col_sep: import.col_sep || ",")
    rescue CSV::MalformedCSVError
      CSV::Table.new([])
    end

    # Call once an uploaded CSV is saved. Whatever was inferred from an earlier file ends here.
    # Locked, so an answer for the earlier file that landed during the upload is seen and undone.
    def start_later(import, user:)
      infer = enabled?(import, user:)
      token = SecureRandom.uuid

      import.with_lock do
        infer &&= needed?(import)
        state = infer ? { "status" => "pending", "token" => token } : {}
        import.assign_attributes((infer ? unmapped(import) : {}).merge(column_inference: state))
        import.save!(validate: false)
      end

      InferCsvColumnsJob.perform_later(import, token) if infer
    end

    # A CSV imports without AI, so unlike a PDF its upload doesn't ask for it: the user's own
    # AI switch decides whether the file's first lines go to a model.
    def enabled?(import, user:)
      KINDS.key?(import.type) && !!user&.ai_enabled && Ai.available?(:extract_pdf, family: import.family, user:)
    end

    private
      # A Sure export, a mapping that fits the file, or a past import's that does, already says
      # what the columns are.
      def needed?(import)
        !import.recognized_csv? && [ import, import.suggested_template ].compact.none? { maps?(_1, import) }
      end

      # Whether the columns set on `source` are all in the import's file, required ones included.
      def maps?(source, import)
        required = import.required_column_keys.map { source["#{_1}_col_label"] }
        labels = source.values_at(*LABELS).compact_blank
        required.all?(&:present?) && (labels - table_after(import, source.rows_to_skip).headers).empty?
      end

      # Settings left from another file, back to a new import's.
      def unmapped(import)
        return { rows_to_skip: 0 } if import.values_at(*LABELS).all?(&:blank?)

        LABELS.index_with(nil).merge(
          rows_to_skip: 0, date_format: import.family.date_format, number_format: "1,234.56",
          amount_type_strategy: "signed_amount", signage_convention: "inflows_positive",
          amount_type_identifier_value: nil, amount_type_inflow_value: nil
        )
      end
  end

  def initialize(import, token:)
    @import, @token = import, token
  end

  # Runs the model and applies its answer while the import still waits for it. A busy local model
  # leaves the import pending: the job runs again.
  def call
    return unless current?

    value = generation.call.value!
    attributes = attributes_from(value)
    return fail!("no column matched") if attributes.empty?

    finish { import.update!(attributes.merge(column_inference: { "status" => "applied", "confidence" => value[:confidence] }.compact)) }
  rescue Ai::Error::Busy, ActiveRecord::Deadlocked
    raise
  rescue Ai::Error::Base, ActiveRecord::RecordInvalid => error
    fail!(error.class.name)
  rescue StandardError => error
    fail!(error.class.name)
    raise
  end

  private
    attr_reader :import, :token

    def current? = import.column_inference.values_at("status", "token") == [ "pending", token ]

    # @return [Boolean] whether the import was still waiting for this answer
    def finish
      import.with_lock do
        next false unless current?

        yield
        true
      end
    end

    def fail!(reason)
      import.restore_attributes
      return unless finish { import.update_columns(column_inference: { "status" => "failed" }) }

      DebugLogEntry.capture(category: "import", level: "warn", message: "CSV column inference failed",
                            source: self.class.name, family: import.family,
                            metadata: { import_id: import.id, import_type: import.type, reason: })
    end

    def generation
      Ai::Generations::InferCsvColumns.new(lines: sample_lines, fields: fields, kind: KINDS.fetch(import.type), family: import.family)
    end

    # For transactions, the columns that tell money in from money out: a type column
    # (custom_column), or a column of its own for money in (split_columns).
    def fields
      keys = import.column_keys.map(&:to_s)
      keys += %w[entity_type inflow] if import.is_a?(TransactionImport)
      FIELD_DESCRIPTIONS.slice(*keys)
    end

    def sample_lines
      budget = MAX_SAMPLE_CHARS
      lines = import.raw_file_str.to_s.delete_prefix("\uFEFF").each_line.first(SAMPLE_LINES).map { _1.chomp.truncate(MAX_LINE_CHARS) }
      lines.take_while { (budget -= _1.length) >= 0 }
    end

    # The answer as import attributes, keeping only headers the file has after skipping to the
    # header line, and formats the importer knows. Empty when it names no column of the file.
    def attributes_from(value)
      rows_to_skip = [ value[:header_line].to_i - 1, 0 ].max
      table = self.class.table_after(import, rows_to_skip)
      labels = labels_from(value[:columns] || {}, table.headers.compact)
      return {} if labels.empty?

      signs = sign_attributes(value, labels, table)
      # One of two amount columns alone would import only half of the money moved.
      labels = labels.except(:amount_col_label, :inflow_col_label) if value[:amount_sign] == "split_columns" && signs.empty?
      return {} if labels.empty?

      labels.merge(rows_to_skip:, **value.slice(:date_format, :number_format).compact, **signs)
    end

    # Parsed headers keep a BOM and the file's own spacing, which the model's answer doesn't, so
    # they are compared without either and the file's spelling is what's stored.
    def labels_from(columns, headers)
      by_key = headers.reverse.index_by { header_key(_1) }
      fields.keys.filter_map { |field|
        header = by_key[header_key(columns[field.to_sym])] if columns[field.to_sym].present?
        [ :"#{field}_col_label", header ] if header.present?
      }.to_h
    end

    def header_key(header) = header.to_s.delete_prefix("\uFEFF").squish.downcase

    # Only for transactions: a trade's signage_convention is about its quantity, which the
    # question about money in and out doesn't answer.
    def sign_attributes(value, labels, table)
      return {} unless import.is_a?(TransactionImport)

      case value[:amount_sign]
      when "inflows_positive", "inflows_negative"
        { amount_type_strategy: "signed_amount", signage_convention: value[:amount_sign] }
      when "split_columns"
        columns = labels.values_at(:amount_col_label, :inflow_col_label)
        columns.all? && columns.uniq.many? ? { amount_type_strategy: "split_columns" } : {}
      when "type_column"
        inflow = inflow_value(value[:inflow_value], labels[:entity_type_col_label], table)
        return {} unless inflow

        { amount_type_strategy: "custom_column", amount_type_identifier_value: inflow, amount_type_inflow_value: "inflows_positive" }
      else {}
      end
    end

    # Rows are matched to it exactly, so it has to be a value the type column holds, as written there.
    def inflow_value(answer, label, table)
      return if answer.blank? || label.blank?

      table.each.lazy.map { _1[label] }.find { _1.to_s.casecmp?(answer) }
    end
end

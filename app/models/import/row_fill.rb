# Fills the cells of a CSV import's rows that the column mapping couldn't read (a date written
# another way, an amount in the wrong column) from what Ai::Generations::FillCsvRows reads in them.
# An answer counts only when the row itself prints it, and only for a cell that is still unread, so
# neither an invented value nor the user's own edit is lost to it. Each filled cell is named in the
# row's ai_filled, which the clean step marks for review.
#
# Its state lives in imports.row_fill: { "status" => "pending" | "done" | "failed" | "too_many",
# "token" => "...", "filled" => 3 }. The token names one configuration of one file:
# Import clears the state when either changes, which drops a late answer.
class Import::RowFill
  # More unread rows than this mean a wrong mapping, which the user should correct instead.
  MAX_ROWS = 100

  # The cells filled for each type. A trade's quantity isn't: its sign decides buy or sell.
  FIELDS = { "TransactionImport" => %w[date amount], "TradeImport" => %w[date price] }.freeze

  class << self
    # Call once the import's rows are generated from its configuration.
    def start_later(import, user:)
      state = initial_state(import, user:)
      import.update_columns(row_fill: state)
      FillCsvRowsJob.perform_later(import, state["token"]) if state["status"] == "pending"
    end

    # The fields of `row` the mapping left without a readable value. A date that reads but is out
    # of range is the file's own, not one to look for again, unless a two-digit year was read as
    # one of the first century.
    def unread_fields(row)
      return [] if row.valid?

      FIELDS.fetch(row.import.type).select do |field|
        next false unless row.errors.key?(field)

        next true unless field == "date"

        date_format = row.import.date_format
        date = row.import.try_parse_date_sample(row.date.to_s, format: date_format)
        date.nil? || (!date_format.start_with?("%Y") && Date.iso8601(date).year < 100)
      end
    end

    private
      def initial_state(import, user:)
        return {} unless Import::ColumnInference.enabled?(import, user:)

        count = import.rows.reload.count { unread_fields(_1).any? }
        if count.zero? then {}
        elsif count > MAX_ROWS then { "status" => "too_many" }
        else { "status" => "pending", "token" => SecureRandom.uuid }
        end
      end
  end

  def initialize(import, token:)
    @import, @token = import, token
  end

  # A busy local model leaves the import pending: the job runs again.
  def call
    return unless current?

    unread = import.rows.ordered.select { self.class.unread_fields(_1).any? }
    @cells = unread.to_h { |row| [ row.source_row_number, cells_of(row) ] }
    answers = unread.any? ? generation(unread).call.value![:rows].index_by { _1[:id] } : {}

    finish do
      { "status" => "done", "filled" => apply(unread, answers) }
    end
  rescue Ai::Error::Busy, ActiveRecord::Deadlocked
    raise
  rescue Ai::Error::Base => error
    fail!(error)
  rescue StandardError => error
    fail!(error)
    raise
  end

  private
    attr_reader :import, :token

    def current? = import.row_fill.values_at("status", "token") == [ "pending", token ]

    # Stores the state the block returns, while the import still waits for this answer.
    def finish
      import.with_lock do
        next false unless current?

        import.update_columns(row_fill: yield)
        true
      end
    end

    def fail!(error)
      return unless finish { { "status" => "failed" } }

      DebugLogEntry.capture(category: "import", level: "warn", message: "CSV row filling failed",
                            source: self.class.name, family: import.family,
                            metadata: { import_id: import.id, import_type: import.type, reason: error.class.name })
    end

    def generation(rows)
      Ai::Generations::FillCsvRows.new(
        rows: rows.map { { id: _1.source_row_number, cells: @cells[_1.source_row_number] } },
        fields: FIELDS.fetch(import.type), columns:, date_format: import.date_format, signs:, type_value:, family: import.family
      )
    end

    # The row's own cells, as [header, value] pairs.
    def cells_of(row)
      import.csv_rows[row.source_row_number - 1].to_a.reject { |_, value| value.blank? }
    end

    def columns
      FIELDS.fetch(import.type).index_with { import["#{_1}_col_label"] }
        .merge("inflow" => import.inflow_col_label, "type" => (import.entity_type_col_label if signs == "custom_column")).compact_blank
    end

    # How the file shows money in and out, as Ai::Generations::FillCsvRows::SIGNS names it.
    def signs
      return unless import.is_a?(TransactionImport)

      import.amount_type_strategy == "signed_amount" ? import.signage_convention : import.amount_type_strategy
    end

    # The type column's value the user named, with the direction it stands for.
    def type_value
      return unless signs == "custom_column"

      value = import.amount_type_identifier_value.presence || import.amount_type_inflow_value
      treatment = import.amount_type_inflow_value.in?(Import::SIGNAGE_CONVENTIONS) ? import.amount_type_inflow_value : import.signage_convention
      [ value, treatment == "inflows_negative" ? "out" : "in" ]
    end

    # @return [Integer] how many rows got a value
    def apply(unread, answers)
      import.rows.where(id: unread.map(&:id)).to_a.count { |row| fill(row, answers[row.source_row_number] || {}) }
    end

    def fill(row, answer)
      cells = @cells.fetch(row.source_row_number)
      values = self.class.unread_fields(row).index_with { value_for(_1, answer, cells, row) }.compact
      original = row.slice(*values.keys)
      row.assign_attributes(values)
      row.valid?
      values.keys.select { row.errors.key?(_1) }.each { |field| row[field] = original[field]; values.delete(field) }
      return false if values.empty?

      row.ai_filled |= values.keys
      row.save!(validate: false)
    end

    def value_for(field, answer, cells, row)
      case field
      when "date" then date_value(answer[:date], cells)
      when "amount" then amount_value(answer, cells, row)
      else printed_number(answer[field.to_sym], cells, "price")&.to_s("F")
      end
    end

    # In the import's own date format, which the row is read with later.
    def date_value(answer, cells)
      date = Date.iso8601(answer.to_s)
      date.strftime(import.date_format) if cells.any? { Import::PrintedDate.new(_1.last, date_format: import.date_format).prints?(date) }
    rescue Date::Error
      nil
    end

    # Written so the import's setting reads it as the answer's direction. With a type column that
    # column decides, so the answer is dropped when they disagree or the row's type is one no
    # other row has.
    def amount_value(answer, cells, row)
      amount = printed_number(answer[:amount], cells, "amount", "inflow") or return
      return if answer[:direction].blank?

      by_type = import.amount_type_strategy == "custom_column"
      return if by_type && !known_type?(row)

      written = (by_type ? [ amount ] : [ amount, -amount ]).find do |value|
        reading = row.dup.tap { _1.amount = value.to_s("F") }
        value.zero? || (reading.signed_amount.negative? ? "in" : "out") == answer[:direction]
      end
      written&.to_s("F")
    end

    def known_type?(row)
      row.entity_type.present? && import.rows.where(entity_type: row.entity_type).where.not(id: row.id).exists?
    end

    # The answer's magnitude, when a cell of the row reads as it. A column that holds numbers in most
    # rows holds something of its own (a balance, a date, a reference), so only the field's own
    # columns count among those.
    def printed_number(answer, cells, *fields)
      number = answer&.to_d&.abs or return
      own = fields.filter_map { import["#{_1}_col_label"] }
      number if cells.any? do |header, cell|
        header ||= import.csv_headers.last   # pushed past it by a stray comma
        import.number_readings(cell).any? { _1.to_d.abs == number } && (own.include?(header) || !number_column?(header))
      end
    end

    def number_column?(header)
      @number_columns ||= {}
      @number_columns.fetch(header) do
        others = import.csv_rows.each_with_index.reject { |_, index| @cells.key?(index + 1) }.map(&:first)
        @number_columns[header] = others.any? && others.count { import.number_readings(_1[header]).any? } * 2 >= others.size
      end
    end
end

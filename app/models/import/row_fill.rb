# Fills the cells of a CSV import's rows that the column mapping couldn't read (a date written
# another way, an amount in the wrong column) from what Ai::Generations::FillCsvRows reads in them.
# An answer counts only when the row itself prints it, and only for a cell that is still unread, so
# neither an invented value nor the user's own edit is lost to it. Each filled cell is named in the
# row's ai_filled, which the clean step marks for review.
#
# Its state lives in imports.row_fill: { "status" => "pending" | "done" | "failed" | "too_many",
# "token" => "...", "filled" => 3, "left" => 1 }. The token names one configuration of one file:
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
    # of range is the file's own, not one to look for again.
    def unread_fields(row)
      return [] if row.valid?

      FIELDS.fetch(row.import.type).select do |field|
        next false unless row.errors.key?(field)

        field != "date" || row.import.try_parse_date_sample(row.date.to_s, format: row.import.date_format).nil?
      end
    end

    private
      def initial_state(import, user:)
        return {} unless Import::ColumnInference.enabled?(import, user:)

        count = import.rows.reload.count { unread_fields(_1).any? }
        if count.zero? then {}
        elsif count > MAX_ROWS then { "status" => "too_many", "left" => count }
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
      filled, left = apply(unread, answers)
      { "status" => "done", "filled" => filled, "left" => left }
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
        fields: FIELDS.fetch(import.type), columns:, date_format: import.date_format, signs:, family: import.family
      )
    end

    # The row's own cells, as [header, value] pairs.
    def cells_of(row)
      import.csv_rows[row.source_row_number - 1].to_a.reject { |_, value| value.blank? }
    end

    def columns
      FIELDS.fetch(import.type).index_with { import["#{_1}_col_label"] }.merge("inflow" => import.inflow_col_label).compact_blank
    end

    # How the file shows money in and out, as Ai::Generations::FillCsvRows::SIGNS names it.
    def signs
      return unless import.is_a?(TransactionImport)

      import.amount_type_strategy == "signed_amount" ? import.signage_convention : import.amount_type_strategy
    end

    # @return [Array(Integer, Integer)] how many rows got a value, and how many still lack one
    def apply(unread, answers)
      rows = import.rows.where(id: unread.map(&:id)).to_a
      filled = rows.count { |row| fill(row, answers[row.source_row_number] || {}) }
      [ filled, rows.count { self.class.unread_fields(_1).any? } ]
    end

    def fill(row, answer)
      cells = @cells.fetch(row.source_row_number).map { _1.last.to_s }
      values = self.class.unread_fields(row).index_with { value_for(_1, answer, cells) }.compact
      original = row.slice(*values.keys)
      row.assign_attributes(values)
      row.valid?
      values.keys.select { row.errors.key?(_1) }.each { |field| row[field] = original[field]; values.delete(field) }
      return false if values.empty?

      row.ai_filled |= values.keys
      row.save!(validate: false)
    end

    def value_for(field, answer, cells)
      case field
      when "date" then date_value(answer[:date], cells)
      when "amount" then amount_value(answer, cells)
      else printed_number(answer[field.to_sym], cells)&.to_s("F")
      end
    end

    # In the import's own date format, which the row is read with later.
    def date_value(answer, cells)
      date = Date.iso8601(answer.to_s)
      date.strftime(import.date_format) if cells.any? { prints_date?(_1, date) }
    rescue Date::Error
      nil
    end

    # Whether a cell holds the date's day and year as separate numbers, or the date run together.
    def prints_date?(cell, date)
      return true if cell.include?(date.strftime("%Y%m%d"))

      numbers = cell.scan(/\d+/).map(&:to_i)
      day = numbers.index(date.day) or return false
      numbers.delete_at(day)
      numbers.intersect?([ date.year, date.year % 100 ])
    end

    # Signed the way the import's setting reads it. With a type column that column decides the
    # direction; otherwise an answer without one can't be used.
    def amount_value(answer, cells)
      amount = printed_number(answer[:amount], cells) or return
      return amount.to_s("F") if import.amount_type_strategy == "custom_column"
      return if answer[:direction].blank?

      inflows_negative = import.amount_type_strategy == "signed_amount" && import.signage_convention == "inflows_negative"
      ((answer[:direction] == "in") ^ inflows_negative ? amount : -amount).to_s("F")
    end

    # The answer's magnitude, when a cell reads as it in any number format.
    def printed_number(answer, cells)
      number = answer&.to_d&.abs or return
      number if cells.any? { |cell| import.number_readings(cell).any? { _1.to_d.abs == number } }
    end
end

# Asks the model about the statement lines the counterparty rules left open: lines read as the
# family's own money on generic evidence alone (a wallet top-up, a SELF marker) and lines left
# unknown. A line the model cannot place gets a question for the reviewer, kept in the row's
# counterparty reasons; nothing about how the line will import changes, and a line the reviewer
# has already decided is left alone. A failure is not the import's: the lines keep what the
# rules gave them.
class PdfImport::AmbiguityReview
  REASON_CODE = "ai_review".freeze

  def self.enabled?(import)
    import.counterparty_classification_enabled? && Ai.available?(:extract_pdf, family: import.family)
  end

  def initialize(pdf_import, cancelled: nil)
    @pdf_import, @cancelled = pdf_import, cancelled
  end

  # [[row id, verdict, question], ...] for the lines the model answered; nothing is written.
  # The caller saves them under the import's claim, with PdfImport#record_ambiguity_reviews.
  def call
    return [] if rows.empty?

    reviews = Ai::Generations::ReviewStatementLines.new(lines: inputs, family: pdf_import.family)
                                                   .call(cancelled:).value!.fetch(:reviews)
    reviews.filter_map do |review|
      row = rows_by_index[review[:id]]
      [ row.id, review[:verdict], review[:question].presence ] if row
    end
  rescue Ai::Error::Cancelled
    raise
  rescue Ai::Error::Base => error
    Rails.logger.warn("[PdfImport::AmbiguityReview] skipped: #{error.class.name}")
    []
  end

  # Lines the rules were not sure of: own money on generic evidence, or unknown.
  def rows
    @rows ||= pdf_import.rows.where(counterparty_user_set: false).where(
      "counterparty_class = 'unknown' OR (counterparty_class = 'internal_untracked' AND counterparty_untracked_account_id IS NULL)"
    ).order(:source_row_number).to_a
  end

  # Keeps the model's answers on the lines they are about, replacing an earlier answer.
  def self.record(pdf_import, reviews)
    reviews.each do |row_id, verdict, question|
      row = pdf_import.rows.find_by(id: row_id)
      next if row.nil? || row.counterparty_user_set

      reasons = Array(row.counterparty_reasons).reject { _1["code"] == REASON_CODE }
      row.update_columns(counterparty_reasons: reasons + [ { "code" => REASON_CODE, "verdict" => verdict, "question" => question } ])
    end
  end

  private
    attr_reader :pdf_import, :cancelled

    def rows_by_index = @rows_by_index ||= rows.index_by(&:source_row_number)

    def inputs
      rows.map do |row|
        amount = row.amount.to_d
        { id: row.source_row_number, direction: amount.negative? ? "out" : "in", amount: amount.abs.to_s("F"),
          read_as: row.counterparty_class == "unknown" ? "unknown" : "own_money", text: [ row.name, row.original_name ].compact_blank.uniq.join(" ") }
      end
    end
end

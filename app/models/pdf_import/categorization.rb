# Suggests a category from the family's own for each statement row that came with none, so the
# review page shows them before anything is published (publishing maps a row's category name to
# the family's category). It runs only when the family has AI categorization on: its built-in
# rule is active and a route for :categorize is configured. Rows that are transfers between
# the family's accounts need none. A failure is not the import's: the rows keep no category.
class PdfImport::Categorization
  ACTION_TYPE = "auto_categorize".freeze

  def self.enabled?(family)
    family.rules.where(active: true).joins(:actions).where(rule_actions: { action_type: ACTION_TYPE }).exists? &&
      Ai.available?(:categorize, family:)
  end

  def initialize(pdf_import, cancelled: nil)
    @pdf_import, @cancelled = pdf_import, cancelled
  end

  # The rows and their category names, [[row ids, name], ...]; nothing is written. The caller
  # saves them under the import's claim.
  def call
    return [] if rows.empty? || categories.empty?

    decisions = Ai::Generations::CategorizeTransactions.new(transactions: inputs, categories:, family:)
                                                       .call(cancelled:).value!.fetch(:categorizations)
    decisions.group_by { _1[:category_name] }.filter_map do |name, group|
      next if name.blank?

      [ group.map { _1[:transaction_id] }.select { ids.include?(_1.to_s) }, name ]
    end
  rescue Ai::Error::Cancelled
    raise
  rescue Ai::Error::Base => error
    Rails.logger.warn("[PdfImport::Categorization] skipped: #{error.class.name}")
    []
  end

  private
    attr_reader :pdf_import, :cancelled

    delegate :family, to: :pdf_import

    def rows
      @rows ||= pdf_import.rows.where(category: [ nil, "" ], counterparty_class: nil).where.not(name: [ nil, "" ])
                          .order(:source_row_number).to_a
    end

    def ids = @ids ||= rows.map { _1.id.to_s }.to_set

    def categories
      @categories ||= family.categories.map do |category|
        { id: category.id, name: category.name, is_subcategory: category.subcategory?, parent_id: category.parent_id }
      end
    end

    # Statement amounts are signed from the account's side: money out is negative.
    def inputs
      rows.map do |row|
        amount = row.amount.to_d
        { id: row.id, amount: amount.abs, classification: amount.negative? ? "expense" : "income",
          description: [ row.name, row.notes ].compact_blank.join(" "), merchant: nil }
      end
    end
end

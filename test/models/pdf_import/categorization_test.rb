require "test_helper"

class PdfImport::CategorizationTest < ActiveSupport::TestCase
  ai_capsule!

  setup do
    @import = imports(:pdf)
    @family = @import.family
    @category = @family.categories.order(:name).first
    @family.rules.destroy_all
  end

  test "only a family with AI categorization on and a route for it" do
    use_ai_routes(embed: [])
    assert_not PdfImport::Categorization.enabled?(@family), "no rule"

    @family.add_classifier_rule!("auto_categorize", active: false)
    assert_not PdfImport::Categorization.enabled?(@family), "rule off"

    @family.rules.update_all(active: true)
    assert PdfImport::Categorization.enabled?(@family)

    use_ai_routes(categorize: [])
    assert_not PdfImport::Categorization.enabled?(@family), "no route"
  end

  test "answers are the family's category names for rows with none, transfers left out" do
    kept = @import.rows.create!(source_row_number: 1, date: "01/05/2024", amount: "-10.0", name: "Coffee Shop", currency: "USD")
    @import.rows.create!(source_row_number: 2, date: "01/06/2024", amount: "-5.0", name: "Already", category: "Other", currency: "USD")
    @import.rows.create!(source_row_number: 3, date: "01/07/2024", amount: "-9.0", name: "Move", counterparty_class: "external", currency: "USD")
    use_ai_routes(embed: [])
    requests = stub_ai(:categorize) do |request|
      ids = request.schema.deep_stringify_keys.dig("properties", "categorizations", "items", "properties", "transaction_id", "enum")
      { categorizations: ids.map { { transaction_id: _1, category_name: @category.name } } }
    end

    answers = PdfImport::Categorization.new(@import).call

    assert_equal [ [ [ kept.id.to_s ], @category.name ] ], answers
    assert_equal 1, requests.size
    assert_equal 0, @import.rows.where(category: @category.name).count, "nothing is written by the call itself"
  end

  test "a failed model call leaves the rows as they were" do
    @import.rows.create!(source_row_number: 1, date: "01/05/2024", amount: "-10.0", name: "Coffee Shop", currency: "USD")
    use_ai_routes(embed: [])
    stub_ai(:categorize, raises: Ai::Error::Upstream.new("down"))

    assert_equal [], PdfImport::Categorization.new(@import).call
  end
end

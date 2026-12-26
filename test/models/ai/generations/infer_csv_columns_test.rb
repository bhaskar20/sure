require "test_helper"

# What a CSV's columns mean, from its first lines.
class Ai::Generations::InferCsvColumnsTest < ActiveSupport::TestCase
  ai_capsule!
  setup do
    use_ai_routes(extract_pdf: %w[gpu/qwen3-8b])
    @family = families(:dylan_family)
  end

  test "sends the numbered lines and the fields to map, and reads the mapping" do
    requests = stub_ai(:extract_pdf, returns: { header_line: 2, columns: { date: "Buchungstag", amount: "Betrag" }, date_format: "%d.%m.%Y",
                                                number_format: "1.234,56", amount_sign: "inflows_positive", inflow_value: nil, confidence: 0.8 })

    result = Ai::Generations::InferCsvColumns.new(lines: [ "Konto 123", "Buchungstag;Betrag", "01.03.2024;-12,50" ],
                                                  fields: { "date" => "the date", "amount" => "the amount" },
                                                  kind: "bank or card transactions", family: @family).call

    assert result.success?
    assert_equal [ 2, "Buchungstag", "%d.%m.%Y" ], [ result.value[:header_line], result.value.dig(:columns, :date), result.value[:date_format] ]
    assert_match "Exports come from many banks", requests.sole.instructions
    assert_match "2: Buchungstag;Betrag", requests.sole.input
    assert_match "`amount`: the amount", requests.sole.input
  end

  test "every import type's schema stays within Anthropic's 16 nullable properties" do
    [ imports(:transaction), imports(:trade) ].each do |import|
      schema = Import::ColumnInference.new(import, token: "t").send(:generation).schema
      nullable = [ *schema[:properties].values, *schema.dig(:properties, :columns, :properties).values ].count { Array(_1[:type]).include?("null") }

      assert_operator nullable, :<=, 16, import.type
    end
  end

  test "a date format the importer doesn't know is dropped" do
    stub_ai(:extract_pdf, returns: { header_line: 1, columns: {}, date_format: "%Y-%d-%m", number_format: nil, amount_sign: nil,
                                     inflow_value: nil, confidence: 0.5 })

    result = Ai::Generations::InferCsvColumns.new(lines: [ "a" ], fields: {}, kind: "bank or card transactions", family: @family).call

    assert_nil result.value[:date_format]
  end
end

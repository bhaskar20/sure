require "test_helper"

# The values of CSV rows the column mapping couldn't read.
class Ai::Generations::FillCsvRowsTest < ActiveSupport::TestCase
  ai_capsule!
  setup { use_ai_routes(extract_pdf: %w[gpu/qwen3-8b]) }

  test "sends each row's cells with the mapped columns, and reads the answers by row number" do
    requests = stub_ai(:extract_pdf, returns: { rows: [ { id: "7", date: "2024-03-01", amount: "12.5", direction: "sideways" } ] })

    value = generation(signs: "split_columns", columns: { "date" => "Day", "amount" => "Out", "inflow" => "In" }).call!

    assert_equal [ { id: 7, date: "2024-03-01", amount: 12.5, direction: nil } ], value[:rows]
    assert_match "7: Day=1 March 24 | Out=12.50", requests.sole.input
    assert_match 'The `amount` is usually in the column "Out"', requests.sole.input
    assert_match 'the column "In" holds money in', requests.sole.input
    assert_match '"direction": "out"', requests.sole.instructions
  end

  test "a trade is asked for its price and no direction" do
    requests = stub_ai(:extract_pdf, returns: { rows: [ { id: 7, date: nil, price: 3 } ] })

    generation(fields: %w[date price], signs: nil).call!

    assert_match "`price`", requests.sole.instructions
    assert_no_match(/direction/, requests.sole.instructions)
  end

  private
    def generation(fields: %w[date amount], signs: "inflows_positive", columns: { "date" => "Day" })
      Ai::Generations::FillCsvRows.new(rows: [ { id: 7, cells: [ [ "Day", "1 March 24" ], [ "Out", "12.50" ] ] } ],
                                       fields:, columns:, date_format: "%Y-%m-%d", signs:, family: families(:dylan_family))
    end
end

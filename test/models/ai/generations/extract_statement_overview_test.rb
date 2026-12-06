require "test_helper"

class Ai::Generations::ExtractStatementOverviewTest < ActiveSupport::TestCase
  ai_capsule!

  test "an overview takes the details from the first page that shows them and the closing balance from the last" do
    generation = Ai::Generations::ExtractStatementOverview.new(units: [], file: DocumentFile.new(""), family: nil)

    merged = generation.merge_values([
      { bank_name: "YourBank", currency: nil, opening_balance: 100.0, closing_balance: nil, statement_period: { start_date: "2019-02-01", end_date: nil } },
      { bank_name: nil, currency: "USD", opening_balance: nil, closing_balance: 250.0, statement_period: { start_date: nil, end_date: "2019-02-28" } }
    ])

    assert_equal [ "YourBank", "USD", 100.0, 250.0 ], merged.values_at(:bank_name, :currency, :opening_balance, :closing_balance)
    assert_equal({ start_date: "2019-02-01", end_date: "2019-02-28" }, merged[:statement_period])
    assert_raises(Ai::Error::InvalidOutput) { generation.merge_values([]) }
  end
end

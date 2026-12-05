require "test_helper"

class Ai::Generations::CleanTransactionNamesTest < ActiveSupport::TestCase
  ai_capsule!

  ROWS = [
    { id: 0, name: "TRF TOP-UP TO PAYLAH! : 93415445" },
    { id: 1, name: "SALARY ACME PTE LTD" },
    { id: 2, name: "NTUC FP-BEDOK 1234" }
  ].freeze

  setup do
    use_ai_routes
    @family = families(:dylan_family)
  end

  test "each row is sent as its id and name, and answers are matched back by id" do
    requests = stub_ai(:extract_pdf) do |request|
      { names: request.input.lines.map { |line| { id: line.split("\t").first.to_i, name: "Name #{line.split("\t").first}" } } }
    end

    value = Ai::Generations::CleanTransactionNames.new(rows: ROWS, family: @family).call!

    assert_equal({ 0 => "Name 0", 1 => "Name 1", 2 => "Name 2" }, value[:names].to_h { [ _1[:id], _1[:name] ] })
    assert_equal "transaction_names", requests.first.schema_name
    assert_includes requests.first.input, "0\tTRF TOP-UP TO PAYLAH! : 93415445"
  end

  test "rows are batched by the model's batch size and merged by id" do
    use_ai_model_settings(batch_size: 2)
    requests = stub_ai(:extract_pdf) do |request|
      { names: request.input.lines.map { |line| { id: line.split("\t").first.to_i, name: "Clean" } } }
    end

    value = Ai::Generations::CleanTransactionNames.new(rows: ROWS, family: @family).call!

    assert_equal 2, requests.size
    assert_equal [ 0, 1, 2 ], value[:names].map { _1[:id] }.sort
  end

  test "an answer with no names is unusable, and answers without an id are dropped" do
    generation = Ai::Generations::CleanTransactionNames.new(rows: ROWS, family: @family)

    assert_raises(Ai::Error::InvalidOutput) { generation.coerce({ "names" => [] }) }
    assert_equal [ { id: 1, name: "Salary" } ], generation.coerce({ "names" => [ { "id" => "1", "name" => "Salary" }, { "name" => "x" } ] })[:names]
  end
end

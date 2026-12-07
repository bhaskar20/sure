require "test_helper"

class Ai::Generations::ReviewStatementLinesTest < ActiveSupport::TestCase
  ai_capsule!

  LINES = [
    { id: 1, direction: "out", amount: "100.0", read_as: "own_money", text: "TRF TOP-UP TO PAYLAH! : 93415445" },
    { id: 2, direction: "in", amount: "50.0", read_as: "unknown", text: "SALARY ACME PTE LTD" }
  ].freeze

  setup do
    use_ai_routes
    @family = families(:dylan_family)
  end

  test "each line is sent with its direction and how the rules read it, and answers are matched by id" do
    requests = stub_ai(:extract_pdf) do |request|
      { reviews: request.input.lines.map { |line| { id: line.split("\t").first.to_i, verdict: "unsure", question: "Is this yours?" } } }
    end

    value = Ai::Generations::ReviewStatementLines.new(lines: LINES, family: @family).call!

    assert_equal [ 1, 2 ], value[:reviews].map { _1[:id] }.sort
    assert_equal "statement_line_reviews", requests.first.schema_name
    assert_includes requests.first.input, "1\tout\t100.0\town_money\tTRF TOP-UP TO PAYLAH! : 93415445"
  end

  test "an answer with a verdict outside the three is dropped" do
    generation = Ai::Generations::ReviewStatementLines.new(lines: LINES, family: @family)

    reviews = generation.coerce({ "reviews" => [ { "id" => 1, "verdict" => "own_money", "question" => nil }, { "id" => 2, "verdict" => "maybe", "question" => "?" } ] })[:reviews]

    assert_equal [ 1 ], reviews.map { _1[:id] }
  end
end

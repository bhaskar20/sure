require "test_helper"

class Ai::Generations::CategorizeTransactionsTest < ActiveSupport::TestCase
  ai_capsule!
  CHAT_URL = "http://gpu.local:8080/v1/chat/completions".freeze
  CATEGORIES = [
    { id: "c1", name: "Restaurants" }, { id: "c2", name: "Coffee Shops" }, { id: "c3", name: "Gas & Fuel" }
  ].freeze

  def coerce(answer)
    Ai::Generations::CategorizeTransactions.new(transactions: [ { id: "t1" } ], categories: CATEGORIES, family: nil).coerce(answer)
  end

  def name_for(model_answer) = coerce({ "categorizations" => [ { "transaction_id" => "t1", "category_name" => model_answer } ] })[:categorizations].first[:category_name]

  test "a model's category name maps onto the family's spelling: exact, case aside, or fuzzy" do
    assert_equal "Restaurants", name_for("Restaurants")
    assert_equal "Coffee Shops", name_for("coffee shops")
    assert_equal "Coffee Shops", name_for("Coffee Shop")
    assert_equal "Gas & Fuel", name_for("fuel")
    assert_nil name_for("Groceries")
    assert_nil name_for("null")
    assert_nil name_for("@@")
  end

  test "a short category isn't matched inside a longer answer, and the longest contained name wins" do
    generation = Ai::Generations::CategorizeTransactions.new(transactions: [ { id: "t1" } ], family: nil,
                                                             categories: [ { id: "c1", name: "Car" }, { id: "c2", name: "Health" } ])
    name = ->(answer) { generation.coerce({ "categorizations" => [ { "transaction_id" => "t1", "category_name" => answer } ] })[:categorizations].first[:category_name] }

    assert_equal "Health", name.("Healthcare")
    assert_nil name.("Carpet cleaning")
    assert_equal "Car", name.("car")
  end

  test "a family category with no ASCII letters isn't a fuzzy match for every unknown name" do
    generation = Ai::Generations::CategorizeTransactions.new(transactions: [ { id: "t1" } ], family: nil,
                                                             categories: [ { id: "c1", name: "食品" }, { id: "c2", name: "Restaurants" } ])
    value = generation.coerce({ "categorizations" => [ { "transaction_id" => "t1", "category_name" => "Groceries" } ] })

    assert_nil value[:categorizations].first[:category_name]
  end

  test "auto accepts a complete answer whose nulls are explicit, without asking again" do
    [ "null", nil ].each do |null|
      requests = stub_chat(answer("t1" => "Restaurants", "t2" => null, "t3" => null, "t4" => null))

      assert_equal [ "Restaurants", nil, nil, nil ], categorize(4)
      assert_equal %w[json_schema], formats(requests)
    end
  end

  test "auto accepts a complete answer that is null for every transaction" do
    requests = stub_chat(answer("t1" => "null", "t2" => "null", "t3" => "null"))

    assert_equal [ nil, nil, nil ], categorize(3)
    assert_equal %w[json_schema], formats(requests)
  end

  test "auto asks again when most transactions are missing from the answer" do
    requests = stub_chat(answer("t1" => "null"), answer("t1" => "Restaurants", "t2" => "null", "t3" => "null"))

    assert_equal [ "Restaurants", nil, nil ], categorize(3)
    assert_equal %w[json_schema json_object], formats(requests)
  end

  test "auto counts explicit nulls as blank when any transaction is missing" do
    requests = stub_chat(answer("t1" => "null", "t2" => "null", "t3" => "null"),
                         answer("t1" => "Restaurants", "t2" => "null", "t3" => "null", "t4" => "null"))

    assert_equal [ "Restaurants", nil, nil, nil ], categorize(4)
    assert_equal %w[json_schema json_object], formats(requests)
  end

  test "auto asks again when the answer is empty" do
    requests = stub_chat({ categorizations: [] }, {}, answer("t1" => "Restaurants", "t2" => "null"))

    assert_equal [ "Restaurants", nil ], categorize(2)
    assert_equal [ "json_schema", "json_object", nil ], formats(requests)
  end

  test "auto asks again when most categories are left out or aren't the family's" do
    unknown = { categorizations: [ { transaction_id: "t1" }, { transaction_id: "t2", category_name: "Groceries" },
                                   { transaction_id: "t3", category_name: "null" } ] }
    requests = stub_chat(unknown, answer("t1" => "Restaurants", "t2" => "null", "t3" => "null"))

    assert_equal [ "Restaurants", nil, nil ], categorize(3)
    assert_equal %w[json_schema json_object], formats(requests)
  end

  test "explicit nulls are recognized under the names models use instead of the schema's" do
    requests = stub_chat({ results: [ { id: "t1", category: "null" }, { id: "t2", category: nil } ] })

    assert_equal [ nil, nil ], categorize(2)
    assert_equal %w[json_schema], formats(requests)
  end

  private
    # The category name of each transaction, in `auto` mode over the real transport.
    def categorize(count)
      use_ai_routes(categorize: %w[gpu/qwen3-8b])
      transactions = Array.new(count) { |i| { id: "t#{i + 1}", description: "ROW #{i + 1}" } }
      result = Ai::Generations::CategorizeTransactions.new(transactions:, categories: CATEGORIES, family: families(:dylan_family)).call
      result.value![:categorizations].map { _1[:category_name] }
    end

    def answer(names) = { categorizations: names.map { |id, name| { transaction_id: id, category_name: name } } }

    # Answers in order (the last one repeats), streamed as a local server does, and records each
    # request's body.
    def stub_chat(*answers)
      requests = []
      stub_request(:post, CHAT_URL).to_return(lambda do |request|
        requests << JSON.parse(request.body)
        content = (answers.size > 1 ? answers.shift : answers.first).to_json
        chunk = { id: "c1", object: "chat.completion.chunk", model: requests.last["model"] }
        events = [ chunk.merge(choices: [ { index: 0, delta: { role: "assistant", content: }, finish_reason: nil } ]),
                   chunk.merge(choices: [ { index: 0, delta: {}, finish_reason: "stop" } ],
                               usage: { prompt_tokens: 100, completion_tokens: 5, total_tokens: 105 }) ]
        { status: 200, headers: { "Content-Type" => "text/event-stream" },
          body: events.map { "data: #{_1.to_json}\n\n" }.join + "data: [DONE]\n\n" }
      end)
      requests
    end

    def formats(requests) = requests.map { _1.dig("response_format", "type") }
end

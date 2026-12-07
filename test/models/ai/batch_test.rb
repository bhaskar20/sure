require "test_helper"

class Ai::BatchTest < ActiveSupport::TestCase
  Model = Struct.new(:batch_size, :context_window, :max_output_tokens)

  setup do
    @model = Model.new(100, 32_768, 4_096)
    @items = Array.new(20) { _1 }
  end

  test "a slice fills the window left after the prompt and the answer" do
    slice = Ai::Batch.first_slice(@items, model: @model, fixed_tokens: 1_000, cost: ->(_) { 1_000 })

    assert_equal 20, slice.size, "all twenty fit in the 27,672 tokens left"
  end

  test "a feature's token limit keeps a request below the window, but never empty" do
    slice = Ai::Batch.first_slice(@items, model: @model, fixed_tokens: 1_000, cost: ->(_) { 1_000 }, limit: 3_000)
    assert_equal 3, slice.size

    oversized = Ai::Batch.first_slice(@items, model: @model, fixed_tokens: 1_000, cost: ->(_) { 5_000 }, limit: 3_000)
    assert_equal [ 0 ], oversized, "an item over the limit on its own still goes"
  end

  test "a limit applies to a model with no known window" do
    model = Model.new(100, nil, nil)

    assert_equal 2, Ai::Batch.first_slice(@items, model:, fixed_tokens: 0, cost: ->(_) { 1_000 }, limit: 2_500).size
    assert_equal 20, Ai::Batch.first_slice(@items, model:, fixed_tokens: 0, cost: ->(_) { 1_000 }).size
  end
end

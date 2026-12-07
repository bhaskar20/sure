require "test_helper"

class PdfImport::AmbiguityReviewTest < ActiveSupport::TestCase
  ai_capsule!

  setup do
    @import = imports(:pdf)
    use_ai_routes
    @topup = @import.rows.create!(source_row_number: 1, date: "01/05/2024", amount: "-100.0", name: "PayLah! top-up", currency: "USD", counterparty_class: "internal_untracked")
    @unknown = @import.rows.create!(source_row_number: 2, date: "01/06/2024", amount: "50.0", name: "Transfer", currency: "USD", counterparty_class: "unknown")
    @external = @import.rows.create!(source_row_number: 3, date: "01/07/2024", amount: "-9.0", name: "Coffee", currency: "USD", counterparty_class: "external")
    @decided = @import.rows.create!(source_row_number: 4, date: "01/08/2024", amount: "-5.0", name: "Wallet", currency: "USD", counterparty_class: "internal_untracked", counterparty_user_set: true)
  end

  test "only lines the rules left open are asked about" do
    assert_equal [ @topup.id, @unknown.id ], PdfImport::AmbiguityReview.new(@import).rows.map(&:id)
  end

  test "answers come back per row with the model's verdict and question" do
    requests = stub_ai(:extract_pdf) do |request|
      { reviews: request.input.lines.map { |line| { id: line.split("\t").first.to_i, verdict: "unsure", question: "Whose wallet?" } } }
    end

    answers = PdfImport::AmbiguityReview.new(@import).call

    assert_equal [ [ @topup.id, "unsure", "Whose wallet?" ], [ @unknown.id, "unsure", "Whose wallet?" ] ], answers.sort_by { [ @topup.id, @unknown.id ].index(_1.first) }
    assert_equal 1, requests.size
  end

  test "a failed model call leaves the lines as they were" do
    stub_ai(:extract_pdf) { raise Ai::Error::Unavailable.new("down") }

    assert_equal [], PdfImport::AmbiguityReview.new(@import).call
  end

  test "recording keeps the question on the row until the reviewer decides, and replaces an earlier one" do
    PdfImport::AmbiguityReview.record(@import, [ [ @topup.id, "unsure", "First?" ], [ @decided.id, "unsure", "Ignored" ] ])
    PdfImport::AmbiguityReview.record(@import, [ [ @topup.id, "unsure", "Whose wallet?" ] ])

    assert_equal "Whose wallet?", @topup.reload.counterparty_question
    assert_equal 1, @topup.counterparty_reasons.count { _1["code"] == "ai_review" }
    assert_nil @decided.reload.counterparty_question
    assert_equal 1, @import.counterparty_summary(users(:family_admin))[:questions]

    @topup.update!(counterparty_user_set: true)
    assert_nil @topup.counterparty_question
    assert_equal 0, @import.counterparty_summary(users(:family_admin))[:questions]
  end
end

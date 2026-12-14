require "test_helper"

# What a payslip, bill or receipt says was paid or is due.
class Ai::Generations::ExtractPaymentDocumentTest < ActiveSupport::TestCase
  ai_capsule!
  setup do
    use_ai_routes(extract_pdf: %w[gpu/qwen3-8b])
    @family = families(:dylan_family)
  end

  test "reads a bill, naming the document type in the request" do
    requests = stub_ai(:extract_pdf, returns: answer)

    result = generation([ Ai::PdfReading::Unit.text("Electricity bill", page: 1) ], "bill").call

    assert result.success?
    assert_equal [ "City Power", 84.2, "monthly" ], result.value.values_at(:counterparty, :amount, :frequency)
    assert_match "payslips, bills and receipts", requests.sole.instructions
    assert_match "details of this bill", requests.sole.input
  end

  test "a frequency Sure doesn't know is dropped, and each field comes from the first batch that printed it" do
    merged = generation([], "bill").merge_values([ answer.merge(amount: nil, frequency: "fortnightly"), answer.merge(amount: 90.0) ])

    assert_equal 90.0, merged[:amount]
    assert_equal "fortnightly", merged[:frequency], "merging keeps what each batch coerced"

    stub_ai(:extract_pdf, returns: answer.merge(frequency: "fortnightly"))
    assert_nil generation([ Ai::PdfReading::Unit.text("bill", page: 1) ], "bill").call.value[:frequency]
  end

  private
    def generation(units, document_type)
      Ai::Generations::ExtractPaymentDocument.new(units:, file: DocumentFile.new("%PDF"), family: @family, document_type:)
    end

    def answer
      { counterparty: "City Power", currency: "USD", document_date: "2024-03-01", amount: 84.2, gross_pay: nil,
        total_deductions: nil, net_pay: nil, due_date: "2024-03-20", frequency: "monthly", account_reference: "ACCT-1",
        payment_url: "https://pay.example.com", description: "Electricity, February", page: 1 }
    end
end

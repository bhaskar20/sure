# What a payslip, bill or receipt says was paid or is due: who, how much, when and how often.
# PdfImport turns a payslip or receipt into one transaction and a bill into a declared bill.
class Ai::Generations::ExtractPaymentDocument < Ai::Generation
  include Ai::PdfReading::Pages

  feature :extract_pdf
  prompt "extract_payment_document"
  schema_name "payment_document"

  schema({
    type: "object",
    properties: {
      counterparty: NULLABLE_STRING, currency: NULLABLE_STRING, document_date: NULLABLE_STRING,
      amount: NULLABLE_NUMBER, gross_pay: NULLABLE_NUMBER, total_deductions: NULLABLE_NUMBER, net_pay: NULLABLE_NUMBER,
      due_date: NULLABLE_STRING,
      frequency: { type: %w[string null], enum: RecurringTransaction::FrequencyPreset::PRESETS + [ nil ] },
      account_reference: NULLABLE_STRING, payment_url: NULLABLE_STRING, description: NULLABLE_STRING,
      page: { type: %w[integer null] }
    },
    required: %w[counterparty currency document_date amount gross_pay total_deductions net_pay due_date frequency
                 account_reference payment_url description page],
    additionalProperties: false
  }.freeze)

  attr_reader :document_type

  # document_type: the PdfImport's (payslip, bill or receipt), so the prompt says what to look for.
  def initialize(document_type: nil, **options)
    super(**options)
    @document_type = document_type
  end

  def arguments = super.merge(document_type:)

  def prompt_locals = super.merge(document_type: document_type.to_s.humanize(capitalize: false))

  # Each field from the first batch that printed it: these documents lead with their summary.
  def merge_values(values)
    raise Ai::Error::InvalidOutput, "no extraction answered" if values.empty?

    schema[:properties].keys.to_h { |key| [ key, values.lazy.map { _1[key] }.find { !_1.nil? && _1 != "" } ] }
  end
end

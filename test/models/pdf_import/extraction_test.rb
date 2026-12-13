require "test_helper"

class PdfImport::ExtractionTest < ActiveSupport::TestCase
  ai_capsule!

  HISTORY_TEXT = [
    "Saturday, 15 Nov 2026",
    "COFFEE PLACE                              SGD - 4.50",
    "BOOK SHOP                                 SGD - 12.00",
    "Thursday, 13 Nov 2026",
    "SALARY EXAMPLE CO                         SGD 2,500.00"
  ].join("\n").freeze

  setup do
    use_ai_routes
    @family = accounts(:depository).family
    statement = AccountStatement.create_from_upload!(
      family: @family,
      account: nil,
      file: uploaded_file(
        filename: "statement.pdf",
        content_type: "application/pdf",
        content: file_fixture("imports/sample_bank_statement.pdf").binread
      )
    )
    @import = PdfImport.create_from_statement!(statement: statement.reload)
    @import.update!(document_type: "bank_statement")
  end

  test "Auto reads a dated history with the rules, without asking the model for the rows" do
    DocumentFile.any_instance.stubs(:text_pages).returns([ HISTORY_TEXT ])
    requests = answer_enrichment

    result = PdfImport::Extraction.new(@import).call

    assert_equal [ -4.5, -12.0, 2500.0 ], result.data["transactions"].map { _1["amount"] }
    assert_equal({ read_with: "rules", read_model: nil, extraction_checks: PdfImport::Extraction::RULES_CHECKS }, result.attributes)
    assert_not_includes requests.map(&:schema_name), "bank_statement"
  end

  test "reading as a named way skips the rules" do
    DocumentFile.any_instance.stubs(:text_pages).returns([ HISTORY_TEXT ])
    requests = answer_enrichment(statement: statement([ [ "2026-11-02", -9.0, nil ] ]))

    result = PdfImport::Extraction.new(@import).call(read_as: :pdf)

    assert_equal "bank_statement", requests.first.schema_name
    assert_equal "pdf", result.attributes[:read_with]
    assert_equal [ -9.0 ], result.data["transactions"].map { _1["amount"] }
  end

  test "the family's currency is not passed to the model as the statement's" do
    @family.update!(currency: "SGD")
    @import.account_statement.update!(currency: "SGD")
    requests = answer_enrichment(statement: statement([ [ "2026-11-02", -9.0, nil ] ]))

    result = PdfImport::Extraction.new(@import).call(read_as: :pdf)

    assert_nil result.data["currency"]
    assert_not_includes requests.find { _1.schema_name == "bank_statement" }.input.to_s, "Currency: SGD"
  end

  test "the currency read from the document is passed to the model and kept" do
    statement_record = @import.account_statement
    statement_record.update!(sanitized_parser_output: statement_record.sanitized_parser_output.to_h.merge("extracted_currency" => "USD"))
    requests = answer_enrichment(statement: statement([ [ "2026-11-02", -9.0, nil ] ]))

    result = PdfImport::Extraction.new(@import).call(read_as: :pdf)

    assert_equal "USD", result.data["currency"]
    assert_includes requests.find { _1.schema_name == "bank_statement" }.input.to_s, "Currency: USD"
  end

  test "a rules error falls back to the model" do
    DocumentFile::StatementParser.stubs(:parse).raises(ArgumentError, "unreadable")
    requests = answer_enrichment(statement: statement([ [ "2026-11-02", -9.0, nil ] ]))

    result = PdfImport::Extraction.new(@import).call

    assert_includes requests.map(&:schema_name), "bank_statement"
    assert_not_equal "rules", result.attributes[:read_with]
  end

  test "without a model the rules reading is kept as it is, not enriched" do
    use_no_ai
    DocumentFile.any_instance.stubs(:text_pages).returns([ HISTORY_TEXT ])
    stub_ai { flunk "no model should be asked" }

    result = PdfImport::Extraction.new(@import).call

    assert_equal 3, result.data["transactions"].size
    assert_nil result.data["ai_filled"]
  end

  test "a Stop during enrichment raises" do
    DocumentFile.any_instance.stubs(:text_pages).returns([ HISTORY_TEXT ])
    answer_enrichment

    assert_raises(Ai::Error::Cancelled) { PdfImport::Extraction.new(@import, cancelled: -> { true }).call }
  end

  test "a card statement's balance column corrects the model's signs" do
    @import.update!(document_type: "credit_card_statement")
    rows = [ [ "2026-11-02", 50.0, "250.00" ], [ "2026-11-03", -300.0, "550.00" ], [ "2026-11-04", 200.0, "350.00" ] ]
    answer_enrichment(statement: statement(rows, opening: 200.0))

    result = PdfImport::Extraction.new(@import).call(read_as: :pdf)

    assert_equal [ -50.0, -300.0, 200.0 ], result.data["transactions"].map { _1["amount"] }
  end

  private
    # Answers each extract_pdf request by its schema name: the statement for bank_statement, no
    # details for statement_gaps and every row's own name for transaction_names.
    def answer_enrichment(statement: nil)
      stub_ai(:extract_pdf) do |request|
        case request.schema_name
        when "bank_statement" then statement || flunk("unexpected bank_statement request")
        when "statement_gaps" then { account_name: nil }
        when "transaction_names"
          { names: request.input.lines.map { |line| id, name = line.chomp.split("\t", 2); { id: id.to_i, name: } } }
        else flunk "unexpected #{request.schema_name} request"
        end
      end
    end

    def statement(rows, opening: nil)
      { bank_name: nil, account_holder: nil, account_number: nil, currency: nil, opening_balance: opening, closing_balance: nil,
        statement_period: { start_date: "2026-11-01", end_date: "2026-11-30" },
        transactions: rows.map { |date, amount, balance| { date:, description: "row", amount:, reference: nil, category: nil, balance: } } }
    end
end

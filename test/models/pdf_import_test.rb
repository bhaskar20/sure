require "test_helper"

class PdfImportTest < ActiveSupport::TestCase
  include ActiveJob::TestHelper

  setup do
    @import = imports(:pdf)
    @processed_import = imports(:pdf_processed)
    @import_with_rows = imports(:pdf_with_rows)
  end

  test "processing without a model that can read statements is unavailable with the router's reason" do
    use_ai_routes(extract_pdf: %w[embed/nomic-embed-text])

    error = assert_raises(Ai::Error::Unavailable) { @import.process_with_ai }

    assert_equal :capability_missing, error.reason
  end

  test "pdf_uploaded? returns false when no file attached" do
    assert_not @import.pdf_uploaded?
  end

  test "pdf_uploaded? returns true for statement backed import" do
    statement = create_pdf_statement
    import = PdfImport.create_from_statement!(statement: statement)

    assert import.pdf_uploaded?
    assert import.statement_backed?
    assert_equal statement.original_file.download, import.pdf_file_content
    assert_equal statement.filename, import.pdf_filename
  end

  test "ai_processed? returns false before ReadPdf has answered" do
    assert_not @import.ai_processed?
  end

  test "ai_processed? returns true once a document type is stored, with or without a summary" do
    assert @processed_import.ai_processed?

    @processed_import.update!(ai_summary: nil)
    assert @processed_import.reload.ai_processed?, "the summary is optional prose"
  end

  test "uploaded? delegates to pdf_uploaded?" do
    assert_not @import.uploaded?
  end

  test "configured? requires AI processed and rows" do
    assert_not @import.configured?
    assert_not @processed_import.configured?
    assert @import_with_rows.configured?
  end

  test "cleaned? requires configured and valid rows" do
    assert_not @import.cleaned?
    assert_not @processed_import.cleaned?
  end

  test "publishable? requires bank statement with cleaned rows and valid mappings" do
    assert_not @import.publishable?
    assert_not @processed_import.publishable?
  end

  test "status detail cleaned check requires account and transaction statement" do
    @import_with_rows.update!(account: accounts(:depository), document_type: "bank_statement")

    assert @import_with_rows.cleaned_from_validation_stats?(invalid_rows_count: 0)
    assert_not @import_with_rows.cleaned_from_validation_stats?(invalid_rows_count: 1)

    @import_with_rows.update!(account: nil)
    assert_not @import_with_rows.cleaned_from_validation_stats?(invalid_rows_count: 0)

    @import_with_rows.update!(account: accounts(:depository), document_type: "other")
    assert_not @import_with_rows.cleaned_from_validation_stats?(invalid_rows_count: 0)
  end

  test "column_keys returns transaction columns" do
    assert_equal %i[date amount name category notes], @import.column_keys
  end

  test "required_column_keys returns date and amount" do
    assert_equal %i[date amount], @import.required_column_keys
  end

  test "document_type validates against allowed types" do
    @import.document_type = "bank_statement"
    assert @import.valid?

    @import.document_type = "invalid_type"
    assert_not @import.valid?
    assert @import.errors[:document_type].present?
  end

  test "document_type allows nil" do
    @import.document_type = nil
    assert @import.valid?
  end

  test "process_with_ai reads with a model that can only read extracted text" do
    use_ai_routes(extract_pdf: %w[gpu/qwen3-8b])
    import = PdfImport.create_from_statement!(statement: create_pdf_statement)
    DocumentFile.any_instance.stubs(:text_layer?).returns(true)
    DocumentFile.any_instance.stubs(:text_pages).returns([ "Monthly statement" ])
    requests = stub_ai(:extract_pdf, returns: { document_type: "bank_statement", summary: "Monthly statement", extracted_data: nil })

    with_ai_capsule { import.process_with_ai }

    assert_equal "Monthly statement", import.reload.ai_summary
    assert_equal "bank_statement", import.document_type
    assert requests.any?
    assert requests.all? { _1.attachments.empty? }, "a text-only model is sent the text, not the file"
  end

  test "process_with_ai stores the kinds of data the document holds" do
    use_ai_routes(extract_pdf: %w[gpu/qwen3-8b])
    import = PdfImport.create_from_statement!(statement: create_pdf_statement)
    DocumentFile.any_instance.stubs(:text_layer?).returns(true)
    DocumentFile.any_instance.stubs(:text_pages).returns([ "Quarterly brokerage statement" ])
    stub_ai(:extract_pdf, returns: { document_type: "retirement_statement", summary: "Pension statement",
                                     data_kinds: { holdings: true, balances: true, trades: false, horoscopes: true },
                                     extracted_data: nil })

    returned = with_ai_capsule { import.process_with_ai }

    assert_equal "retirement_statement", import.reload.document_type
    assert_equal %w[holdings balances], import.document_data_kinds
    assert_equal %w[holdings balances], returned.data_kinds
    assert_empty import.unextracted_data_kinds, "a retirement statement's holdings and balance are imported"
  end

  test "a statement's transactions and balances count as imported, other kinds don't" do
    @import.document_type = "bank_statement"
    @import.document_data_kinds = %w[transactions balances holdings]

    assert_equal %w[holdings], @import.unextracted_data_kinds
  end

  test "publishing an investment statement adds its trades and adjustments and sets the balance, and reverting removes them" do
    account = accounts(:investment)
    account.holdings.delete_all
    Security::Resolver.any_instance.stubs(:resolve).returns(securities(:aapl))
    import = imports(:pdf)
    import.update!(document_type: "investment_statement", date_format: "%Y-%m-%d", account:, extracted_data: { "investment" => {
      "currency" => "USD", "statement_date" => "2024-03-31", "total_value" => 6000,
      "holdings" => [ { "name" => "Apple", "ticker" => "AAPL", "quantity" => 5, "price" => 150 } ],
      "trades" => [ { "date" => "2024-03-10", "type" => "buy", "name" => "Apple", "ticker" => "AAPL", "quantity" => 2, "price" => 140, "amount" => 280 },
                    { "date" => "2024-03-20", "type" => "dividend", "name" => "Apple", "ticker" => "AAPL", "amount" => 4 } ]
    } })
    import.generate_rows_from_extracted_data

    assert_equal 3, import.reload.rows_count, "two trades and an adjustment of 3 units"
    assert_equal 1, import.investment_adjustment_count
    assert import.publishable?

    import.import!

    trades = import.entries.where(entryable_type: "Trade").map(&:entryable)
    assert_equal [ 2, 3, 0 ].sort, trades.map { _1.qty.to_i }.sort
    assert_equal [ "Buy", "Buy", "Dividend" ].sort, trades.map(&:investment_activity_label).sort
    dividend = trades.find { _1.investment_activity_label == "Dividend" }
    assert_equal(-4, dividend.entry.amount, "income is an inflow")
    valuation = account.entries.valuations.find_by(date: Date.new(2024, 3, 31))
    assert_equal 6000, valuation.amount
    assert_equal import.id, valuation.import_id

    import.revert

    assert_not Entry.exists?(id: trades.map { _1.entry.id })
    assert_not Entry.exists?(id: valuation.id)
  end

  test "an investment statement's holdings, trades and balances count as imported" do
    @import.document_type = "retirement_statement"
    @import.document_data_kinds = %w[holdings trades balances income]

    assert_equal %w[income], @import.unextracted_data_kinds
  end

  test "a loan statement becomes one balance row, and publishing sets the balance and fills missing loan terms" do
    account = accounts(:loan)
    account.accountable.update!(interest_rate: nil, rate_type: nil, subtype: nil)
    import = balance_import(account, "loan_statement", "balance" => 245_000, "interest_rate" => 6.25, "rate_type" => "variable",
                                                       "loan_type" => "mortgage", "original_amount" => 300_000)

    assert_equal 1, import.rows_count
    row = import.rows.sole
    assert_equal [ "2024-03-31", "245000.0" ], [ row.date, row.amount ]
    assert import.publishable?

    import.import!

    valuation = account.entries.valuations.find_by(date: Date.new(2024, 3, 31))
    assert_equal 245_000, valuation.amount
    assert_equal import.id, valuation.import_id
    loan = account.accountable.reload
    assert_equal [ 6.25, "variable", "mortgage", 300_000 ], [ loan.interest_rate.to_f, loan.rate_type, loan.subtype, loan.initial_balance.to_i ]

    import.revert

    assert_not Entry.exists?(id: valuation.id)
  end

  test "a loan's own terms are kept when the statement prints others" do
    account = accounts(:loan)
    import = balance_import(account, "loan_statement", "balance" => 245_000, "interest_rate" => 9.0)

    import.import!

    assert_equal 3.5, account.accountable.reload.interest_rate.to_f
  end

  test "a property valuation on a day the account already has a value gives no row" do
    account = accounts(:property)
    account.entries.create!(date: Date.new(2024, 3, 31), name: "Valuation", amount: 540_000, currency: "USD",
                            entryable: Valuation.new(kind: "reconciliation"))

    import = balance_import(account, "property_valuation", "balance" => 560_000)

    assert_equal 0, import.rows_count
  end

  test "a loan statement's balance counts as imported" do
    @import.document_type = "loan_statement"
    @import.document_data_kinds = %w[balances bills]

    assert_equal %w[bills], @import.unextracted_data_kinds
  end

  test "a payslip's net pay becomes an income row with its gross and deductions in the notes" do
    import = payment_import("payslip", accounts(:depository), "counterparty" => "Acme Corp", "document_date" => "2024-03-28",
                                                              "amount" => 3100, "gross_pay" => 4200, "total_deductions" => 1100, "net_pay" => 3100)

    row = import.rows.sole
    assert_equal [ "Acme Corp", "2024-03-28" ], [ row.name, row.date ]
    assert row.signed_amount.negative?, "pay is money in"
    assert_equal 3100, row.signed_amount.abs
    assert_match "4200", row.notes
  end

  test "publishing a receipt adds the purchase with the PDF attached" do
    import = payment_import("receipt", accounts(:depository), "counterparty" => "Hardware Store", "document_date" => "2024-03-12", "amount" => 42.5)

    import.import!

    transaction = import.entries.sole.entryable
    assert_equal 42.5, import.entries.sole.amount
    assert_equal [ "receipt.pdf" ], transaction.attachments.map { _1.filename.to_s }
  end

  test "a receipt for a purchase the account already has adds no row, and is attached once the user says so" do
    account = accounts(:depository)
    existing = account.entries.create!(date: Date.new(2024, 3, 12), name: "HARDWARE STORE 123", amount: 42.5, currency: "USD", entryable: Transaction.new)

    import = payment_import("receipt", account, "counterparty" => "Hardware Store", "document_date" => "2024-03-12", "amount" => 42.5)

    assert_equal 0, import.rows_count
    assert_empty existing.entryable.reload.attachments
    import.update!(status: :complete)
    assert_equal existing, import.match_awaiting_document

    assert import.attach_document_to_match!

    assert_equal [ "receipt.pdf" ], existing.entryable.reload.attachments.map { _1.filename.to_s }
    assert_not import.attach_document_to_match!, "it is attached once"
  end

  test "a receipt whose purchase arrives before it is published waits for the user to attach it" do
    account = accounts(:depository)
    import = payment_import("receipt", account, "counterparty" => "Hardware Store", "document_date" => "2024-03-12", "amount" => 42.5)
    synced = account.entries.create!(date: Date.new(2024, 3, 13), name: "OTHER SHOP", amount: 42.5, currency: "USD", entryable: Transaction.new)

    import.import!

    assert_empty synced.entryable.reload.attachments
    assert_equal synced, import.match_awaiting_document
  end

  test "a match a revert undid is no longer offered" do
    account = accounts(:depository)
    matched = account.entries.create!(date: Date.new(2024, 3, 13), name: "HARDWARE", amount: 42.5, currency: "USD", entryable: Transaction.new)
    import = payment_import("receipt", account, "counterparty" => "Hardware Store", "document_date" => "2024-03-12", "amount" => 42.5)
    assert_equal matched, import.tap { _1.update!(status: :complete) }.match_awaiting_document

    matched.update!(amount: 24.5)
    import.send(:revert_derived_state!)
    import.update!(status: :complete)

    assert_equal 1, import.rows.reload.count
    assert_nil import.match_awaiting_document
  end

  test "a bill becomes one row and publishing declares it, with or without an account, and reverting removes it" do
    import = imports(:pdf)
    import.update!(document_type: "bill", date_format: "%Y-%m-%d", extracted_data: { "document" => {
      "counterparty" => "City Power", "amount" => 84.2, "currency" => "USD", "document_date" => "2024-03-01", "due_date" => "2024-03-20",
      "frequency" => "monthly", "description" => "Electricity", "payment_url" => "https://pay.example.com"
    } })
    import.generate_rows_from_extracted_data
    import.reload

    assert_equal [ "2024-03-20", "84.2", "City Power", "monthly" ], import.rows.sole.attributes.values_at("date", "amount", "name", "entity_type")
    assert import.publishable?, "a bill needs no account"

    assert_difference -> { @import.family.recurring_transactions.count }, 1 do
      import.import!
    end
    bill = import.created_bills.sole
    assert_equal [ "City Power", 84.2, Date.new(2024, 3, 20) ], [ bill.name, bill.amount.to_f, bill.next_expected_date ]
    assert import.data_committed?

    import.revert

    assert_not RecurringTransaction.exists?(bill.id)
  end

  test "a reading the model answered without data kinds stores none" do
    use_ai_routes(extract_pdf: %w[gpu/qwen3-8b])
    import = PdfImport.create_from_statement!(statement: create_pdf_statement)
    DocumentFile.any_instance.stubs(:text_layer?).returns(true)
    DocumentFile.any_instance.stubs(:text_pages).returns([ "A letter" ])
    stub_ai(:extract_pdf, returns: { document_type: "other", summary: "A letter", extracted_data: nil })

    with_ai_capsule { import.process_with_ai }

    assert_equal [], import.reload.document_data_kinds
  end

  test "process_with_ai corrects a card statement the model called a bank statement" do
    use_ai_routes
    import = PdfImport.create_from_statement!(statement: create_pdf_statement)
    DocumentFile::TextLayer.stubs(:pages).returns([ "Credit Limit 5,000.00  Minimum Amount Due 120.00  Payment Due Date 15 Dec" ])
    stub_ai(:extract_pdf, returns: { document_type: "bank_statement", summary: "Monthly statement", extracted_data: nil })

    returned = with_ai_capsule { import.process_with_ai }

    assert_equal "credit_card_statement", import.reload.document_type
    assert_equal "credit_card_statement", returned.document_type, "the job routes on the returned type"
  end

  test "extract_transactions reads a reconciling text statement without a model" do
    use_no_ai
    import = PdfImport.create_from_statement!(statement: create_pdf_statement)
    import.update!(document_type: "credit_card_statement")
    DocumentFile.any_instance.stubs(:text_pages).returns([ <<~TEXT ])
      STATEMENT DATE 15 Nov 2026
                PREVIOUS BALANCE                      40.00
      07 NOV    BILL PAYMENT                          40.00 CR
      08 NOV    COFFEE PLACE                           5.50
      09 NOV    BOOK SHOP                             12.00
      GRAND TOTAL FOR ALL CARD ACCOUNTS:              17.50
    TEXT

    data = import.extract_transactions

    assert_equal [ 40.0, -5.5, -12.0 ], data["transactions"].map { |t| t["amount"] }
    assert_equal 17.5, data["closing_balance"]
    assert_equal 3, import.reload.extracted_transactions.size
    assert_equal "rules", import.read_with
    assert_nil import.read_model
  end

  test "extract_transactions reads a dated transaction history without a model" do
    use_no_ai
    import = PdfImport.create_from_statement!(statement: create_pdf_statement)
    import.update!(document_type: "bank_statement")
    DocumentFile.any_instance.stubs(:text_pages).returns([ <<~TEXT ])
      Saturday, 15 Nov 2026
      COFFEE PLACE                              SGD - 4.50
      BOOK SHOP                                 SGD - 12.00
      Thursday, 13 Nov 2026
      SALARY EXAMPLE CO                         SGD 2,500.00
    TEXT

    data = import.extract_transactions

    assert_equal [ -4.5, -12.0, 2500.0 ], data["transactions"].map { |t| t["amount"] }
    assert_equal %w[2026-11-15 2026-11-15 2026-11-13], data["transactions"].map { |t| t["date"] }
    assert_equal "rules", import.reload.read_with
  end

  test "extract_transactions falls back to a model when the text does not reconcile" do
    use_ai_routes(extract_pdf: %w[gpu/qwen3-8b])
    import = PdfImport.create_from_statement!(statement: create_pdf_statement)
    import.update!(document_type: "bank_statement")
    DocumentFile.any_instance.stubs(:text_layer?).returns(true)
    DocumentFile.any_instance.stubs(:text_pages).returns([ "Page 1 of 1" ])
    requests = stub_ai(:extract_pdf) do |request|
      case request.schema_name
      when "statement_gaps" then { account_name: nil }
      when "transaction_names" then { names: [ { id: 0, name: "Lunch" } ] }
      else
        { bank_name: nil, account_holder: nil, account_number: nil, currency: nil, opening_balance: nil, closing_balance: nil,
          statement_period: { start_date: nil, end_date: nil },
          transactions: [ { date: "2026-11-02", description: "Lunch", amount: -9.0, reference: nil, category: nil } ] }
      end
    end

    data = with_ai_capsule { import.extract_transactions }

    assert_equal [ "Lunch" ], data["transactions"].map { |t| t["name"] }
    assert_includes requests.map(&:schema_name), "bank_statement"
    assert_not_equal "rules", import.reload.read_with
  end

  test "process_with_ai_later enqueues ProcessPdfJob" do
    import = PdfImport.create_from_statement!(statement: create_pdf_statement)

    assert_enqueued_with job: ProcessPdfJob, args: [ import ] do
      assert import.process_with_ai_later
    end

    assert_equal "importing", import.reload.status
  end

  test "process_with_ai_later does not enqueue duplicate jobs while importing" do
    import = PdfImport.create_from_statement!(statement: create_pdf_statement)

    assert_enqueued_jobs 1, only: ProcessPdfJob do
      assert import.process_with_ai_later
      assert_not import.reload.process_with_ai_later
    end

    assert_equal "importing", import.reload.status
  end

  test "process_with_ai_later does not claim import without pdf content" do
    assert_no_enqueued_jobs only: ProcessPdfJob do
      assert_not @import.process_with_ai_later
    end

    assert_equal "pending", @import.reload.status
  end

  test "process_with_ai_later resets pending when enqueue fails" do
    import = PdfImport.create_from_statement!(statement: create_pdf_statement)
    ProcessPdfJob.stubs(:perform_later).raises(StandardError, "queue offline")

    assert_not import.process_with_ai_later
    assert_equal "pending", import.reload.status
  end

  test "process_with_ai_later gives the import back when the queue declines without raising" do
    import = PdfImport.create_from_statement!(statement: create_pdf_statement)
    ProcessPdfJob.stubs(:perform_later).returns(false)

    assert_not import.process_with_ai_later
    assert_equal "pending", import.reload.status
  end

  test "a lost reread that had already cleared the reading fails, so it can be read again" do
    import = @import_with_rows
    import.update_columns(status: "importing", reread_token: "attempt-1", updated_at: 7.hours.ago)
    import.rows.delete_all
    PdfImport.reset_counters(import.id, :rows)

    PdfImport.reap_stuck!(import.reload)

    assert import.reload.failed?
    assert_nil import.reread_token
  end

  test "an initial reading lost after classifying the document fails, so it can be read again" do
    import = PdfImport.create_from_statement!(statement: create_pdf_statement)
    import.update_columns(status: "importing", document_type: "bank_statement", updated_at: 7.hours.ago)

    PdfImport.reap_stuck!(import.reload)

    assert import.reload.failed?
    assert import.rereadable?
  end

  test "reading again after the last route was removed is refused, not raised" do
    import = @import_with_rows
    import.stubs(:pdf_uploaded?).returns(true)
    import.stubs(:pdf_reading).returns(stub.tap { _1.stubs(:usable?).raises(Ai::Error::Unavailable, "not_configured") })

    assert_equal false, import.reread!("images")
    assert import.reload.pending?
  end

  test "reading again claims the import and keeps the previous reading until the job clears it" do
    import = @import_with_rows
    import.stubs(:pdf_uploaded?).returns(true)
    rows = import.rows_count

    import.update_columns(processing_progress: { "stage" => "done", "page_count" => 5 })
    assert_enqueued_with(job: ProcessPdfJob) { assert import.reread!("auto") }
    assert_equal [ "queued", 5 ], import.reload.processing_progress.values_at("stage", "page_count")

    assert import.reload.importing?
    assert_equal rows, import.rows_count, "nothing is cleared before the job starts"
    import.clear_reading!
    assert_equal 0, import.reload.rows_count
    assert_not import.ai_processed?
  end

  test "a reread that can't be queued loses nothing and gives the import back" do
    import = @import_with_rows
    import.stubs(:pdf_uploaded?).returns(true)
    rows = import.rows_count
    ProcessPdfJob.stubs(:perform_later).raises(StandardError, "queue offline")

    assert_equal :enqueue_failed, import.reread!("auto")

    assert import.reload.pending?
    assert_equal rows, import.rows_count
    assert import.ai_processed?
    assert_nil import.reread_token
  end

  test "reading again a way this file can't be read changes nothing" do
    import = @import_with_rows
    import.stubs(:pdf_uploaded?).returns(true)
    import.stubs(:pdf_reading).returns(stub.tap { _1.expects(:usable?).with("images").returns(false) })

    assert_no_enqueued_jobs(only: ProcessPdfJob) { assert_not import.reread!("images") }
    assert import.reload.pending?
  end

  test "a reread and a publish can't both claim the import" do
    import = @import_with_rows
    import.stubs(:publishable?).returns(true)
    import.update!(status: :importing)   # a reread claimed it

    assert_raises(RuntimeError) { import.publish_later }
  end

  test "a flagged reading that completed without rows can be read again; a published one can't" do
    import = @processed_import
    import.update!(status: :complete, extraction_checks: { "passed" => false, "reconciles" => false })
    assert import.rereadable?

    # The first call saw no entries; one created after it must still close the guard.
    import.entries.create!(account: accounts(:depository), date: Date.current, name: "Published row",
                           amount: -1, currency: "USD", entryable: Transaction.new)
    assert_not import.rereadable?
  end

  test "generate_rows_from_extracted_data creates import rows" do
    import = imports(:pdf_with_rows)
    import.rows.destroy_all
    import.update_column(:rows_count, 0)

    import.generate_rows_from_extracted_data

    assert_equal 2, import.rows.count
    assert_equal 2, import.rows_count

    coffee_row = import.rows.find_by(name: "Coffee Shop")
    assert_not_nil coffee_row
    assert_equal "-50.0", coffee_row.amount
    assert_equal "Food & Drink", coffee_row.category

    salary_row = import.rows.find_by(name: "Salary")
    assert_not_nil salary_row
    assert_equal "1500.0", salary_row.amount
  end

  test "rows take the currency printed on the statement, not the family's or the account's" do
    @import.family.update!(currency: "SGD")
    import = statement_import(document_type: "bank_statement", last4: nil)
    output = import.account_statement.sanitized_parser_output.merge("extracted_currency" => "USD")
    import.account_statement.update_columns(sanitized_parser_output: output, currency: "SGD")
    import.update!(extracted_data: { "transactions" => [ { "date" => "2026-11-02", "amount" => -9.0, "name" => "Coffee" } ] })

    import.generate_rows_from_extracted_data
    assert_equal [ "USD" ], import.rows.pluck(:currency)

    sgd_account = import.family.accounts.create!(name: "SGD savings", balance: 0, currency: "SGD", accountable: Depository.new)
    import.update!(account: sgd_account)
    import.generate_rows_from_extracted_data
    assert_equal [ "USD" ], import.rows.pluck(:currency)
  end

  test "rows of a multi-currency statement keep their own section's currency" do
    import = statement_import(document_type: "bank_statement", last4: nil)
    import.update!(extracted_data: { "currency" => "SGD", "transactions" => [
      { "date" => "2026-11-02", "amount" => -9.0, "name" => "Coffee", "currency" => "SGD" },
      { "date" => "2026-11-03", "amount" => -600.0, "name" => "Remittance", "currency" => "USD" }
    ] })

    import.generate_rows_from_extracted_data

    assert_equal %w[SGD USD], import.rows.order(:source_row_number).pluck(:currency)
  end

  test "rows fall back to the account's currency when the statement printed none" do
    @import.family.update!(currency: "SGD")
    import = statement_import(document_type: "bank_statement", last4: nil)
    eur_account = import.family.accounts.create!(name: "EUR savings", balance: 0, currency: "EUR", accountable: Depository.new)
    import.update!(account: eur_account, extracted_data: { "transactions" => [ { "date" => "2026-11-02", "amount" => -9.0, "name" => "Coffee" } ] })

    import.generate_rows_from_extracted_data

    assert_equal [ "EUR" ], import.rows.pluck(:currency)
  end

  test "generate_rows_from_extracted_data does nothing without extracted transactions" do
    @import.generate_rows_from_extracted_data
    assert_equal 0, @import.rows.count
  end

  test "extracted_transactions returns transactions from extracted_data" do
    assert_equal 2, @import_with_rows.extracted_transactions.size
    assert_equal "Coffee Shop", @import_with_rows.extracted_transactions.first["name"]
  end

  test "extracted_transactions returns empty array when no data" do
    assert_equal [], @import.extracted_transactions
  end

  test "has_extracted_transactions? returns true with transactions" do
    assert @import_with_rows.has_extracted_transactions?
  end

  test "has_extracted_transactions? returns false without transactions" do
    assert_not @import.has_extracted_transactions?
  end

  test "mapping_steps is empty when no categories in rows" do
    # PDF imports use direct account selection in UI, not AccountMapping
    assert_equal [], @import.mapping_steps
  end

  test "mapping_steps includes CategoryMapping when rows have categories" do
    @import_with_rows.rows.create!(
      source_row_number: 1,
      date: "01/15/2024",
      amount: -50.00,
      currency: "USD",
      name: "Test Transaction",
      category: "Groceries"
    )
    assert_equal [ Import::CategoryMapping ], @import_with_rows.mapping_steps
  end

  test "mapping_steps does not include AccountMapping even when account is nil" do
    # PDF imports handle account selection via direct UI, not mapping system
    assert_nil @import.account
    assert_not_includes @import.mapping_steps, Import::AccountMapping
  end

  test "destroying import purges attached pdf_file" do
    @import.pdf_file.attach(
      io: StringIO.new("fake-pdf-content"),
      filename: "statement.pdf",
      content_type: "application/pdf"
    )

    attachment_id = @import.pdf_file.id
    assert ActiveStorage::Attachment.exists?(attachment_id)

    perform_enqueued_jobs do
      @import.destroy!
    end

    assert_not ActiveStorage::Attachment.exists?(attachment_id)
  end

  test "destroying statement backed import keeps statement file" do
    statement = create_pdf_statement
    import = PdfImport.create_from_statement!(statement: statement)
    attachment_id = statement.original_file.id

    perform_enqueued_jobs do
      import.destroy!
    end

    assert ActiveStorage::Attachment.exists?(attachment_id)
  end

  test "statement backed import prevents source statement destroy" do
    statement = create_pdf_statement
    import = PdfImport.create_from_statement!(statement: statement)

    assert_no_difference "AccountStatement.count" do
      assert_not statement.destroy
    end

    assert_equal statement, import.reload.account_statement
  end

  test "statement backed import memoizes pdf content" do
    statement = create_pdf_statement
    import = PdfImport.create_from_statement!(statement: statement)
    statement.original_file.expects(:download).once.returns("%PDF-test")

    assert_equal "%PDF-test", import.pdf_file_content
    assert_equal "%PDF-test", import.pdf_file_content
  end

  test "statement backed import reuse requires current account and date format" do
    statement = create_pdf_statement
    stale_import = PdfImport.create_from_statement!(statement: statement)
    formats = Family::DATE_FORMATS.map(&:last)
    alternate_date_format = (formats - [ statement.family.date_format ]).first || "#{statement.family.date_format}-alternate"
    stale_import.update!(account: nil, date_format: alternate_date_format)

    fresh_import = PdfImport.create_from_statement!(statement: statement)

    assert_not_equal stale_import, fresh_import
    assert_equal statement.account, fresh_import.account
    assert_equal statement.family.date_format, fresh_import.date_format
  end

  test "statement backed import reuses matching reusable import" do
    statement = create_pdf_statement
    existing_import = PdfImport.create_from_statement!(statement: statement)

    assert_equal existing_import, PdfImport.create_from_statement!(statement: statement)
  end

  test "assigning account links statement backed import statement" do
    statement = create_pdf_statement(account: nil)
    import = PdfImport.create_from_statement!(statement: statement)
    account = accounts(:depository)

    import.assign_account!(account)

    assert_equal account, import.reload.account
    assert_equal account, statement.reload.account
    assert statement.linked?
  end

  test "statement backed import requires pdf statement" do
    csv_statement = AccountStatement.create_from_upload!(
      family: @import.family,
      account: nil,
      file: uploaded_file(filename: "statement.csv", content_type: "text/csv", content: "date,amount\n2024-01-01,1\n")
    )
    import = PdfImport.new(family: @import.family, account_statement: csv_statement)

    assert_not import.valid?
    assert import.errors[:account_statement].present?
  end

  test "statement backed import requires statement from same family" do
    statement = AccountStatement.create_from_upload!(
      family: families(:empty),
      account: nil,
      file: uploaded_file(
        filename: "other_family_statement.pdf",
        content_type: "application/pdf",
        content: file_fixture("imports/sample_bank_statement.pdf").binread
      )
    )
    import = PdfImport.new(family: @import.family, account_statement: statement)

    assert_not import.valid?
    assert import.errors[:account_statement].present?
  end

  test "suggests the account of the statement's type that carries its last four digits" do
    import = statement_import(document_type: "credit_card_statement", last4: "4321")
    card = accounts(:credit_card)
    card.update!(name: "Everyday Card ••4321")
    accounts(:depository).update!(name: "Savings 4321")

    suggestion = import.account_suggestion(@import.family.accounts)

    assert_equal card, suggestion.account
    assert_equal "4321", suggestion.last4
  end

  test "does not suggest an account in another currency that shares the statement's digits" do
    import = statement_import(document_type: "bank_statement", last4: "4321", institution: "Example Bank")
    statement = import.account_statement
    statement.update!(sanitized_parser_output: statement.sanitized_parser_output.merge("extracted_currency" => "EUR"))
    account = accounts(:depository)
    account.update!(name: "Example Bank Multi ••4321", institution_name: "Example Bank")

    assert_nil import.account_suggestion(@import.family.accounts)

    account.update!(currency: "EUR")
    assert_equal account, import.account_suggestion(@import.family.accounts)&.account
  end

  test "suggests nothing once an account is chosen, or for documents that are not statements" do
    accounts(:credit_card).update!(name: "Card ••4321")
    import = statement_import(document_type: "credit_card_statement", last4: "4321")

    import.document_type = "financial_document"
    assert_nil import.account_suggestion(@import.family.accounts)

    import.document_type = "credit_card_statement"
    import.account = accounts(:credit_card)
    assert_nil import.account_suggestion(@import.family.accounts)
  end

  test "suggests the account created from the import when nothing else matches" do
    import = statement_import(document_type: "bank_statement", last4: nil)
    assert_nil import.account_suggestion(@import.family.accounts)

    created = @import.family.accounts.create!(name: "New savings", balance: 0, currency: "USD", accountable: Depository.new)

    assert_equal created, import.account_suggestion(@import.family.accounts).account
  end

  test "does not suggest another card at the same bank whose digits differ" do
    import = statement_import(document_type: "credit_card_statement", last4: "4321", institution: "Example Bank")
    accounts(:credit_card).update!(name: "Example Bank Altitude ••9999", institution_name: "Example Bank")

    assert_nil import.account_suggestion(@import.family.accounts)
  end

  test "does not take a newly created account from another bank for this statement" do
    import = statement_import(document_type: "bank_statement", last4: nil, institution: "Example Bank")
    @import.family.accounts.create!(name: "Other savings", institution_name: "Another Bank", balance: 0, currency: "USD", accountable: Depository.new)

    assert_nil import.account_suggestion(@import.family.accounts)
  end

  test "a year in an account's name does not stop it being suggested" do
    import = statement_import(document_type: "credit_card_statement", last4: "4321", institution: "Example Bank")
    card = accounts(:credit_card)
    card.update!(name: "Example Bank Visa 2024", institution_name: "Example Bank")

    assert_equal card, import.account_suggestion(@import.family.accounts)&.account
  end

  test "does not take a newly created account named for another bank" do
    import = statement_import(document_type: "bank_statement", last4: nil, institution: "Example Bank")
    @import.family.accounts.create!(name: "Other Lender 360 Savings", balance: 0, currency: "USD", accountable: Depository.new)

    assert_nil import.account_suggestion(@import.family.accounts)
  end

  test "does not suggest another bank's card that happens to show the same digits" do
    import = statement_import(document_type: "credit_card_statement", last4: "2024", institution: "Example Bank")
    accounts(:credit_card).update!(name: "Other Lender Rewards ••2024", institution_name: "Other Lender")

    assert_nil import.account_suggestion(@import.family.accounts)
  end

  test "does not take a newly created account that only shares a place name with the bank" do
    import = statement_import(document_type: "credit_card_statement", last4: nil, institution: "Standard Chartered Bank (Singapore) Limited")
    @import.family.accounts.create!(name: "Citibank Singapore Rewards", balance: 0, currency: "USD", accountable: CreditCard.new)

    assert_nil import.account_suggestion(@import.family.accounts)
  end

  test "new account starts at the statement's opening balance the day before its period" do
    import = statement_import(document_type: "credit_card_statement", last4: "4321", institution: "Example Bank")
    import.update!(extracted_data: { "period" => { "start_date" => "2026-10-16", "end_date" => "2026-11-15" }, "opening_balance" => 387.24, "transactions" => [] })

    attributes = import.new_account_attributes

    assert_equal "Example Bank Credit card ••4321", attributes[:name]
    assert_equal "Example Bank", attributes[:institution_name]
    assert_equal BigDecimal("387.24"), attributes[:balance]
    assert_equal Date.new(2026, 10, 15), attributes[:opening_balance_date]
  end

  test "the balance summary gives both balances with the days they hold on" do
    import = statement_import(document_type: "bank_statement", last4: nil)
    import.update!(extracted_data: { "period" => { "start_date" => "2026-05-01", "end_date" => "2026-11-15" },
      "opening_balance" => 1500.25, "closing_balance" => "1,234.50", "transactions" => [] })
    output = import.account_statement.sanitized_parser_output.merge("extracted_currency" => "SGD")
    import.account_statement.update_columns(sanitized_parser_output: output)

    summary = import.statement_balance_summary

    assert_equal Money.new(1500.25, "SGD"), summary[:opening]
    assert_equal Date.new(2026, 4, 30), summary[:opening_on]
    assert_equal Money.new(1234.5, "SGD"), summary[:closing]
    assert_equal Date.new(2026, 11, 15), summary[:closing_on]
  end

  test "the balance summary needs both balances and the whole period" do
    import = statement_import(document_type: "bank_statement", last4: nil)
    import.account_statement.update_columns(opening_balance: nil, closing_balance: nil, period_start_on: nil, period_end_on: nil)

    import.update!(extracted_data: { "period" => { "start_date" => "2026-05-01", "end_date" => "2026-11-15" }, "opening_balance" => 10.0, "transactions" => [] })
    assert_nil import.statement_balance_summary

    import.update!(extracted_data: { "period" => { "start_date" => "2026-05-01" }, "opening_balance" => 10.0, "closing_balance" => 5.0, "transactions" => [] })
    assert_nil import.statement_balance_summary
  end

  test "new account takes the currency printed on the statement, even as a symbol" do
    import = statement_import(document_type: "credit_card_statement", last4: nil)
    output = import.account_statement.sanitized_parser_output.merge("extracted_currency" => "S$")
    import.account_statement.update_columns(sanitized_parser_output: output)

    assert_equal "SGD", import.new_account_attributes[:currency]
    assert_equal "EUR", PdfImport.iso_currency("eur")
    assert_nil PdfImport.iso_currency("XX$")
  end

  test "new account leaves a printed opening balance it cannot read to the user" do
    import = statement_import(document_type: "bank_statement", last4: nil)
    import.update!(extracted_data: { "period" => { "start_date" => "2026-10-01" }, "opening_balance" => "1,050.00 DR", "transactions" => [] })
    import.account_statement.update_columns(opening_balance: nil)

    assert_nil import.new_account_attributes[:balance]
  end

  test "new account leaves the balance to the user when the statement has no opening balance" do
    import = statement_import(document_type: "bank_statement", last4: nil)
    import.update!(extracted_data: { "period" => { "start_date" => "2026-10-01" }, "transactions" => [] })
    import.account_statement.update_columns(opening_balance: nil)

    attributes = import.new_account_attributes

    assert_nil attributes[:balance]
    assert_nil attributes[:opening_balance_date]
    assert_equal "Account", attributes[:name]
  end

  test "new account takes the product name and subtype the enricher read" do
    bank = statement_import(document_type: "bank_statement", last4: "4060", institution: "DBS")
    bank.update!(extracted_data: { "account_details" => { "account_name" => "Multiplier Account", "subtype" => "savings" }, "transactions" => [] })

    assert_equal "DBS Multiplier Account ••4060", bank.new_account_attributes[:name]
    assert_equal "savings", bank.new_account_attributes[:subtype]
  end

  test "new card account takes the card terms the enricher read" do
    card = statement_import(document_type: "credit_card_statement", last4: nil, institution: "DBS")
    card.update!(extracted_data: { "account_details" => { "available_credit" => 800.0, "apr" => 26.9, "due_day" => 3 }, "transactions" => [] })
    card.account_statement.update_columns(period_end_on: Date.new(2026, 11, 14))

    assert_equal({ available_credit: 800.0, apr: 26.9, due_day: 3, statement_close_day: 14 }, card.new_account_attributes[:accountable_attributes])
  end

  test "linking a statement fills the account details it is missing and keeps the rest" do
    import = statement_import(document_type: "credit_card_statement", last4: nil, institution: "DBS")
    import.update!(extracted_data: { "account_details" => { "available_credit" => 800.0, "minimum_payment" => 25.0, "due_day" => 3 }, "transactions" => [] })
    card = @import.family.accounts.create!(name: "Card", balance: 0, currency: "USD", institution_name: nil,
      accountable: CreditCard.new(due_day: 20, minimum_payment: 10))
    card.accountable.lock_attr!(:minimum_payment)

    assert import.assign_account!(card)

    card.reload
    assert_equal "DBS", card.institution_name
    assert_equal 800, card.accountable.available_credit
    assert_equal 10, card.accountable.minimum_payment, "a locked value is the user's"
    assert_equal 20, card.accountable.due_day, "a day the user set stays"
  end

  test "the failure message names why: a reading reason, a model whose answer couldn't be read, or no model" do
    assert_equal I18n.t("imports.pdf_import.errors.unavailable.no_text_layer"), PdfImport.unavailable_message(:no_text_layer)
    assert_equal I18n.t("imports.pdf_import.errors.unavailable.invalid_output"), PdfImport.unavailable_message("InvalidOutput")
    assert_equal I18n.t("imports.pdf_import.errors.unavailable.default"), PdfImport.unavailable_message("Refused")
  end

  test "a duplicate upload doesn't change the way a claimed import is being read" do
    statement = create_pdf_statement
    import = PdfImport.create_from_statement!(statement:, read_as: "text")
    import.update!(status: :importing)

    PdfImport.create_from_statement!(statement:, read_as: "images")

    assert_equal "text", import.reload.read_as
  end

  test "cancel_ai_processing! stops only an importing import and releases its claim" do
    assert_not @import.cancel_ai_processing!, "a pending import has no processing to stop"
    assert @import.pending?

    @import.update!(status: :importing, claim: "read", reread_token: "attempt", error: "old error")
    stale = PdfImport.find(@import.id)
    assert @import.cancel_ai_processing!

    @import.reload
    assert @import.cancelled?
    assert_nil @import.error
    assert_nil @import.reread_token
    assert stale.ai_cancelled?, "a request already sent sees the stop"
    assert_not @import.cancel_ai_processing!, "stopping twice is a no-op"
  end

  test "stoppable_by? requires statement-manager permission for a statement-less import" do
    @import.update!(status: :importing, claim: "read")
    assert @import.stoppable_by?(users(:family_member)), "a member can stop a legacy import"

    guest = users(:family_member)
    guest.update!(role: :guest)
    assert_not @import.stoppable_by?(guest)
  end

  test "uploading a statement again after a Stop starts a new import" do
    statement = AccountStatement.create_from_upload!(
      family: @import.family, account: nil,
      file: uploaded_file(filename: "statement.pdf", content_type: "application/pdf",
                          content: file_fixture("imports/sample_bank_statement.pdf").binread)
    )
    stopped = PdfImport.create_from_statement!(statement:)
    stopped.update!(status: :importing, claim: "read")
    stopped.cancel_ai_processing!

    assert_not_equal stopped.id, PdfImport.create_from_statement!(statement:).id
  end

  test "a publishing import can't be stopped, and leaving importing ends its claim" do
    @import.update!(status: :importing, claim: "publish")

    assert_not @import.cancel_ai_processing!
    assert_not @import.stoppable_by?(users(:family_admin))

    @import.update!(status: :complete)
    assert_nil @import.reload.claim
  end

  test "a stopped import can be read again" do
    @import.update!(status: :importing, claim: "read")
    @import.cancel_ai_processing!

    assert @import.reload.rereadable?
  end

  test "with_claim refuses a late result after stopping" do
    @import.update!(status: :importing, claim: "read")
    @import.cancel_ai_processing!

    written = @import.with_claim(nil) { @import.update!(document_type: "bank_statement"); true }

    assert_not written
    assert_nil @import.reload.document_type
  end

  test "a reading that answered after stopping applies nothing" do
    @import.update!(status: :importing, claim: "read", reread_token: "attempt")
    @import.cancel_ai_processing!
    outcome = Struct.new(:value).new({ summary: "late", document_type: "bank_statement", extracted_data: nil })
    @import.stubs(:pdf_reading).returns(stub(read: outcome))

    result = @import.process_with_ai(reread_token: "attempt")

    assert_nil result
    @import.reload
    assert @import.cancelled?
    assert_nil @import.document_type
    assert_nil @import.ai_summary
  end

  private
    def payment_import(document_type, account, document)
      import = imports(:pdf)
      import.pdf_file.attach(io: StringIO.new("%PDF-1.4 receipt"), filename: "receipt.pdf", content_type: "application/pdf")
      import.update!(document_type:, date_format: "%Y-%m-%d", account:, signage_convention: "inflows_positive",
                     extracted_data: { "document" => document.merge("currency" => "USD") })
      import.update!(extracted_data: import.extracted_data.merge("transactions" => [ import.send(:payment_transaction, import.extracted_document) ]))
      import.generate_rows_from_extracted_data
      import.reload
    end

    def balance_import(account, document_type, data)
      import = imports(:pdf)
      import.update!(document_type:, date_format: "%Y-%m-%d", account:,
                     extracted_data: { "balance" => { "currency" => "USD", "statement_date" => "2024-03-31" }.merge(data) })
      import.generate_rows_from_extracted_data
      import.reload
    end


    def statement_import(document_type:, last4:, institution: nil)
      statement = create_pdf_statement(account: nil)
      output = (statement.sanitized_parser_output || {}).merge("extracted_institution" => institution).compact
      statement.update_columns(account_last4_hint: last4, institution_name_hint: nil, account_name_hint: nil, sanitized_parser_output: output)
      import = PdfImport.create_from_statement!(statement: statement.reload)
      import.update!(document_type: document_type, account: nil)
      import
    end

    def create_pdf_statement(account: accounts(:depository))
      AccountStatement.create_from_upload!(
        family: @import.family,
        account: account,
        file: uploaded_file(
          filename: "sample_bank_statement.pdf",
          content_type: "application/pdf",
          content: file_fixture("imports/sample_bank_statement.pdf").binread
        )
      )
    end
end

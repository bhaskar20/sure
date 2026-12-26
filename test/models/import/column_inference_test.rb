require "test_helper"

# A CSV import configured from the model's reading of its columns, checked against the file.
class Import::ColumnInferenceTest < ActiveSupport::TestCase
  include ActiveJob::TestHelper
  ai_capsule!
  setup do
    use_ai_routes(extract_pdf: %w[gpu/qwen3-8b])
    @import = imports(:transaction)
    @import.update_columns(raw_file_str: <<~CSV, col_sep: ";", column_inference: { "status" => "pending", "token" => "t" })
      Export for account 1234
      Buchungstag;Verwendungszweck;Betrag;Art
      01.03.2024;Supermarkt;12,50;Lastschrift
      02.03.2024;Gehalt;2500,00;Gutschrift
    CSV
  end

  test "configures the import from headers the file has, skipping to the header line" do
    answer(columns: { date: "Buchungstag", name: "Verwendungszweck", amount: "Betrag", entity_type: "Art", category: "Kategorie" },
           amount_sign: "type_column", inflow_value: "Gutschrift")

    infer

    @import.reload
    assert_equal 1, @import.rows_to_skip
    assert_equal [ "Buchungstag", "Verwendungszweck", "Betrag", "Art" ],
                 [ @import.date_col_label, @import.name_col_label, @import.amount_col_label, @import.entity_type_col_label ]
    assert_nil @import.category_col_label, "a header the file doesn't have is left unset"
    assert_equal [ "%d.%m.%Y", "1.234,56" ], [ @import.date_format, @import.number_format ]
    assert_equal [ "custom_column", "Gutschrift" ], [ @import.amount_type_strategy, @import.amount_type_identifier_value ]
    assert_equal({ "status" => "applied", "confidence" => 0.9 }, @import.column_inference)
  end

  test "a signed amount column sets the sign convention" do
    answer(columns: { date: "Buchungstag", amount: "Betrag" }, amount_sign: "inflows_negative")

    infer

    assert_equal [ "signed_amount", "inflows_negative" ], @import.reload.values_at(:amount_type_strategy, :signage_convention)
  end

  test "an answer for a replaced file is dropped, and so is its failure" do
    answer(columns: { date: "Buchungstag", amount: "Betrag" }, amount_sign: "inflows_positive")
    Import.find(@import.id).update_columns(column_inference: { "status" => "pending", "token" => "newer" })

    infer
    assert_equal [ nil, "newer" ], [ @import.reload.date_col_label, @import.column_inference["token"] ]

    @import.column_inference = { "status" => "pending", "token" => "t" }
    @import.clear_changes_information
    stub_ai(:extract_pdf, raises: Ai::Error::InvalidOutput.new("bad"))
    infer
    assert_equal "newer", @import.reload.column_inference["token"]
  end

  test "headers match despite a BOM and spaces, and keep the file's spelling" do
    @import.update_columns(raw_file_str: "\uFEFFDate, Amount\n2024-03-01,5\n", col_sep: ",")
    answer(header_line: 1, columns: { date: "Date", amount: "Amount" }, amount_sign: "inflows_positive")

    infer

    assert_equal [ "\uFEFFDate", " Amount" ], @import.reload.values_at(:date_col_label, :amount_col_label)
  end

  test "an inflow value the type column doesn't hold leaves the sign to the user, and a different case is corrected" do
    columns = { date: "Buchungstag", amount: "Betrag", entity_type: "Art" }
    answer(columns:, amount_sign: "type_column", inflow_value: "gutschrift")
    infer
    assert_equal "Gutschrift", @import.reload.amount_type_identifier_value

    @import.update_columns(amount_type_strategy: "signed_amount", amount_type_identifier_value: nil, column_inference: { "status" => "pending", "token" => "t" })
    answer(columns:, amount_sign: "type_column", inflow_value: "CR")
    infer
    assert_equal [ "signed_amount", nil ], @import.reload.values_at(:amount_type_strategy, :amount_type_identifier_value)
  end

  test "a trade's quantity sign isn't set from how its amounts are signed" do
    @import = imports(:trade)
    @import.update_columns(raw_file_str: "Day,Sym,Units,Px,Total\n2024-03-01,AAPL,10,150,1500\n", column_inference: { "status" => "pending", "token" => "t" })
    answer(header_line: 1, columns: { date: "Day", ticker: "Sym", qty: "Units", price: "Px", amount: "Total" }, amount_sign: "inflows_negative")

    infer

    assert_equal [ "Units", "inflows_positive" ], @import.reload.values_at(:qty_col_label, :signage_convention)
  end

  test "a debit and a credit column are both mapped, and neither is when one isn't in the file" do
    @import.update_columns(raw_file_str: "Datum;Soll;Haben\n01.03.2024;12,50;\n", col_sep: ";")
    answer(header_line: 1, columns: { date: "Datum", amount: "Soll", inflow: "Haben" }, amount_sign: "split_columns")
    infer
    assert_equal [ "split_columns", "Soll", "Haben" ], @import.reload.values_at(:amount_type_strategy, :amount_col_label, :inflow_col_label)

    @import = Import.find(@import.id)
    @import.update_columns(amount_type_strategy: "signed_amount", amount_col_label: nil, inflow_col_label: nil, column_inference: { "status" => "pending", "token" => "t" })
    answer(header_line: 1, columns: { date: "Datum", amount: "Soll", inflow: "Kredit" }, amount_sign: "split_columns")
    infer
    assert_equal [ "signed_amount", nil, nil, "Datum" ],
                 @import.reload.values_at(:amount_type_strategy, :amount_col_label, :inflow_col_label, :date_col_label)
  end

  test "an answer naming no column of the file fails and changes nothing" do
    answer(columns: { date: "Nope" }, amount_sign: "inflows_negative")

    infer

    assert_equal [ { "status" => "failed" }, 0, "inflows_positive" ], @import.reload.values_at(:column_inference, :rows_to_skip, :signage_convention)
  end

  test "a busy model leaves the import waiting, and an unexpected error doesn't" do
    stub_ai(:extract_pdf, raises: Ai::Error::Busy.new)
    assert_raises(Ai::Error::Busy) { infer }
    assert_equal "pending", @import.reload.column_inference["status"]

    Import::ColumnInference.any_instance.stubs(:attributes_from).raises(TypeError)
    answer(columns: { date: "Buchungstag" }, amount_sign: nil)
    assert_raises(TypeError) { infer }
    assert_equal "failed", @import.reload.column_inference["status"]
  end

  test "a replaced file that doesn't fit the mapping starts over; one that fits keeps it" do
    @import.update_columns(date_col_label: "Buchungstag", amount_col_label: "Betrag", rows_to_skip: 1, signage_convention: "inflows_negative",
                           column_inference: { "status" => "applied" })
    assert_no_enqueued_jobs(only: InferCsvColumnsJob) { start }
    assert_equal [ "Betrag", {} ], @import.reload.values_at(:amount_col_label, :column_inference)

    @import = Import.find(@import.id)
    @import.update_columns(raw_file_str: "Day;Value\n2024-03-01;5\n")
    assert_enqueued_with(job: InferCsvColumnsJob) { start }
    assert_equal [ nil, 0, "inflows_positive", "pending" ],
                 [ *@import.reload.values_at(:amount_col_label, :rows_to_skip, :signage_convention), @import.column_inference["status"] ]
  end

  test "rows to skip left from a longer file don't stop a shorter one" do
    @import.update_columns(raw_file_str: "Day;Value\n2024-03-01;5\n", rows_to_skip: 9)

    assert_enqueued_with(job: InferCsvColumnsJob) { start }
  end

  test "a model that fails on a file shorter than the rows to skip still ends the wait" do
    @import.update_columns(rows_to_skip: 99)
    stub_ai(:extract_pdf, raises: Ai::Error::InvalidOutput.new("bad"))

    infer

    assert_equal "failed", @import.reload.column_inference["status"]
  end

  test "a trade mapping without an amount column is kept when a file that fits it is uploaded again" do
    @import = imports(:trade)
    @import.update_columns(raw_file_str: "Day,Sym,Units,Px\n2024-03-01,AAPL,-10,150\n", date_col_label: "Day", ticker_col_label: "Sym",
                           qty_col_label: "Units", price_col_label: "Px", signage_convention: "inflows_negative")

    assert_no_enqueued_jobs(only: InferCsvColumnsJob) { start }
    assert_equal [ "Units", "inflows_negative" ], @import.reload.values_at(:qty_col_label, :signage_convention)
  end

  test "an answer that lands during the upload of another file is undone" do
    stale = Import.find(@import.id)
    answer(columns: { date: "Buchungstag", amount: "Betrag", entity_type: "Art" }, amount_sign: "type_column", inflow_value: "Gutschrift")
    infer
    stale.update!(raw_file_str: "Day;Value\n2024-03-01;5\n")

    Import::ColumnInference.start_later(stale, user: users(:family_admin))

    assert_equal [ nil, 0, "signed_amount" ], @import.reload.values_at(:date_col_label, :rows_to_skip, :amount_type_strategy)
  end

  test "a past import's template stands in for the model only when it fits the file" do
    template = @import.family.imports.create!(type: "TransactionImport", status: :complete, account: @import.account, rows_to_skip: 1,
                                              date_col_label: "Buchungstag", amount_col_label: "Betrag")
    assert_no_enqueued_jobs(only: InferCsvColumnsJob) { start }

    template.update_columns(amount_col_label: "Value")
    assert_enqueued_with(job: InferCsvColumnsJob) { start }
  end

  test "a Sure export, and a user with AI off, aren't sent to the model" do
    assert_not Import::ColumnInference.enabled?(@import, user: users(:family_admin).tap { _1.ai_enabled = false })

    @import.update_columns(raw_file_str: "#{Family::DataExporter::TRANSACTIONS_CSV_HEADERS.join(",")}\n2024-05-15,Checking,42.5,Grocery,,,,USD\n", col_sep: ",")
    assert_no_enqueued_jobs(only: InferCsvColumnsJob) { start }
  end

  test "a failed reading is recorded and logged, and changes nothing" do
    stub_ai(:extract_pdf, raises: Ai::Error::InvalidOutput.new("bad"))

    infer

    assert DebugLogEntry.exists?(message: "CSV column inference failed")
    assert_equal({ "status" => "failed" }, @import.reload.column_inference)
    assert_nil @import.date_col_label
  end

  test "only transaction and trade imports with a model are inferred" do
    assert Import::ColumnInference.enabled?(@import, user: users(:family_admin))
    assert Import::ColumnInference.enabled?(imports(:trade), user: users(:family_admin))
    assert_not Import::ColumnInference.enabled?(imports(:account), user: users(:family_admin))

    use_ai_routes(extract_pdf: [])
    assert_not Import::ColumnInference.enabled?(@import, user: users(:family_admin))
  end

  private
    def infer = Import::ColumnInference.new(@import, token: "t").call

    def start = Import::ColumnInference.start_later(@import, user: users(:family_admin))

    def answer(columns:, amount_sign:, inflow_value: nil, header_line: 2)
      stub_ai(:extract_pdf, returns: { header_line:, columns:, date_format: "%d.%m.%Y", number_format: "1.234,56",
                                       amount_sign:, inflow_value:, confidence: 0.9 })
    end
end

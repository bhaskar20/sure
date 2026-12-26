require "test_helper"

# CSV rows the column mapping couldn't read, filled from the model's answers that the row prints.
class Import::RowFillTest < ActiveSupport::TestCase
  include ActiveJob::TestHelper
  ai_capsule!

  setup do
    use_ai_routes(extract_pdf: %w[gpu/qwen3-8b])
    @import = imports(:transaction)
    configure(<<~CSV)
      Day,Amount,Name,Extra
      2024-03-01,-5.00,Coffee,
      2 March 2024,-7.25,Lunch,
      2024-03-03,see note,Refund,received 1 234.50
      Total,,,
    CSV
  end

  test "fills only what a row lacks, marks it, and counts the rows" do
    answer({ id: 2, date: "2024-03-02", amount: 99, direction: "in" }, { id: 3, date: "2024-01-01", amount: 1234.5, direction: "in" }, { id: 4 })

    fill

    assert_equal [ "2024-03-02", "-7.25", %w[date] ], cells(2, :date, :amount, :ai_filled)
    assert_equal [ "2024-03-03", "1234.5", %w[amount] ], cells(3, :date, :amount, :ai_filled)
    assert_equal [ "Total", "", [] ], cells(4, :date, :amount, :ai_filled)
    assert_equal({ "status" => "done", "filled" => 2 }, @import.reload.row_fill)
  end

  test "a value the row doesn't print, and an amount with no direction, aren't used" do
    answer({ id: 2, date: "2024-03-12" }, { id: 3, amount: 1234.6, direction: "in" })
    fill
    assert_equal [ "2 March 2024", "" ], [ *cells(2, :date), *cells(3, :amount) ]

    start
    answer({ id: 2, date: "2024-04-02" }, { id: 3, amount: 1234.5 })
    fill
    assert_equal [ "2 March 2024", "" ], [ *cells(2, :date), *cells(3, :amount) ]
    assert_equal 0, @import.reload.row_fill["filled"]
  end

  test "one number can't stand for both the day and the year" do
    configure("Day,Amount\n24 December,5\n")
    answer({ id: 1, date: "2024-12-24" })

    fill

    assert_equal [ "24 December" ], cells(1, :date)
  end

  test "an amount is signed the way the import's setting reads it" do
    { { signage_convention: "inflows_positive" } => -1234.5,
      { signage_convention: "inflows_negative" } => -1234.5,
      { amount_type_strategy: "split_columns", inflow_col_label: "In" } => -1234.5 }.each do |settings, expected|
      configure("Day,Amount,In,Extra\n2024-03-03,,,1234.50\n", **settings)
      answer({ id: 1, amount: 1234.5, direction: "in" })
      fill
      assert_equal expected, @import.rows.reload.sole.signed_amount, settings.inspect
    end
  end

  test "a balance isn't taken for the amount, nor a number read in another format than the file's" do
    configure("Day,Amount,Balance\n2024-03-01,5,100\n2024-03-02,6,94\n2024-03-03,,1000\n2024-03-04,x,12.50\n2024-03-05,7,80\n2024-03-06,8,72\n")
    answer({ id: 3, amount: 1000, direction: "in" }, { id: 4, amount: 12.5, direction: "in" })
    # A blank mapped amount falls back to the Balance column, so only the row with text is unread.
    fill
    assert_equal [ "" ], cells(4, :amount)

    assert_equal [ "12.50" ], @import.number_readings("12.50")
    assert_equal [ "12.50" ], @import.tap { _1.number_format = "1 234,56" }.number_readings("12.50")
  end

  test "a two-digit year in a file with four is read again" do
    configure("Day,Amount\n15/03/24,5\n", date_format: "%d/%m/%Y")
    answer({ id: 1, date: "2024-03-15" })
    fill
    assert_equal [ "15/03/2024" ], cells(1, :date)
  end

  test "a balance pushed past the last header isn't the amount" do
    configure("Day,Name,Out,In,Balance\n2024-03-01,a,5,,100\n2024-03-02,b,6,,94\n2024-03-03,Pay, Acme,,500.00,1500.00\n",
              amount_type_strategy: "split_columns", amount_col_label: "Out", inflow_col_label: "In")
    answer({ id: 3, amount: 1500, direction: "in" })
    fill
    assert_equal [ "" ], cells(3, :amount)
  end

  test "with a type column the answer has to agree with a type other rows have" do
    settings = { amount_type_strategy: "custom_column", entity_type_col_label: "Type", amount_type_identifier_value: "Credit", amount_type_inflow_value: "inflows_positive" }
    configure("Day,Amount,Type,Extra\n2024-03-01,5,Credit,\n2024-03-02,,Credit,9 paid\n2024-03-03,,Credit,8 paid\n2024-03-04,Acme,50.00,\n", **settings)
    answer({ id: 2, amount: 9, direction: "in" }, { id: 3, amount: 8, direction: "out" }, { id: 4, amount: 50, direction: "in" })

    fill

    assert_equal [ "9.0", "", "" ], [ 2, 3, 4 ].map { cells(_1, :amount).sole }
  end

  test "a cell submitted as the page showed it doesn't undo what was filled since" do
    answer({ id: 2, date: "2024-03-02" })
    fill
    row = @import.rows.find_by!(source_row_number: 2)

    row.update_and_sync({ "date" => "2 March 2024" }, { "date" => "2 March 2024" })

    assert_equal [ "2024-03-02", %w[date] ], cells(2, :date, :ai_filled)
  end

  test "a cell nobody filled can be set back to what the page showed" do
    row = @import.rows.find_by!(source_row_number: 1)
    row.update_and_sync(name: "Lunch")
    row.update_and_sync({ "name" => "Coffee" }, { "name" => "Coffee" })
    assert_equal "Coffee", row.reload.name
  end

  test "a cell the user fixed while the model read is kept" do
    stub_ai(:extract_pdf) do
      Import.find(@import.id).rows.find_by!(source_row_number: 2).update_and_sync(date: "2024-03-05")
      { rows: [ { id: 2, date: "2024-03-02" } ] }
    end

    fill

    assert_equal [ "2024-03-05", [] ], cells(2, :date, :ai_filled)
  end

  test "editing a filled cell unmarks it" do
    answer({ id: 2, date: "2024-03-02" })
    fill
    row = @import.rows.find_by!(source_row_number: 2)

    row.update_and_sync(name: "Dinner")
    assert_equal %w[date], row.reload.ai_filled
    row.update_and_sync(date: "2024-03-04")
    assert_empty row.reload.ai_filled
  end

  test "a new file or setting ends the wait, and a late answer is dropped" do
    job_import = Import.find(@import.id)
    answer({ id: 2, date: "2024-03-02" })
    Import.find(@import.id).update!(date_format: "%d/%m/%Y")
    assert_equal({}, @import.reload.row_fill)

    Import::RowFill.new(job_import, token: job_import.row_fill["token"]).call

    assert_equal [ "2 March 2024" ], cells(2, :date)
    assert_equal({}, @import.reload.row_fill)
  end

  test "nothing is asked when every row reads, too many don't, or AI is off" do
    assert_no_enqueued_jobs(only: FillCsvRowsJob) do
      configure("Day,Amount\n2024-03-01,5\n")
      assert_equal({}, @import.row_fill)

      configure("Day,Amount\n" + "1 March 24,5\n" * (Import::RowFill::MAX_ROWS + 1))
      assert_equal({ "status" => "too_many" }, @import.row_fill)

      configure("Day,Amount\n1 March 24,5\n", user: users(:family_admin).tap { _1.ai_enabled = false })
      assert_equal({}, @import.row_fill)
    end
  end

  test "a failure is recorded and logged; a busy model leaves the import waiting" do
    stub_ai(:extract_pdf, raises: Ai::Error::Busy.new)
    assert_raises(Ai::Error::Busy) { fill }
    assert_equal "pending", @import.reload.row_fill["status"]

    stub_ai(:extract_pdf, raises: Ai::Error::InvalidOutput.new("bad"))
    fill
    assert_equal({ "status" => "failed" }, @import.reload.row_fill)
    assert DebugLogEntry.exists?(message: "CSV row filling failed")
  end

  test "a trade gets its date and price, never its quantity" do
    @import = imports(:trade)
    configure("Day,Sym,Units,Px,Note\n1 March 2024,AAPL,ten,,at 150.25 each\n",
              ticker_col_label: "Sym", qty_col_label: "Units", price_col_label: "Px", amount_col_label: nil)
    answer({ id: 1, date: "2024-03-01", price: 150.25 })

    fill

    assert_equal [ "2024-03-01", "150.25", "" ], cells(1, :date, :price, :qty)
  end

  private
    def configure(csv, user: users(:family_admin), **settings)
      @import.update!({ raw_file_str: csv, col_sep: ",", rows_to_skip: 0, date_col_label: "Day", amount_col_label: "Amount", date_format: "%Y-%m-%d",
                        number_format: "1,234.56", amount_type_strategy: "signed_amount" }.merge(settings))
      @import = Import.find(@import.id)
      @import.generate_rows_from_csv
      start(user:)
    end

    def start(user: users(:family_admin))
      Import::RowFill.start_later(@import, user:)
      @import = Import.find(@import.id)
    end

    def fill = Import::RowFill.new(@import, token: @import.row_fill["token"]).call

    def answer(*rows) = stub_ai(:extract_pdf, returns: { rows: })

    def cells(number, *fields) = @import.rows.find_by!(source_row_number: number).reload.values_at(*fields)
end

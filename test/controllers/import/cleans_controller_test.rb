require "test_helper"

class Import::CleansControllerTest < ActionDispatch::IntegrationTest
  setup do
    sign_in @user = users(:family_admin)
  end

  test "shows if configured" do
    import = imports(:transaction)

    TransactionImport.any_instance.stubs(:configured?).returns(true)

    get import_clean_path(import)
    assert_response :success
  end

  test "redirects if not configured" do
    import = imports(:transaction)

    TransactionImport.any_instance.stubs(:configured?).returns(false)

    get import_clean_path(import)
    assert_redirected_to import_configuration_path(import)
  end

  test "while rows are being filled only the banner polls, and it stops once they are" do
    import = import_with_filled_row
    import.update_columns(row_fill: { "status" => "pending", "token" => "t" })
    frame = "row_fill_transaction_import_#{import.id}"

    get import_clean_path(import)
    assert_select "turbo-frame##{frame}[data-polling-url-value]"

    import.update_columns(row_fill: { "status" => "done", "filled" => 1 })
    get import_clean_path(import), headers: { "Turbo-Frame" => frame }
    assert_select "turbo-frame##{frame}:not([data-polling-url-value])", text: /filled in 1 row .*Show it to check/m
    assert_select "a[href=?]", import_clean_path(import, view: "filled")
    assert_select "form", 0

    import.update_columns(row_fill: {})
    get import_clean_path(import), headers: { "Turbo-Frame" => frame }
    assert_select "turbo-frame##{frame}", text: ""
  end

  test "the banner goes once there is nothing left to say" do
    import = import_with_filled_row
    import.rows.update_all(ai_filled: [])
    [ { "status" => "failed" }, { "status" => "done", "filled" => 0 }, { "status" => "too_many" } ].each do |state|
      import.update_columns(row_fill: state)
      get import_clean_path(import)
      assert_no_match(/column settings/, response.body, state.inspect)
    end

    import.rows.find_by!(name: "Coffee").update_columns(date: "1 Jan")
    get import_clean_path(import)
    assert_match(/column settings couldn/, CGI.unescapeHTML(response.body))
  end

  test "the filled view goes back to every row once none is marked" do
    import = import_with_filled_row
    import.rows.update_all(ai_filled: [])

    get import_clean_path(import, view: "filled")

    assert_redirected_to import_clean_path(import)
  end

  test "filled cells are marked, and can be shown alone" do
    import = import_with_filled_row

    get import_clean_path(import)
    assert_select "input[name='import_row[name]']", 2
    assert_select "input[name='import_row[date]'][aria-describedby][title=?]", I18n.t("import.cleans.show.ai_filled_cell"), count: 1

    get import_clean_path(import, view: "filled")
    assert_select "input[name='import_row[name]'][value=?]", "Lunch", count: 1
  end

  private
    def import_with_filled_row
      imports(:transaction).tap do |import|
        import.update!(raw_file_str: "Date,Amount,Name\n2024-01-01,5,Coffee\n2024-01-02,6,Lunch\n", date_col_label: "Date", amount_col_label: "Amount",
                       name_col_label: "Name", date_format: "%Y-%m-%d")
        import.generate_rows_from_csv
        import.rows.find_by!(name: "Lunch").update_columns(ai_filled: %w[date])
      end
    end
end

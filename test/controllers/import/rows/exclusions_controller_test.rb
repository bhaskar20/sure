require "test_helper"

class Import::Rows::ExclusionsControllerTest < ActionDispatch::IntegrationTest
  setup do
    sign_in users(:family_admin)
    @import = families(:dylan_family).imports.create!(type: "TransactionImport", raw_file_str: "date,amount\n", date_format: "%Y-%m-%d", signage_convention: "inflows_positive")
    @coffee = add_row(1, name: "Coffee", amount: "-5", category: "Cafe")
    @total = add_row(2, name: "Total", amount: "not a number", category: "Totals")
    @import.sync_mappings
  end

  test "a row left out no longer blocks the import, and can be put back" do
    assert_not @import.cleaned?

    post import_row_exclusion_path(@import, @total)

    assert_redirected_to import_clean_path(@import)
    @import = Import.find(@import.id)
    assert @import.cleaned?
    assert_equal 1, @import.rows_count
    assert_equal [ "Cafe" ], @import.mappings.where(type: "Import::CategoryMapping").pluck(:key)

    get import_clean_path(@import, view: "excluded")
    assert_select "input[value='Total'][disabled]"
    assert_select "input[value='Coffee']", count: 0

    delete import_row_exclusion_path(@import, @total)
    assert_equal 2, @import.reload.rows_count
    get import_clean_path(@import, view: "excluded")
    assert_redirected_to import_clean_path(@import)
  end

  test "a row left out isn't imported" do
    @total.update_columns(amount: "-9")
    post import_row_exclusion_path(@import, @total)

    @import = Import.find(@import.id)
    @import.update!(account: accounts(:depository))
    @import.import!

    assert_equal [ "Coffee" ], @import.entries.pluck(:name)
  end

  test "the last row stays" do
    post import_row_exclusion_path(@import, @total)
    post import_row_exclusion_path(@import, @coffee)

    assert_equal I18n.t("import.cleans.show.last_row"), flash[:alert]
    assert_equal 1, @import.reload.rows_count
  end

  test "a published import's rows can't be left out" do
    @import.update!(status: :complete)

    post import_row_exclusion_path(@import, @total)

    assert_not @total.reload.excluded?
  end

  test "another family's row can't be left out" do
    other = families(:empty).imports.create!(type: "TransactionImport")
    row = other.rows.create!(source_row_number: 1, currency: "USD", date: "01/01/2024", amount: "1")

    post import_row_exclusion_path(other, row)

    assert_response :not_found
    assert_not row.reload.excluded?
  end

  test "generating the rows again brings back what was left out, and deleting the import takes it too" do
    @import.update!(raw_file_str: "date,amount\n2024-01-01,5\n2024-01-02,6\n", date_col_label: "date", amount_col_label: "amount")
    post import_row_exclusion_path(@import, @total)
    @import = Import.find(@import.id)

    @import.generate_rows_from_csv
    assert_equal [ 2, 0 ], [ @import.rows_count, @import.excluded_rows.count ]

    post import_row_exclusion_path(@import, @import.rows.reload.first)
    assert_difference("Import::Row.count", -2) { Import.find(@import.id).destroy! }
  end

  test "an investment statement's rows are grouped by kind, with their pages" do
    import = imports(:pdf_with_rows)
    import.update!(document_type: "investment_statement", status: :pending)
    import.clear_rows!
    import.rows.insert_all!([ { source_row_number: 1, resource_type: "trade", entity_type: "Buy", date: "01/02/2024", amount: "5", currency: "USD", source_page: 3 },
                              { source_row_number: 2, resource_type: "holding_adjustment", entity_type: "Sell", date: "01/02/2024", amount: "5", currency: "USD", source_page: nil } ])
    import.update_column(:rows_count, 2)

    get import_clean_path(import)

    assert_equal [ "Trades", "Position adjustments" ], css_select("h3.bg-surface-inset").map { _1.text.strip }
    assert_select "span", text: "Page 3", count: 1
  end

  test "leaving out a row keeps the mappings the user chose" do
    mapping = @import.mappings.find_by!(key: "Cafe")
    mapping.update!(mappable: categories(:food_and_drink), create_when_empty: false)

    post import_row_exclusion_path(@import, @total)

    assert_equal categories(:food_and_drink), mapping.reload.mappable
  end

  test "leaving out the last row with an error goes back to every row" do
    post import_row_exclusion_path(@import, @total), headers: { "Referer" => import_clean_url(@import, view: "errors") }
    follow_redirect!

    assert_redirected_to import_clean_path(@import)
  end

  test "an import that creates its rows one by one counts them right after some were left out" do
    import = users(:family_admin).family.imports.create!(type: "CategoryImport", raw_file_str: "name,color\nA,\nB,\nC,\n")
    import.generate_rows_from_csv
    import.rows.first(2).each { import.exclude_row!(_1, true) }

    import.generate_rows_from_csv

    assert_equal [ 3, 3 ], [ import.reload.rows_count, import.rows.count ]
  end

  private
    def add_row(number, **attributes)
      @import.rows.new(source_row_number: number, date: "2024-01-0#{number}", currency: "USD", **attributes).tap { _1.save!(validate: false) }
    end
end

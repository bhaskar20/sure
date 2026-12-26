require "test_helper"

class Import::ConfigurationsControllerTest < ActionDispatch::IntegrationTest
  setup do
    sign_in @user = users(:family_admin)
    @import = imports(:transaction)
  end

  test "show" do
    get import_configuration_url(@import)
    assert_response :success
  end

  test "while Sure reads the columns only the status banner polls, and a full page says when they are filled" do
    inference("status" => "pending")
    get import_configuration_url(@import)

    assert_response :success
    assert_select "turbo-frame##{banner_id}[data-controller=polling]", count: 1
    assert_select "[data-controller=polling]", count: 1
    assert_includes response.body, copy(:ai_inferring)

    inference("status" => "applied", "confidence" => 0.9)
    get import_configuration_url(@import)

    assert_select "[data-controller=polling]", count: 0
    assert_includes response.body, copy(:ai_applied)
  end

  test "a poll offers the columns rather than claiming the form has them, and stops" do
    { "applied" => :ai_ready, "failed" => :ai_failed }.each do |status, key|
      inference("status" => status)
      get import_configuration_url(@import), headers: { "Turbo-Frame" => banner_id }

      assert_select "turbo-frame##{banner_id}:not([data-polling-url-value])", count: 1
      assert_includes response.body, copy(key)
      assert_select "form", count: 0
    end

    inference({})
    get import_configuration_url(@import), headers: { "Turbo-Frame" => banner_id }
    assert_select "turbo-frame##{banner_id}:not([data-polling-url-value])", count: 1
  end

  test "applying a template ends the inference" do
    @import.family.imports.create!(type: "TransactionImport", status: :complete, date_col_label: "date", amount_col_label: "amount", account: @import.account)
    inference("status" => "pending", "token" => "t")

    put apply_template_import_url(@import)

    assert_equal [ {}, "date" ], @import.reload.values_at(:column_inference, :date_col_label)
  end

  test "saving the configuration ends the inference, and a late answer changes nothing" do
    inference("status" => "pending", "token" => "t")

    patch import_configuration_url(@import), params: { import: { date_col_label: "date", amount_col_label: "amount", date_format: "%Y-%m-%d" } }

    assert_equal({}, @import.reload.column_inference)
    Import::ColumnInference.new(@import, token: "t").call
    assert_equal [ "date", {} ], [ @import.reload.date_col_label, @import.column_inference ]
  end

  # The assistant can choose a two-digit-year format for a trade CSV; the trade
  # form must offer it, or saving the form to fix another column replaces it.
  test "the trade form keeps a two-digit-year date format" do
    import = imports(:trade)
    import.update!(date_format: "%d/%m/%y")

    get import_configuration_url(import)

    assert_response :success
    assert_select "select[name='import[date_format]'] option[selected][value=?]", "%d/%m/%y"
  end

  test "template suggestion renders German copy and preserves action destinations" do
    ensure_tailwind_build
    @user.update!(locale: "de")
    %w[template_found template_description manually_configure apply_template sample_caption].each do |key|
      assert I18n.exists?("import.configurations.show.#{key}", :de, fallback: false)
    end
    @user.family.imports.create!(type: "TransactionImport", status: "complete")

    get import_configuration_url(@import, template_hint: true)

    assert_response :success
    assert_select "h3", text: "Importvorlage gefunden"
    assert_select "p", text: "Wir haben eine Konfiguration aus einem früheren Import für dieses Konto gefunden. Möchtest du sie für diesen Import übernehmen?"
    assert_select "a[href=?]", import_configuration_path(@import), text: "Manuell konfigurieren"
    assert_select "form[action=?][method=post]", apply_template_import_path(@import) do
      assert_select "input[name=_method][value=put]"
      assert_select "button", text: "Vorlage übernehmen"
    end
  end

  test "template suggestion preserves English copy" do
    ensure_tailwind_build
    @user.update!(locale: "en")
    @user.family.imports.create!(type: "TransactionImport", status: "complete")

    get import_configuration_url(@import, template_hint: true)

    assert_response :success
    assert_select "h3", text: "Template configuration found"
    assert_select "p", text: "We found a configuration from a previous import for this account. Would you like to apply it to this import?"
    assert_select "a", text: "Manually configure"
    assert_select "button", text: "Apply template"
    get import_configuration_url(@import)
    assert_select "h2", text: "Sample data from your uploaded CSV"
  end

  test "manual configuration localizes the sample caption without translating CSV data" do
    ensure_tailwind_build
    @user.update!(locale: "de")
    @import.update!(raw_file_str: "Date,Name,Amount\n2026-01-02,Synthetic Sample,12.34\n", col_sep: ",")

    get import_configuration_url(@import, template_hint: true)

    assert_response :success
    assert_select "h2", text: "Beispieldaten aus deiner hochgeladenen CSV-Datei"
    assert_includes response.body, "Synthetic Sample"
    assert_select "h3", text: "Importvorlage gefunden", count: 0
  end

  test "show renders the YNAB configuration partial" do
    ynab = @user.family.imports.create!(
      type: "YnabImport",
      raw_file_str: file_fixture("imports/ynab.csv").read,
      col_sep: ","
    )

    get import_configuration_url(ynab)

    assert_response :success
  end

  test "updating a valid configuration regenerates rows" do
    TransactionImport.any_instance.expects(:generate_rows_from_csv).once

    patch import_configuration_url(@import), params: {
      import: {
        date_col_label: "Date",
        date_format: "%Y-%m-%d",
        name_col_label: "Name",
        category_col_label: "Category",
        tags_col_label: "Tags",
        amount_col_label: "Amount",
        signage_convention: "inflows_positive",
        account_col_label: "Account",
        number_format: "1.234,56"
      }
    }

    assert_redirected_to import_clean_url(@import)
    assert_equal "Import configured successfully.", flash[:notice]

    # Verify configurations were saved
    @import.reload
    assert_equal "Date", @import.date_col_label
    assert_equal "%Y-%m-%d", @import.date_format
    assert_equal "Name", @import.name_col_label
    assert_equal "Category", @import.category_col_label
    assert_equal "Tags", @import.tags_col_label
    assert_equal "Amount", @import.amount_col_label
    assert_equal "inflows_positive", @import.signage_convention
    assert_equal "Account", @import.account_col_label
    assert_equal "1.234,56", @import.number_format
  end

  test "the trade configuration form offers the amount and activity columns" do
    import = imports(:trade)
    import.update!(account: accounts(:investment), raw_file_str: "date,ticker,qty,price,amount,activity\n2024-03-01,AAPL,0,0,12.34,Dividend\n", col_sep: ",")

    get import_configuration_url(import)

    assert_response :success
    assert_select "select[name='import[amount_col_label]'] option[value='amount']"
    assert_select "select[name='import[entity_type_col_label]'] option[value='activity']"

    patch import_configuration_url(import), params: {
      import: {
        date_col_label: "date", date_format: "%Y-%m-%d", ticker_col_label: "ticker",
        qty_col_label: "qty", price_col_label: "price", signage_convention: "inflows_positive",
        number_format: "1,234.56", amount_col_label: "amount", entity_type_col_label: "activity"
      }
    }

    assert_redirected_to import_clean_url(import)
    assert_equal [ "amount", "activity" ], import.reload.values_at(:amount_col_label, :entity_type_col_label)
    assert_equal [ "12.34", "Dividend" ], import.rows.sole.values_at(:amount, :entity_type)
  end

  test "saving two amount columns generates rows and asks about the ones that can't be read" do
    use_ai_routes(extract_pdf: %w[gpu/qwen3-8b])
    @import.update!(raw_file_str: "Date,Out,In\n2024-01-01,5,\n2 January 2024,,7\n", col_sep: ",")

    assert_enqueued_with(job: FillCsvRowsJob) do
      patch import_configuration_url(@import), params: { import: {
        date_col_label: "Date", date_format: "%Y-%m-%d", number_format: "1,234.56",
        amount_type_strategy: "split_columns", amount_col_label: "Out", inflow_col_label: "In"
      } }
    end

    assert_redirected_to import_clean_url(@import)
    assert_equal [ 5, -7 ], @import.reload.rows.ordered.map(&:signed_amount)
    assert_equal "pending", @import.row_fill["status"]
  end

  test "applying a template makes the rows again with its settings" do
    template_and_import do |import|
      row = import.rows.first
      assert_equal(-5, row.signed_amount)

      put apply_template_import_url(import)

      import = Import.find(import.id)
      assert_equal [ 1, 7 ], [ import.rows_count, import.rows.sole.signed_amount ]
      assert_equal %w[Food], import.mappings.where(type: "Import::CategoryMapping").pluck(:key)
    end
  end

  test "applying a template takes how it tells money in from money out" do
    template_and_import do |import|
      import.suggested_template.update!(amount_type_strategy: "custom_column", entity_type_col_label: "Category", amount_type_identifier_value: "Food", amount_type_inflow_value: "inflows_negative")

      put apply_template_import_url(import)

      assert_equal 7, Import.find(import.id).rows.sole.signed_amount
    end
  end

  test "applying a template before any rows exist makes none" do
    template_and_import do |import|
      import.clear_rows!

      put apply_template_import_url(import)

      assert_equal [ 0, "Real amount" ], import.reload.values_at(:rows_count, :amount_col_label)
    end
  end

  test "a published import takes no template" do
    template_and_import do |import|
      import.update!(status: :complete)

      put apply_template_import_url(import)

      assert_redirected_to import_url(import)
      assert_equal [ "Amount", 1 ], import.reload.values_at(:amount_col_label, :rows_count)
    end
  end

  private
    # An import whose rows were made with other settings than its template's.
    def template_and_import
      family, account = @import.family, accounts(:investment)
      family.imports.create!(type: "TransactionImport", status: :complete, account:, date_col_label: "Date", amount_col_label: "Real amount",
                             category_col_label: "Category", date_format: "%Y-%m-%d", signage_convention: "inflows_negative")
      import = family.imports.create!(type: "TransactionImport", account:, raw_file_str: "Date,Amount,Real amount,Category\n2024-01-02,5,7,Food\n",
                                      date_col_label: "Date", amount_col_label: "Amount", date_format: "%Y-%m-%d", signage_convention: "inflows_positive", created_at: 1.day.ago)
      import.generate_rows_from_csv
      yield import
    end

    def inference(state)
      @import.update_columns(raw_file_str: file_fixture("imports/valid.csv").read, column_inference: state)
    end

    def banner_id = ActionView::RecordIdentifier.dom_id(@import, :column_inference)

    def copy(key) = ERB::Util.html_escape(I18n.t("import.configurations.show.#{key}"))
end

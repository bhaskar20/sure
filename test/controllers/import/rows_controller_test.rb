require "test_helper"

class Import::RowsControllerTest < ActionDispatch::IntegrationTest
  setup do
    sign_in @user = users(:family_admin)

    @import = imports(:transaction)
    @row = import_rows(:one)
  end

  test "show transaction row" do
    get import_row_path(@import, @row)

    assert_row_fields(@row, [ :date, :name, :amount, :currency, :category, :tags, :account, :notes ])

    assert_response :success
  end

  test "show trade row" do
    import = @user.family.imports.create!(type: "TradeImport")
    row = import.rows.create!(source_row_number: 1, date: "01/01/2024", currency: "USD", qty: 10, price: 100, ticker: "AAPL")

    get import_row_path(import, row)

    assert_row_fields(row, [ :date, :ticker, :qty, :price, :currency, :account, :name, :account ])

    assert_response :success
  end

  test "show account row" do
    import = @user.family.imports.create!(type: "AccountImport")
    row = import.rows.create!(source_row_number: 1, name: "Test Account", amount: 10000, currency: "USD")

    get import_row_path(import, row)

    assert_row_fields(row, [ :entity_type, :name, :amount, :currency ])

    assert_response :success
  end

  test "show mint row" do
    import = @user.family.imports.create!(type: "MintImport")
    row = import.rows.create!(source_row_number: 1, date: "01/01/2024", amount: 100, currency: "USD")

    get import_row_path(import, row)

    assert_row_fields(row, [ :date, :name, :amount, :currency, :category, :tags, :account, :notes ])

    assert_response :success
  end

  test "update" do
    patch import_row_path(@import, @row), params: {
      import_row: {
        account: "Checking Account",
        date: "2024-01-01",
        qty: nil,
        ticker: nil,
        price: nil,
        amount: 100,
        currency: "USD",
        name: "Test",
        category: "Food",
        tags: "grocery, dinner",
        entity_type: nil,
        notes: "Weekly shopping"
      }
    }

    assert_redirected_to import_row_path(@import, @row)
  end

  test "every column the review shows is saved" do
    edits = {
      "TradeImport" => { exchange_operating_mic: "XNAS" },
      "MerchantImport" => { merchant_color: "#e99537", merchant_website: "https://example.com" },
      "RuleImport" => { resource_type: "transaction", active: "true", effective_date: "2024-02-01", conditions: "[]", actions: "[1]", rule_group: "Shopping" }
    }

    edits.each do |type, values|
      import = @user.family.imports.create!(type:)
      row = import.rows.build(source_row_number: 1, currency: "USD").tap { _1.save!(validate: false) }

      values.each { |key, value| patch import_row_path(import, row), params: { import_row: { key => value }, shown: { key => "" } } }

      assert_equal values.stringify_keys.transform_values(&:to_s), row.reload.attributes.slice(*values.keys.map(&:to_s)).transform_values(&:to_s), type
    end
  end

  test "a rule's active cell reads no as false" do
    import = @user.family.imports.create!(type: "RuleImport")
    row = import.rows.build(source_row_number: 1, currency: "USD", active: true).tap { _1.save!(validate: false) }

    patch import_row_path(import, row), params: { import_row: { active: "No" }, shown: { active: "true" } }

    assert_equal false, row.reload.active
  end

  test "leaving a cell unchanged doesn't turn a value the file lacks into a blank one" do
    import = @user.family.imports.create!(type: "RuleImport")
    row = import.rows.build(source_row_number: 1, currency: "USD").tap { _1.save!(validate: false) }

    patch import_row_path(import, row), params: { import_row: { rule_group: "" }, shown: { rule_group: "" } }

    assert_nil row.reload.rule_group
  end

  test "changing the ticker of a PDF row drops the exchange found for the old one" do
    row = imports(:pdf_with_rows).rows.build(source_row_number: 99, currency: "USD", ticker: "VWCE", exchange_operating_mic: "XETR").tap { _1.save!(validate: false) }

    patch import_row_path(row.import, row), params: { import_row: { ticker: "VWRA" }, shown: { ticker: "VWCE" } }

    assert_equal [ "VWRA", nil ], row.reload.values_at(:ticker, :exchange_operating_mic)
  end

  test "a PDF row's kind can't be changed" do
    import = imports(:pdf_with_rows)
    row = import.rows.build(source_row_number: 99, currency: "USD").tap { _1.save!(validate: false) }

    patch import_row_path(import, row), params: { import_row: { resource_type: "trade" } }

    assert_nil row.reload.resource_type
  end

  private
    def assert_row_fields(row, fields)
      fields.each do |field|
        assert_select "turbo-frame##{dom_id(row, field)}"
      end
    end
end

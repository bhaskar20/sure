require "test_helper"

class PdfImport::SourcePagesTest < ActiveSupport::TestCase
  test "places each transaction on the page that prints its amount" do
    pages = [ "01/02 Coffee 4.50\n02/02 Rent 1,250.00", "03/02 Miete 1.300,00\n04/02 Loyer 2 400,10" ]

    assert_equal [ 1, 1, 2, 2 ], placed(pages, [ "Coffee", -4.5 ], [ "Rent", -1250.0 ], [ "Miete", -1300.0 ], [ "Loyer", -2400.1 ])
  end

  test "an amount on several pages goes by the printed description, else gets no page" do
    pages = [ "01/02 COFFEE  BAR 4.50\n02/02 Bus 4.50", "03/02 Tea house 4.50\n04/02 Bus 4.50" ]

    assert_equal [ 2, nil ], placed(pages, [ "Tea house", -4.5 ], [ "Bus", -4.5 ])
    assert_equal [ 1 ], PdfImport::SourcePages.new(pages).call([ { "name" => "Coffee", "original_name" => "Coffee Bar", "amount" => -4.5 } ]).pluck("page")
  end

  test "an amount no page prints, or a one-page document, gets no page" do
    assert_equal [ nil ], placed([ "a 1.00", "b 14.50" ], [ "x", 4.5 ])
    assert_equal [ nil ], placed([ "a 4.50" ], [ "a", 4.5 ])
  end

  test "a transaction's page reaches its review row" do
    import = imports(:pdf_with_rows)
    import.update!(document_type: "bank_statement", account: nil, extracted_data: { "transactions" => [ { "date" => "2024-01-02", "amount" => -4.5, "name" => "Coffee", "page" => 2 } ] })

    import.generate_rows_from_extracted_data

    assert_equal 2, import.rows.reload.sole.source_page
  end

  test "a scanned investment statement is read through local OCR" do
    DocumentFile::Ocr.stubs(available?: true, pages: [ "Brokerage statement 31 January 2024", "Buy ACME 5 @ 10.00" ])
    import = imports(:pdf_with_rows)
    import.update!(document_type: "investment_statement", processing_progress: { "page_count" => 2 })
    import.stubs(pdf_reading: Ai::PdfReading.new(file: DocumentFile.new("%PDF scan", ocr: true), family: import.family))
    requests = stub_ai(:extract_pdf, returns: { institution_name: "Broker", account_name: nil, account_number: nil, currency: "USD", statement_date: "2024-01-31",
      total_value: 50, cash_balance: nil, holdings: [],
      trades: [ { date: "2024-01-10", type: "buy", name: "Acme", ticker: "ACME", isin: nil, quantity: 5, price: 10, amount: 50, page: 2 } ] })

    text_only = AiTestHelper.test_config.models.find { _1.name == "qwen3-8b" }
    Ai::Config.override = AiTestHelper.build_ai_config([ text_only ], { extract_pdf: %w[gpu/qwen3-8b] })
    with_ai_capsule { import.extract_investment }
    import.generate_rows_from_extracted_data

    assert_match "Buy ACME", requests.last.input
    assert_equal [ "ACME", 2 ], import.rows.reload.find_by(resource_type: "trade").then { [ _1.ticker, _1.source_page ] }
  end

  test "a number before the amount, and lakh grouping, don't hide it" do
    assert_equal [ 1, 2 ], placed([ "REF 123 456.78", "7,65,432.10" ], [ "a", 456.78 ], [ "b", 765432.10 ])
  end

  test "with an unread page, a lone amount needs the description too" do
    pages = [ "Total 100.00\nBus 4.50", "" ]

    assert_equal [ nil, 1 ], placed(pages, [ "Rent", 100.0 ], [ "Bus", 4.5 ])

    nothing_on_page_2 = PdfImport::SourcePages.new(pages, file: stub(empty_page_numbers: [ 2 ]))
    assert_equal 1, nothing_on_page_2.call([ { "name" => "Rent", "amount" => 100.0 } ]).sole["page"]
  end

  private
    def placed(pages, *transactions)
      PdfImport::SourcePages.new(pages).call(transactions.map { |name, amount| { "name" => name, "amount" => amount } }).pluck("page")
    end
end

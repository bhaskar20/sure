require "test_helper"

# The statement generation's merge and its answer-free checks, on the spike's
# BAC sample: one page, an OCR'd text layer with errors, 13 transactions.
class Ai::Generations::ExtractBankStatementTest < ActiveSupport::TestCase
  ai_capsule!
  BAC_ROWS = [
    [ "2019-02-01", -24.5 ], [ "2019-02-01", -20.0 ], [ "2019-02-03", -30.0 ], [ "2019-02-04", 2575.0 ], [ "2019-02-11", 300.0 ],
    [ "2019-02-16", -50.0 ], [ "2019-02-17", -40.0 ], [ "2019-02-17", -78.34 ], [ "2019-02-18", 2575.0 ], [ "2019-02-18", -15.0 ],
    [ "2019-02-24", -150.0 ], [ "2019-02-24", 25.0 ], [ "2019-02-28", -987.33 ]
  ].freeze

  setup do
    @source = DocumentFile::TextLayer.pages(file_fixture("statements/bac_ocr.pdf").binread).join("\n")
  end

  test "comma-decimal amounts and thousands grouping are found in the text" do
    source = "01/02/2025 salary 1.234,56|01/02/2025 card 12,50"

    checks = check(value([ [ "2025-02-01", 1234.56 ], [ "2025-02-01", -12.5 ] ]), source:)

    assert checks.amounts_in_source
    assert_operator checks.dates_anchored, :>=, 0.5
  end

  test "a space-grouped amount is found whole, but its last group isn't an amount of its own" do
    assert check(value([ [ "2025-02-01", 1234.56 ] ]), source: "01/02/2025 salary 1 234,56").amounts_in_source
    assert check(value([ [ "2025-02-01", 234.56 ] ]), source: "01/02/2025 salary 234,56").amounts_in_source
    assert_equal false, check(value([ [ "2025-02-01", 234.56 ] ]), source: "01/02/2025 salary 1 234,56").amounts_in_source
    assert check(value([ [ "2025-02-01", 234.56 ] ]), source: "01/02/2025 fee 120.00 234.56").amounts_in_source, "after a whole amount"
  end

  test "a dotted date anchors its amount" do
    assert_equal 1.0, check(value([ [ "2025-01-05", -12.5 ] ]), source: "05.01.2025 fee 12,50").dates_anchored
  end

  test "a localized month name anchors its amount, including one of several words" do
    assert_equal 1.0, check(value([ [ "2025-01-05", -12.5 ] ]), source: "5 janvier fee 12,50").dates_anchored
    assert_equal 1.0, check(value([ [ "2025-01-05", -12.5 ] ]), source: "5 Am Faoilleach fee 12,50").dates_anchored
  end

  test "a flipped sign, a missing row or a merged row fails reconciles" do
    flipped = BAC_ROWS.map { |date, amount| amount == -78.34 ? [ date, 78.34 ] : [ date, amount ] }
    missing = BAC_ROWS - [ [ "2019-02-11", 300.0 ] ]

    assert_not check(value(flipped)).reconciles
    assert_not check(value(missing)).passed?
  end

  test "every amount right but the dates wrong fails dates_anchored, which reconciling can't see" do
    shifted = BAC_ROWS.map { |date, amount| [ (Date.parse(date) + 9).iso8601, amount ] }

    checks = check(value(shifted))
    assert checks.reconciles
    assert_operator checks.dates_anchored, :<, 0.5
    assert_not checks.passed?
  end

  test "an amount the text doesn't hold fails amounts_in_source; images have no source to check" do
    invented = BAC_ROWS + [ [ "2019-02-20", -12.34 ], [ "2019-02-21", 12.34 ] ]

    assert_equal false, check(value(invented)).amounts_in_source
    assert_nil check(value(BAC_ROWS), source: nil).amounts_in_source
    assert check(value(BAC_ROWS), source: nil).passed?, "only reconciles applies to images"
  end

  test "a printed opening and a printed closing balance are used independently" do
    printed_opening = value(BAC_ROWS).merge(opening_balance: 1.0, closing_balance: 44_079.83)
    printed_closing = value(BAC_ROWS).merge(opening_balance: 40_000.0, closing_balance: 2.0)

    assert Ai::Generations::ExtractBankStatement.checks(printed_opening, source: @source,
                                                        balances: { opening_balance: 40_000.0 }).reconciles
    assert Ai::Generations::ExtractBankStatement.checks(printed_closing, source: @source,
                                                        balances: { closing_balance: 44_079.83 }).reconciles
  end

  test "an invalid transaction date fails the check, with or without text to anchor against" do
    extraction = value([ [ "2019-02-01", -24.5 ] ])
    extraction[:transactions] << row("not a date", -20.0)

    assert_equal 0.0, check(extraction).dates_anchored
    assert check(extraction).worth_another_way?
    assert_equal 0.0, check(extraction, source: nil).dates_anchored
  end

  test "a row the model gave no date or a non-numeric amount stays in the extraction and fails the checks" do
    generation = Ai::Generations::ExtractBankStatement.new(units: [], file: DocumentFile.new(""), family: nil)
    answer = { "opening_balance" => 100, "closing_balance" => 110, "transactions" => [
      { "date" => "2019-02-01", "description" => "Fee", "amount" => 10 },
      { "date" => "", "description" => "In", "amount" => 20 }, { "date" => nil, "description" => "Out", "amount" => -20 },
      { "date" => "2019-02-02", "description" => "Grouped", "amount" => "1,234.56" }
    ] }
    value = generation.coerce(answer)

    assert_equal 4, value[:transactions].size
    checks = Ai::Generations::ExtractBankStatement.checks(value, source: nil)
    assert_equal false, checks.reconciles
    assert_equal 0.0, checks.dates_anchored
    assert_equal 4, Ai::Generations::ExtractBankStatement.statement(value)[:transactions].size
  end

  test "a date without a year uses the statement period's year" do
    extraction = value([ [ "1/2", -24.5 ] ])   # 1 February, as a batch that doesn't print the year

    checks = Ai::Generations::ExtractBankStatement.checks(extraction, source: "01/02 Rent 24.50")
    assert_operator checks.dates_anchored, :>=, 0.5
    assert_nil check(extraction, source: nil).dates_anchored, "nothing to anchor a yearless date against"

    statement = Ai::Generations::ExtractBankStatement.statement(extraction)
    assert_equal "2019-02-01", statement[:transactions].sole[:date]
  end

  test "a yearless date in a December-to-January period resolves to the closing year" do
    extraction = value([ [ "1/1", -24.5 ] ])   # 1 January, printed without a year
    extraction[:statement_period] = { start_date: "2019-12-01", end_date: "2020-01-31" }

    statement = Ai::Generations::ExtractBankStatement.statement(extraction)
    assert_equal "2020-01-01", statement[:transactions].sole[:date]

    # An ambiguous date the period can't place is left unresolved, not guessed.
    ambiguous = value([ [ "1/6", -24.5 ] ])   # 1 June, which fits both years of a two-year period
    ambiguous[:statement_period] = { start_date: "2019-01-01", end_date: "2020-12-31" }
    assert_nil Ai::Generations::ExtractBankStatement.statement(ambiguous)[:transactions].sole[:date]
  end

  test "a month and day as --MM-DD, from a batch that shows no year, takes its year from the period" do
    extraction = value([ [ "--02-14", -24.5 ] ])   # 14 February, the form the prompt asks for
    assert_equal "2019-02-14", Ai::Generations::ExtractBankStatement.statement(extraction)[:transactions].sole[:date]

    extraction = value([ [ "--01-05", -24.5 ], [ "--12-28", -10.0 ] ])
    extraction[:statement_period] = { start_date: "2025-12-20", end_date: "2026-01-19" }
    assert_equal %w[2026-01-05 2025-12-28], Ai::Generations::ExtractBankStatement.statement(extraction)[:transactions].map { _1[:date] }

    without_dashes = value([ [ "02-14", -24.5 ] ])   # a model's answer seen live, once read as 2 December
    assert_equal "2019-02-14", Ai::Generations::ExtractBankStatement.statement(without_dashes)[:transactions].sole[:date]

    placeholders = value([ [ "XXXX-02-14", -24.5 ], [ "????-02-20", -10.0 ], [ "YYYY-02-27", -5.0 ], [ "0000-02-28", -1.0 ] ])   # answers seen on the old prompt
    placeholders[:statement_period] = { start_date: "#{Date.current.year}-02-01", end_date: "#{Date.current.year}-02-28" }   # where the year guard can't help
    assert_equal %w[02-14 02-20 02-27 02-28].map { "#{Date.current.year}-#{_1}" }, Ai::Generations::ExtractBankStatement.statement(placeholders)[:transactions].map { _1[:date] }
  end

  test "a yearless date that parses into another year is left unresolved, not stored" do
    extraction = value([ [ "14-02-xx", -24.5 ] ])
    assert_nil Ai::Generations::ExtractBankStatement.statement(extraction)[:transactions].sole[:date]
  end

  test "a yearless date must fall within a week of the statement period" do
    year = Date.current.year   # Date.parse misreads "14-02-xx" into this year, where the year check can't see it
    extraction = value([ [ "14-02-xx", -1.0 ], [ "--03-05", -2.0 ], [ "--03-20", -3.0 ] ])
    extraction[:statement_period] = { start_date: "#{year}-02-01", end_date: "#{year}-02-28" }

    assert_equal [ nil, "#{year}-03-05", nil ], Ai::Generations::ExtractBankStatement.statement(extraction)[:transactions].map { _1[:date] }

    early = value([ [ "--12-18", -1.0 ] ])   # posted two days before a December-to-January period
    early[:statement_period] = { start_date: "2025-12-20", end_date: "2026-01-19" }
    assert_equal "2025-12-18", Ai::Generations::ExtractBankStatement.statement(early)[:transactions].sole[:date]
  end

  test "a yearless date in the week beside a single-year period takes the neighbouring year" do
    january = value([ [ "--12-28", -1.0 ] ])
    january[:statement_period] = { start_date: "2026-01-01", end_date: "2026-01-31" }
    assert_equal "2025-12-28", Ai::Generations::ExtractBankStatement.statement(january)[:transactions].sole[:date]

    malformed = value([ [ "14-02-xx", -1.0 ] ])   # Date.parse would fill in the current month
    malformed[:statement_period] = { start_date: "2026-12-20", end_date: "2027-01-10" }
    assert_nil Ai::Generations::ExtractBankStatement.statement(malformed)[:transactions].sole[:date]

    december = value([ [ "--01-03", -1.0 ], [ "--01-20", -2.0 ] ])
    december[:statement_period] = { start_date: "2026-12-01", end_date: "2026-12-31" }
    assert_equal [ "2027-01-03", nil ], Ai::Generations::ExtractBankStatement.statement(december)[:transactions].map { _1[:date] }
  end

  test "a row cut at a boundary is dropped when only one side printed its year" do
    generation = Ai::Generations::ExtractBankStatement.new(units: [], file: DocumentFile.new(""), family: families(:dylan_family))
    first = { statement_period: { start_date: "2025-12-20", end_date: "2026-01-19" }, transactions: [ row("2026-01-05", -20.0) ] }
    second = { statement_period: nil, transactions: [ row("--01-05", -20.0), row("--01-06", 30.0) ] }

    merged = generation.merge_values([ first, second ])

    assert_equal [ -20.0, 30.0 ], merged[:transactions].map { _1[:amount] }
  end

  test "batches merge in order, dropping a row repeated at a boundary but not within a batch" do
    generation = Ai::Generations::ExtractBankStatement.new(units: [], file: DocumentFile.new(""), family: families(:dylan_family))
    first = { bank_name: "YourBank", opening_balance: 40_000.0, closing_balance: 41_000.0, statement_period: { start_date: "2019-02-01", end_date: nil },
              transactions: [ row("2019-02-01", -5.0), row("2019-02-01", -5.0), row("2019-02-10", -20.0) ] }
    second = { bank_name: nil, opening_balance: nil, closing_balance: 44_079.83, statement_period: { start_date: nil, end_date: "2019-03-01" },
               transactions: [ row("2019-02-10", -20.0), row("2019-02-20", 30.0) ] }

    merged = generation.merge_values([ first, second ])

    assert_equal [ -5.0, -5.0, -20.0, 30.0 ], merged[:transactions].map { _1[:amount] }
    assert_equal "YourBank", merged[:bank_name]
    assert_equal [ 40_000.0, 44_079.83 ], merged.values_at(:opening_balance, :closing_balance)
    assert_equal({ start_date: "2019-02-01", end_date: "2019-03-01" }, merged[:statement_period])
  end

  test "no answer at all is not an empty statement" do
    generation = Ai::Generations::ExtractBankStatement.new(units: [], file: DocumentFile.new(""), family: families(:dylan_family))

    assert_raises(Ai::Error::InvalidOutput) { generation.merge_values([]) }
    assert_equal [], generation.merge_values([ { transactions: [] } ])[:transactions], "an explicit empty answer is still valid"
  end

  test "a zero-amount balance line is not a transaction PdfImport can publish" do
    statement = Ai::Generations::ExtractBankStatement.statement(value([ [ "2019-02-01", 0.0 ], [ "2019-02-01", -24.5 ] ]))

    assert_equal [ -24.5 ], statement[:transactions].map { _1[:amount] }
  end

  test "a date form inside a longer printed day doesn't anchor a different row" do
    extraction = value([ [ "2019-02-01", -5.0 ], [ "2019-02-11", 300.0 ] ])

    checks = Ai::Generations::ExtractBankStatement.checks(
      extraction, source: "1february Rent 5.00 11february Deposit 300.00"
    )

    assert_equal 1.0, checks.dates_anchored
  end

  test "a month-name date inside a longer printed day doesn't anchor a different row" do
    extraction = value([ [ "2019-01-05", -5.0 ] ])

    checks = Ai::Generations::ExtractBankStatement.checks(extraction, source: "15 January Fee 5.00")

    assert_equal 0.0, checks.dates_anchored
  end

  test "an amount inside a longer printed number isn't in the source" do
    checks = Ai::Generations::ExtractBankStatement.checks(
      { opening_balance: 100.0, closing_balance: 120.0, transactions: [ { date: "2019-02-01", amount: 20.0 } ] },
      source: "01/02 Rent 120.00 Refund -100.00"
    )

    assert_equal false, checks.amounts_in_source
  end

  test "only a row repeated across a batch boundary is dropped; equal rows inside a batch are two purchases" do
    coffee = { date: "2019-02-01", description: "Coffee", amount: -12.5, reference: nil, category: nil }
    lunch = { date: "2019-02-01", description: "Lunch", amount: -9.0, reference: nil, category: nil }
    generation = Ai::Generations::ExtractBankStatement.new(units: [], file: DocumentFile.new(""), family: nil)

    merged = generation.merge_values([ { transactions: [ lunch, coffee ] }, { transactions: [ coffee, coffee, lunch ] } ])

    assert_equal [ lunch, coffee, coffee, lunch ], merged[:transactions]
  end

  test "equal rows meeting at a batch boundary are both kept when the text prints each" do
    line = "2019-02-01 Coffee -12.50\n"
    units = ->(texts) { texts.map { Ai::PdfReading::Unit.text(_1, page: 1) } }
    merged = ->(texts) do
      Ai::Generations::ExtractBankStatement.new(units: units.(texts), file: DocumentFile.new(""), family: nil)
        .merge_values([ { transactions: [ row("2019-02-01", -12.5) ] }, { transactions: [ row("2019-02-01", -12.5) ] } ])[:transactions]
    end

    assert_equal 2, merged.([ line, line ]).size
    assert_equal 1, merged.([ line, "no amount here" ]).size
  end

  test "a row returned more often than the text prints it fails amounts_in_source" do
    rows = value([ [ "2019-02-01", -4.0 ], [ "2019-02-01", -4.0 ] ])

    assert_equal false, check(rows, source: "2019-02-01 Coffee 4.00").amounts_in_source
    assert check(rows, source: "2019-02-01 Coffee 4.00\n2019-02-01 Coffee 4.00").amounts_in_source
  end

  test "a run of identical printed lines returned as fewer rows is incomplete" do
    source = "1 February 2019\n#{"SUBSCRIPTION   SGD -4.00\n" * 3}"

    assert_equal false, check(value([ [ "2019-02-01", -4.0 ] ] * 2), source:).complete
    assert_nil check(value([ [ "2019-02-01", -4.0 ] ] * 3), source:).complete
  end

  test "batches with no transactions still supply the opening and closing balances" do
    generation = Ai::Generations::ExtractBankStatement.new(units: [], file: DocumentFile.new(""), family: nil)
    first = { opening_balance: 40_000.0, statement_period: { start_date: "2019-02-01" }, transactions: [] }
    middle = { transactions: [ row("2019-02-04", -5.0) ] }
    last = { closing_balance: 44_079.83, statement_period: { end_date: "2019-03-01" }, transactions: [] }

    merged = generation.merge_values([ first, middle, last ])

    assert_equal [ -5.0 ], merged[:transactions].map { _1[:amount] }
    assert_equal [ 40_000.0, 44_079.83 ], merged.values_at(:opening_balance, :closing_balance)
    assert_equal({ start_date: "2019-02-01", end_date: "2019-03-01" }, merged[:statement_period])
  end

  test "split pages merge in document order when a fallback recovers an earlier page" do
    use_ai_routes(extract_pdf: %w[gpu/qwen3-8b openai/gpt-4.1-mini])
    use_ai_model_settings("openai/gpt-4.1-mini", batch_size: 1)
    units = [ Ai::PdfReading::Unit.text("PAGE ONE", page: 1), Ai::PdfReading::Unit.text("PAGE TWO", page: 2) ]
    page = lambda do |number|
      value(number == 1 ? [ [ "2019-02-01", -5.0 ] ] : [ [ "2019-02-01", -5.0 ], [ "2019-02-04", 30.0 ] ])
            .merge(opening_balance: number == 1 ? 40_000.0 : 41_000.0,
                   closing_balance: number == 1 ? 41_000.0 : 44_079.83)
    end
    stub_ai(:extract_pdf) do |request|
      number = request.input.include?("PAGE ONE") ? 1 : 2
      if request.model.endpoint.name == "gpu"
        raise Ai::Error::ContextTooLong, "too long" if request.input.include?("PAGE TWO") && number == 1
        raise Ai::Error::InvalidOutput, "garbage" if number == 1
      end
      page.(number)
    end

    result = Ai::Generations::ExtractBankStatement.new(units:, file: DocumentFile.new(""), family: families(:dylan_family)).call

    assert result.success?
    assert_equal [ -5.0, 30.0 ], result.value[:transactions].map { _1[:amount] }, "the cut row is still deduped at the boundary"
    assert_equal [ 40_000.0, 44_079.83 ], result.value.values_at(:opening_balance, :closing_balance)
  end

  test "an extraction missing pages is incomplete: worth another way, and flagged" do
    checks = check(value(BAC_ROWS)).with(complete: false)

    assert_not checks.passed?
    assert checks.worth_another_way?
    assert_includes checks.failed, :complete
  end

  test "flips a sign the running balance contradicts on a bank statement" do
    merged = signed(false, 1000.0, [ [ "2024-01-02", -10.0, 990.0 ], [ "2024-01-03", 500.0, 1490.0 ],
                                     [ "2024-01-04", 400.0, 1090.0 ], [ "2024-01-05", -90.0, 1000.0 ] ])

    assert_equal [ -10.0, 500.0, -400.0, -90.0 ], amounts(merged)
    assert Ai::Generations::ExtractBankStatement.statement(merged)[:transactions].none? { _1.key?(:balance) }
  end

  test "follows a credit card balance that rises with charges" do
    merged = signed(true, 200.0, [ [ "2024-01-02", -50.0, 250.0 ], [ "2024-01-03", -300.0, 550.0 ],
                                   [ "2024-01-04", 200.0, 350.0 ], [ "2024-01-05", -20.0, 330.0 ] ])

    assert_equal [ -50.0, -300.0, 200.0, 20.0 ], amounts(merged)
  end

  test "keeps the model's signs when too few rows can be balance-checked" do
    merged = signed(false, 1000.0, [ [ "2024-01-02", 100.0, 900.0 ], [ "2024-01-03", -4.0, nil ], [ "2024-01-04", -7.0, 123.45 ] ])

    assert_equal [ 100.0, -4.0, -7.0 ], amounts(merged)
  end

  test "keeps the model's signs when the caller doesn't know the account type" do
    rows = [ [ "2024-01-02", -10.0, 990.0 ], [ "2024-01-03", -400.0, 590.0 ], [ "2024-01-04", -500.0, 1090.0 ], [ "2024-01-05", -90.0, 1000.0 ] ]

    assert_equal [ -10.0, -400.0, -500.0, -90.0 ], amounts(signed(nil, 1000.0, rows))
  end

  test "signs a bank account's unsigned amounts from the balance" do
    merged = signed(false, 1000.0, [ [ "2024-01-02", 10.0, 990.0 ], [ "2024-01-03", 400.0, 590.0 ],
                                     [ "2024-01-04", 500.0, 1090.0 ], [ "2024-01-05", 90.0, 1000.0 ] ])

    assert_equal [ -10.0, -400.0, 500.0, -90.0 ], amounts(merged)
  end

  test "fixes a bank account's withdrawals read as deposits when they are most of the rows" do
    merged = signed(false, 1000.0, [ [ "2024-01-02", -100.0, 900.0 ], [ "2024-01-03", 2.5, 897.5 ], [ "2024-01-04", 6.8, 890.7 ],
                                     [ "2024-01-05", 8.2, 882.5 ], [ "2024-01-06", 1.6, 884.1 ] ])

    assert_equal [ -100.0, -2.5, -6.8, -8.2, 1.6 ], amounts(merged)
  end

  test "keeps the signs of an overdrawn account that prints what is owed as a positive balance" do
    merged = signed(false, 1000.0, [ [ "2024-01-02", -50.0, 1050.0 ], [ "2024-01-03", -20.0, 1070.0 ], [ "2024-01-04", 900.0, 170.0 ] ])

    assert_equal [ -50.0, -20.0, 900.0 ], amounts(merged)
  end

  test "keeps a card's unsigned amounts, since most rows disagree with the balance" do
    merged = signed(true, 200.0, [ [ "2024-01-02", 50.0, 250.0 ], [ "2024-01-03", 300.0, 550.0 ], [ "2024-01-04", 200.0, 350.0 ] ])

    assert_equal [ 50.0, 300.0, 200.0 ], amounts(merged)
  end

  test "fixes a single mis-signed row on a bank account" do
    merged = signed(false, 1000.0, [ [ "2024-01-02", -10.0, "990.00" ], [ "2024-01-03", -400.0, "590.00" ],
                                     [ "2024-01-04", -500.0, "1,090.00" ], [ "2024-01-05", -90.0, "1,000.00" ] ])

    assert_equal [ -10.0, -400.0, 500.0, -90.0 ], amounts(merged)
  end

  test "follows a card balance that rises with charges when the caller says it is a card" do
    merged = signed(true, 200.0, [ [ "2024-01-02", 50.0, 250.0 ], [ "2024-01-03", -300.0, 550.0 ], [ "2024-01-04", 200.0, 350.0 ] ])

    assert_equal [ -50.0, -300.0, 200.0 ], amounts(merged)
  end

  test "keeps the signs of a card that prints what is owed as a negative balance" do
    merged = signed(true, -200.0, [ [ "2024-01-02", -50.0, -250.0 ], [ "2024-01-03", -50.0, -300.0 ], [ "2024-01-04", 200.0, -100.0 ] ])

    assert_equal [ -50.0, -50.0, 200.0 ], amounts(merged)
  end

  test "reads an overdrawn balance marked DR" do
    merged = signed(false, nil, [ [ "2024-01-02", -50.0, "1,050.00 DR" ], [ "2024-01-03", -20.0, "1,070.00 DR" ],
                                  [ "2024-01-04", -900.0, "170.00 DR" ], [ "2024-01-05", -30.0, "200.00 DR" ] ])

    assert_equal [ -50.0, -20.0, 900.0, -30.0 ], amounts(merged)
  end

  test "reads balance markers written against the number" do
    merged = signed(false, 1000.0, [ [ "2024-01-02", 50.0, "1,050.00CR" ], [ "2024-01-03", -1070.0, "20.00-" ],
                                     [ "2024-01-04", -900.0, "880.00" ], [ "2024-01-05", -900.0, "(20.00)" ] ])

    assert_equal [ 50.0, -1070.0, 900.0, -900.0 ], amounts(merged)
  end

  test "reads a card balance marked CR as in credit" do
    merged = signed(true, 10.0, [ [ "2024-01-02", 30.0, "20.00CR" ], [ "2024-01-03", -50.0, "30.00" ],
                                  [ "2024-01-04", 20.0, "50.00" ], [ "2024-01-05", 60.0, "10.00 Cr." ] ])

    assert_equal [ 30.0, -50.0, -20.0, 60.0 ], amounts(merged)
  end

  test "checks a newest-first statement in date order" do
    merged = signed(false, 1000.0, [ [ "2024-01-05", -90.0, 1000.0 ], [ "2024-01-04", -500.0, 1090.0 ],
                                     [ "2024-01-03", -400.0, 590.0 ], [ "2024-01-02", -10.0, 990.0 ] ])

    assert_equal [ -90.0, 500.0, -400.0, -10.0 ], amounts(merged)
  end

  test "an answer without balances changes nothing" do
    rows = [ [ "2024-01-02", -10.0, nil ], [ "2024-01-03", 400.0, nil ], [ "2024-01-04", -500.0, nil ], [ "2024-01-05", -90.0, nil ] ]

    assert_equal [ -10.0, 400.0, -500.0, -90.0 ], amounts(signed(false, 1000.0, rows))
  end

  test "the statement's context is in every batch's prompt, with what the earlier batches found" do
    context = { institution: "YourBank", currency: "USD", period: { start_date: "2019-02-01", end_date: "2019-02-28" }, opening_balance: 40_000.0 }
    generation = Ai::Generations::ExtractBankStatement.new(units: [], file: DocumentFile.new(""), family: nil, liability: false, context:)

    first = generation.prompt_locals[:context]
    assert_includes first, "Institution: YourBank"
    assert_includes first, "Statement period: 2019-02-01 to 2019-02-28"
    assert_includes first, "bank account"
    assert_not_includes first, "Last transaction read so far", "nothing is carried into the first batch"

    generation.instance_variable_set(:@answered, [ { transactions: [ row("2019-02-04", 2575.0).merge(balance: "42575.00") ] } ])
    carried = generation.prompt_locals[:context]
    assert_includes carried, "Read so far: 1 transactions"
    assert_includes carried, "Last transaction read so far: 2019-02-04 | row | 2575.0 | balance 42575.00"
  end

  test "no context and no earlier batch leaves the prompt without a context section" do
    generation = Ai::Generations::ExtractBankStatement.new(units: [], file: DocumentFile.new(""), family: nil)

    assert_nil generation.prompt_locals[:context]
  end

  test "the merge takes what no batch read from the statement's context" do
    context = { institution: "YourBank", currency: "USD", account_last4: "1234", period: { start_date: "2019-02-01", end_date: "2019-02-28" } }
    generation = Ai::Generations::ExtractBankStatement.new(units: [], file: DocumentFile.new(""), family: nil, context:)

    merged = generation.merge_values([ { transactions: [ row("2019-02-04", 5.0) ] }, { currency: "EUR", transactions: [ row("2019-02-05", 6.0) ] } ])

    assert_equal "YourBank", merged[:bank_name]
    assert_equal "EUR", merged[:currency], "a batch's own reading wins"
    assert_equal "1234", merged[:account_number]
    assert_equal({ start_date: "2019-02-01", end_date: "2019-02-28" }, merged[:statement_period])
  end

  private
    def row(date, amount) = { date:, description: "row", amount:, reference: nil, category: nil }

    # The merged value of one batch of [date, amount, balance] rows, with the balance column
    # correcting signs for a card (true), a bank account (false) or an unknown account (nil).
    def signed(liability, opening, rows)
      generation = Ai::Generations::ExtractBankStatement.new(units: [], file: DocumentFile.new(""), family: nil, liability:)
      generation.merge_values([ { opening_balance: opening, statement_period: { start_date: "2024-01-01", end_date: "2024-01-31" },
                                  transactions: rows.map { |date, amount, balance| row(date, amount).merge(balance:) } } ])
    end

    def amounts(value) = value[:transactions].map { _1[:amount] }

    def value(rows)
      { bank_name: "YourBank", opening_balance: 40_000.0, closing_balance: 44_079.83,
        statement_period: { start_date: "2019-02-01", end_date: "2019-03-01" },
        transactions: rows.map { |date, amount| row(date, amount) } }
    end

    def check(value, source: @source) = Ai::Generations::ExtractBankStatement.checks(value, source:)
end

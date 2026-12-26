# The rows an investment or retirement statement's reading (Ai::Generations::ExtractInvestmentStatement)
# becomes, for review: one per trade the account doesn't have yet, and, once an account is chosen, one
# position adjustment per holding whose quantity in Sure on the statement date differs from the
# statement's. Sure derives holdings from trades, so an adjustment is a Buy or Sell of the difference
# at the statement's price, dated the statement date.
class PdfImport::InvestmentRows
  TRADE = "trade"
  ADJUSTMENT = "holding_adjustment"
  # Quantities closer than this are the same position: statements round units to a few decimals.
  QUANTITY_TOLERANCE = BigDecimal("0.0001")
  LABELS = { "buy" => "Buy", "sell" => "Sell", "dividend" => "Dividend", "interest" => "Interest", "fee" => "Fee" }.freeze

  def initialize(pdf_import)
    @pdf_import = pdf_import
    @data = pdf_import.extracted_investment
  end

  # Row attributes for Import::Row.insert_all!, numbered from 1.
  def attributes
    rows = trade_rows
    rows += adjustment_rows(rows) if account
    rows.each_with_index.map { |row, index| row.merge(import_id: pdf_import.id, source_row_number: index + 1) }
  end

  private
    attr_reader :pdf_import, :data

    def account = pdf_import.account

    def currency = account&.currency || pdf_import.class.iso_currency(data["currency"]) || pdf_import.family.currency

    def statement_date
      @statement_date ||= parse_date(data["statement_date"]) || pdf_import.account_statement&.period_end_on
    end

    def trade_rows
      entries("trades").filter_map do |trade|
        label = LABELS[trade["type"].to_s]
        date = parse_date(trade["date"])
        next unless label && date
        next if already_recorded?(trade, label, date)

        security_trade = label.in?(%w[Buy Sell])
        {
          resource_type: TRADE,
          entity_type: label,
          date: format_date(date),
          ticker: ticker_of(trade),
          exchange_operating_mic: trade["exchange_operating_mic"],
          qty: (security_trade ? trade["quantity"].to_d.abs : 0).to_s,
          price: (security_trade ? trade["price"].to_d : 0).to_s,
          amount: trade["amount"].to_d.abs.to_s,
          name: trade_name(trade, label),
          source_page: page_in_document(trade["page"]),
          currency: currency
        }
      end
    end

    def adjustment_rows(trades)
      return [] unless statement_date

      # A position listed twice, once by ticker and once by ISIN, is one position.
      by_isin, printed = entries("holdings").partition { _1["listings"].present? || _1["ticker_from_isin"] }
      by_isin = [] if trades.any? { _1[:ticker].blank? && _1[:entity_type].in?(%w[Buy Sell]) }   # may be the same position's
      by_isin = by_isin.uniq { ticker_of(_1) || _1 }.reject do |holding|
        printed.any? { ticker_of(_1) && (ticker_of(_1) == ticker_of(holding) || (name_of(_1) && name_of(_1) == name_of(holding))) } ||
          (holding["ticker_from_isin"] && !explained?(ticker_of(holding)))
      end
      (printed + by_isin).filter_map do |holding|
        ticker = ticker_of(holding)
        quantity = holding["quantity"]&.to_d
        next unless ticker && quantity

        expected = quantity_in_sure(ticker) + pending_quantity(trades, ticker)
        difference = quantity - expected
        next if difference.abs < QUANTITY_TOLERANCE

        price = holding["price"]&.to_d || (holding["market_value"].to_d / quantity if quantity.nonzero?)
        next unless price

        label = difference.positive? ? "Buy" : "Sell"
        {
          resource_type: ADJUSTMENT,
          entity_type: label,
          date: format_date(statement_date),
          ticker: ticker,
          exchange_operating_mic: holding["exchange_operating_mic"],
          qty: difference.abs.to_s,
          price: price.to_s,
          amount: (difference.abs * price).round(2).to_s,
          name: I18n.t("imports.pdf_import.investment.adjustment_name", name: holding["name"].presence || ticker),
          source_page: page_in_document(holding["page"]),
          currency: currency
        }
      end
    end

    def ticker_of(entry) = entry["ticker"].to_s.strip.upcase.presence

    # The statement's holdings or trades, those found by ISIN given the listing they are taken to be.
    def entries(key)
      Array(data[key]).map { |entry| entry["listings"].present? ? entry.merge(listing_for(entry).to_h) : entry }
    end

    # The same security can trade under several tickers, so one the statement prints elsewhere or the
    # account has held is it. None is taken when that is unclear, or while the account holds something
    # the statement doesn't account for: adding a position twice is worse than leaving it out.
    def listing_for(entry)
      listings = entry["listings"]
      tickers = listings.pluck("ticker")
      return if tickers.intersect?(tickers_of_other_isins(entry))

      known = (printed_tickers + account_securities.map(&:ticker)).uniq
      match, *others = known & tickers
      return if others.any?
      return (known_listing(match, listings) if explained?(match)) if match

      related = known.map { base_ticker(_1) } & tickers.map { base_ticker(_1) }   # VWCE and VWCE.DE
      listings.first if related.empty? && unexplained_holdings.empty?
    end

    # A printed ticker carries no exchange, like the statement's other rows of it. A held one has the
    # held security's, unless its exchange says it's another company's ticker.
    def known_listing(ticker, listings)
      return { "ticker" => ticker, "exchange_operating_mic" => nil } if ticker.in?(printed_tickers)

      exchanges = account_securities.select { _1.ticker == ticker }.map(&:exchange).uniq
      listed = listings.select { _1["ticker"] == ticker }.map { Security.canonical_exchange_operating_mic(_1["exchange_operating_mic"]) }
      return unless exchanges.one?

      exchange = exchanges.first
      return if exchange.present? && listed.all?(&:present?) && listed.exclude?(Security.canonical_exchange_operating_mic(exchange))

      { "ticker" => ticker, "exchange_operating_mic" => exchange }
    end

    # Whether the ticker is one the account has held, or nothing it holds could be the same security.
    def explained?(ticker) = account_securities.any? { _1.ticker == ticker } || unexplained_holdings.empty?

    def tickers_of_other_isins(entry)
      %w[holdings trades].flat_map { Array(data[_1]) }
                         .select { _1["isin"].present? && isin_of(_1) != isin_of(entry) }.filter_map { ticker_of(_1) }
    end

    def isin_of(entry) = entry["isin"].to_s.gsub(/\s/, "").upcase

    def name_of(entry) = entry["name"].to_s.squish.upcase.presence

    def base_ticker(ticker) = ticker.split(".").first

    def printed_tickers
      @printed_tickers ||= %w[holdings trades].flat_map { Array(data[_1]) }.filter_map { ticker_of(_1) }.uniq
    end

    Held = Data.define(:ticker, :exchange, :open)

    # Every security the account has held, sold ones included; open: held on the statement date or now.
    def account_securities
      return [] unless account

      @account_securities ||= begin
        holdings = account.holdings.joins(:security)
        open = [ statement_date, Date.current ].compact.flat_map do |on|
          holdings.where(date: ..on).order(:security_id, date: :desc)
                  .pluck(:security_id, :qty).uniq(&:first).select { _1.last.to_d.nonzero? }.map(&:first)
        end
        holdings.distinct.pluck(:security_id, "UPPER(securities.ticker)", "securities.exchange_operating_mic")
                .map { |id, ticker, exchange| Held.new(ticker:, exchange:, open: id.in?(open)) }
      end
    end

    def unexplained_holdings
      @unexplained_holdings ||= begin
        found = %w[holdings trades].flat_map { Array(data[_1]) }.flat_map { Array(_1["listings"]).pluck("ticker") }
        account_securities.select(&:open).map(&:ticker) - printed_tickers - found
      end
    end

    # The account's quantity of the security on the statement date, as its holdings say.
    def quantity_in_sure(ticker)
      account.holdings.joins(:security).where(date: ..statement_date)
             .where("UPPER(securities.ticker) = ?", ticker).order(date: :desc).pick(:qty)&.to_d || 0
    end

    # Buys less sells among the statement's own trades still to be imported, up to the statement date.
    def pending_quantity(trades, ticker)
      trades.select { _1[:ticker] == ticker && Date.strptime(_1[:date], pdf_import.date_format) <= statement_date }
            .sum { |row| row[:qty].to_d * (row[:entity_type] == "Sell" ? -1 : row[:entity_type] == "Buy" ? 1 : 0) }
    end

    # A trade the account already holds: same date, security and quantity, or for cash activity the
    # same date and amount.
    def already_recorded?(trade, label, date)
      return false unless account

      scope = account.entries.where(entryable_type: "Trade", date: date).joins("INNER JOIN trades ON trades.id = entries.entryable_id")
      if label.in?(%w[Buy Sell])
        ticker = trade["ticker"].to_s.strip.upcase
        return false if ticker.blank?

        qty = trade["quantity"].to_d.abs * (label == "Sell" ? -1 : 1)
        scope.joins("INNER JOIN securities ON securities.id = trades.security_id")
             .where("UPPER(securities.ticker) = ?", ticker).where(trades: { qty: qty }).exists?
      else
        scope.where("ABS(entries.amount) = ?", trade["amount"].to_d.abs).exists?
      end
    end

    def trade_name(trade, label)
      security = trade["name"].presence || trade["ticker"].presence
      security ? "#{label} #{security}" : label
    end

    # The model's page number, when the document has that page. The count is the job's: rows are
    # also made in a request (another account chosen), which must not download the file.
    def page_in_document(page)
      page if page.is_a?(Integer) && page.between?(1, pdf_import.processing_progress["page_count"].to_i)
    end

    def format_date(date) = date.strftime(pdf_import.date_format)

    def parse_date(value)
      Date.iso8601(value.to_s)
    rescue ArgumentError, TypeError
      nil
    end
end

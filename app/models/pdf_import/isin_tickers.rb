# Finds the tickers a statement's positions and trades may go by when it prints only their ISIN, so a
# fund without a ticker can still get a position adjustment. The statement's own rows come first (a
# trade may print only the ISIN of a position listed with both), then the securities providers. Asks
# the network, so it runs while the document is read; PdfImport::InvestmentRows picks among the
# listings found once it knows what the account holds.
class PdfImport::IsinTickers
  # Bounds on what one document adds to the reading; what's left stays without a ticker.
  MAX_LOOKUPS = 40
  TIME_LIMIT = 60.seconds

  def initialize(pdf_import)
    @pdf_import = pdf_import
  end

  # The reading's investment data (string keys). An entry without a ticker gets the statement's own
  # one, marked "ticker_from_isin", or "listings": the ticker and exchange of each listing found, the likeliest first.
  def fill(investment)
    entries = %w[holdings trades].flat_map { Array(investment[_1]) }
    printed = entries.select { _1["ticker"].present? && isin_of(_1) }.to_h { [ isin_of(_1), _1["ticker"] ] }
    unnamed = entries.select { _1["ticker"].blank? && isin_of(_1) && !printed.key?(isin_of(_1)) }
    statement_currency = PdfImport.iso_currency(investment["currency"])
    # A position names its currency only when it isn't the statement's.
    currencies = unnamed.group_by { isin_of(_1) }
                        .transform_values { |same| same.filter_map { |entry| PdfImport.iso_currency(entry["currency"]) }.first || statement_currency }
    found = look_up(currencies)

    investment.merge(%w[holdings trades].index_with do |key|
      Array(investment[key]).map do |entry|
        next entry if entry["ticker"].present? || (isin = isin_of(entry)).nil?

        printed[isin] ? entry.merge("ticker" => printed[isin], "ticker_from_isin" => true) : entry.merge({ "listings" => found[isin] }.compact)
      end
    end)
  end

  private
    attr_reader :pdf_import

    def isin_of(entry)
      isin = entry["isin"].to_s.gsub(/\s/, "").upcase
      isin if Security.isin?(isin)
    end

    def look_up(currencies)
      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + TIME_LIMIT
      found = {}
      asked = currencies.first(MAX_LOOKUPS).take_while do |isin, currency|
        next false if Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline

        found[isin] = listings_for(isin, currency)
        true
      end
      report_skipped(currencies.size - asked.size) if asked.size < currencies.size
      found.compact
    end

    # Results that carry the ISIN are that security, the listing in the position's currency first.
    # Most providers' results don't carry one: then only an answer that names a single ticker counts.
    def listings_for(isin, currency)
      results = Security.search_provider(isin).select { _1.ticker.present? && !_1.ticker.casecmp?(isin) }
      exact, others = results.partition { _1.search_isin.to_s.casecmp?(isin) }
      unlabelled = others.select { _1.search_isin.blank? }
      matches = exact.presence || (unlabelled if unlabelled.map { _1.ticker.upcase }.uniq.one?)
      return unless matches

      in_currency, elsewhere = matches.partition { currency && _1.search_currency.to_s.casecmp?(currency) }
      (in_currency + elsewhere).map { { "ticker" => _1.ticker.upcase, "exchange_operating_mic" => _1.exchange_operating_mic } }.uniq
    end

    def report_skipped(count)
      DebugLogEntry.capture(
        category: "import", level: "warn", source: "pdf_import", family: pdf_import.family, account: pdf_import.account,
        message: "PdfImport: some ISINs were not looked up", metadata: { import_id: pdf_import.id, skipped: count }
      )
    end
end

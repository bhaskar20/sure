# Gives a statement's positions and trades that print an ISIN but no ticker the ticker Sure knows
# the security by, so a fund without one still gets a position adjustment. The statement's own rows
# come first (a trade may print only the ISIN of a position listed with both), then the securities
# providers. Asks the network, so it runs while the document is read, not when rows are made.
class PdfImport::IsinTickers
  # Bounds on what one document adds to the reading; what's left stays without a ticker.
  MAX_LOOKUPS = 40
  TIME_LIMIT = 60.seconds

  Listing = Data.define(:ticker, :exchange_operating_mic)

  def initialize(pdf_import)
    @pdf_import = pdf_import
  end

  # The reading's investment data (string keys), with tickers filled in.
  def fill(investment)
    entries = %w[holdings trades].flat_map { Array(investment[_1]) }
    @currency = PdfImport.iso_currency(investment["currency"])
    @listings = entries.select { _1["ticker"].present? && isin_of(_1) }
                       .to_h { [ isin_of(_1), Listing.new(ticker: _1["ticker"], exchange_operating_mic: nil) ] }
    look_up(entries.select { _1["ticker"].blank? }.filter_map { isin_of(_1) }.uniq - @listings.keys)

    investment.merge(%w[holdings trades].index_with { |key| Array(investment[key]).map { with_ticker(_1) } })
  end

  private
    attr_reader :pdf_import

    def with_ticker(entry)
      listing = @listings[isin_of(entry)] if entry["ticker"].blank?
      listing ? entry.merge(listing.to_h.stringify_keys) : entry
    end

    def isin_of(entry)
      isin = entry["isin"].to_s.gsub(/\s/, "").upcase
      isin if Security.isin?(isin)
    end

    def look_up(isins)
      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + TIME_LIMIT
      asked = isins.first(MAX_LOOKUPS).take_while do |isin|
        next false if Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline

        listing = listing_for(isin)
        @listings[isin] = listing if listing
        true
      end
      report_skipped(isins.size - asked.size) if asked.size < isins.size
    end

    # A result that carries the ISIN is that security, on the exchange that trades it in the
    # statement's currency when there are several. Most providers' results don't carry one: then
    # only an answer that names a single ticker counts.
    def listing_for(isin)
      results = Security.search_provider(isin).select { _1.ticker.present? && !_1.ticker.casecmp?(isin) }
      exact, others = results.partition { _1.search_isin.to_s.casecmp?(isin) }
      unlabelled = others.select { _1.search_isin.blank? }
      found = exact.presence || (unlabelled if unlabelled.map { _1.ticker.upcase }.uniq.one?)
      return unless found

      match = found.find { @currency && _1.search_currency.to_s.casecmp?(@currency) } || found.first
      Listing.new(ticker: match.ticker.upcase, exchange_operating_mic: match.exchange_operating_mic)
    end

    def report_skipped(count)
      DebugLogEntry.capture(
        category: "import", level: "warn", source: "pdf_import", family: pdf_import.family, account: pdf_import.account,
        message: "PdfImport: some ISINs were not looked up", metadata: { import_id: pdf_import.id, skipped: count }
      )
    end
end

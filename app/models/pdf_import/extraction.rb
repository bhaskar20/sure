# A statement's transactions, period and balances, for PdfImport#extract_transactions.
#
# Rules read a statement whose rows reconcile against its own balances, or a dated transaction
# history, exactly (DocumentFile::StatementParser, DocumentFile::TransactionHistoryParser). Only
# Auto runs them; "Read as" a way asks the model. Everything else is read by the model through
# Ai::PdfReading, with the balance column correcting signs once the account type is known. Then,
# when extract_pdf has a model, PdfImport::Enricher fills what is still empty and cleans up the
# transaction names.
class PdfImport::Extraction
  # data: extracted_data with string keys; attributes: read_with, read_model and
  # extraction_checks, ready for update!.
  Result = Data.define(:data, :attributes)

  RULES_CHECKS = { "passed" => true, "settled" => true, "attempts" => [ { "way" => "rules" } ] }.freeze

  # cancelled: the job's Stop check.
  def initialize(pdf_import, cancelled: nil)
    @pdf_import = pdf_import
    @cancelled = cancelled
  end

  # Raises what Ai::PdfReading#extract raises (Ai::Error::Unavailable, Cancelled, outages). A rules
  # error falls back to the model; enrichment is best effort, apart from a Stop.
  def call(read_as: :auto)
    result = (read_with_rules if read_as.to_s == "auto") || read_with_model(read_as)
    result.with(data: enrich(result.data))
  end

  private
    attr_reader :pdf_import, :cancelled

    def read_with_rules
      pages = pdf_import.pdf_reading.text_pages
      parsed = DocumentFile::StatementParser.parse(pages, liability: pdf_import.credit_card_statement?) ||
               DocumentFile::TransactionHistoryParser.parse(pages, liability: pdf_import.credit_card_statement?)
      return unless parsed

      Rails.logger.info("PdfImport #{pdf_import.id}: rule-based parser read #{parsed.transactions.size} rows")
      data = {
        transactions: parsed.transactions,
        currency: parsed.transactions.first[:currency],
        period: parsed.period,
        opening_balance: parsed.opening_balance&.to_f,
        closing_balance: parsed.closing_balance&.to_f
      }.deep_stringify_keys
      Result.new(data:, attributes: { read_with: "rules", read_model: nil, extraction_checks: RULES_CHECKS.deep_dup })
    rescue StandardError => e
      Rails.logger.warn("PdfImport #{pdf_import.id}: statement parser failed (#{e.class}), using the model")
      nil
    end

    def read_with_model(read_as)
      reading = pdf_import.pdf_reading
      model = reading.model&.name
      outcome = reading.extract(
        read_as: read_as.to_sym,
        start: PdfImport.last_passing_way(account: pdf_import.account, model:),
        cancelled:,
        liability: pdf_import.credit_card_statement?,
        context: statement_context
      )
      # String keys: every reader digs with strings, and jsonb keeps the hash as assigned until
      # the record is reloaded.
      Result.new(data: Ai::Generations::ExtractBankStatement.statement(outcome.value).deep_stringify_keys,
                 attributes: pdf_import.reading_attributes(outcome, tuned_model: model))
    end

    # What is known of the statement before its rows are read: from the upload's own metadata
    # (the text layer's parser) and what ReadPdf made of it. Sent with every batch.
    def statement_context
      statement = pdf_import.account_statement
      start_on, end_on = statement&.period_start_on, statement&.period_end_on
      { summary: pdf_import.ai_summary.to_s.truncate(400), institution: pdf_import.statement_institution,
        currency: pdf_import.document_currency_code, account_last4: pdf_import.statement_last4,
        period: ({ start_date: start_on.iso8601, end_date: end_on.iso8601 } if start_on && end_on) }.compact_blank
    end

    def enrich(data)
      return data unless Ai.available?(:extract_pdf, family: pdf_import.family)

      PdfImport::Enricher.new(pdf_import, cancelled:).enrich(data)
    end
end

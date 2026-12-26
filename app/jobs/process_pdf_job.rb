# Reads an uploaded PDF: what it is (ReadPdf), its search copy (embed), and for a
# statement its rows (ExtractBankStatement), through Ai::PdfReading. On extract_pdf's lane.
class ProcessPdfJob < ApplicationJob
  queue_as { Ai::Routes.queue_for(:extract_pdf) }

  # reread: "Read again as…" claimed the import with reread_token; the previous
  # reading is cleared here, under the lock that verifies that claim. The token stays until a
  # terminal status, so a retry after cleanup can resume instead of being rejected as stale.
  def perform(pdf_import, reread: false, reread_token: nil)
    return unless pdf_import.is_a?(PdfImport)
    if reread
      return if reread_token.blank?
      return unless pdf_import.clear_reading!(reread_token: reread_token)
    end
    return reset_processing_claim(pdf_import) unless pdf_import.pdf_uploaded?
    return if pdf_import.status.in?(%w[complete failed cancelled])
    return reset_processing_claim(pdf_import) if pdf_import.ai_processed? && (!pdf_import.statement_with_transactions? || pdf_import.rows_count > 0)

    token = reread ? reread_token : nil
    # Keep the family this job started with: with_lock reloads the import and can reset its
    # association cache, but the vector copy belongs to the family that queued this attempt.
    family = pdf_import.family
    claimed = pdf_import.with_lock do
      next false unless pdf_import.pending? || pdf_import.importing?
      next false if pdf_import.claim == "publish"
      next false if token.present? && !(pdf_import.importing? && pdf_import.reread_token == token)
      next false if token.blank? && pdf_import.reread_token.present?

      attributes = { status: :importing, reread_token: token, claim: "read" }
      attributes[:processing_progress] = PdfImport.fresh_progress if pdf_import.processing_progress.blank? || pdf_import.processing_stage == PdfImport::Progress::DONE
      pdf_import.update!(**attributes)
      true
    end
    return unless claimed

    cancelled = -> { pdf_import.ai_cancelled? }
    Ai::CallContext.job("pdf_import:#{pdf_import.id}") { process(pdf_import, family:, reread_token: token, cancelled:) }
  rescue Ai::Error::Cancelled
    # Stop already wrote the cancelled status. A request that finishes after it keeps its usage
    # row but its answer is fenced out by with_claim; there is no result to apply here.
  rescue Ai::Error::Base, DocumentFile::Error => e
    # The import is marked failed with its reason, and a failed import isn't processed again, so
    # the job ends here: the user reads it again or uploads again. It isn't re-raised, since
    # Active Job would log the provider's message. A failed write raises a different error, so the
    # job is retried.
    record_failed_status(pdf_import, e, reread_token: token)
    Rails.logger.error("[ProcessPdfJob] failed (job_id=#{job_id}, error_class=#{e.class.name})")
  end

  private
    def process(pdf_import, family:, reread_token:, cancelled:)
      return if cancelled.call

      pages = pdf_import.pdf_reading.page_count
      raise Ai::Error::Unavailable, :too_many_pages if pages && pages > PdfImport::MAX_PAGES

      pdf_import.advance_progress!("reading", reread_token:, page_count: pages)
      process_result = pdf_import.process_with_ai(reread_token:, cancelled:)
      return unless process_result
      return unless pdf_import.with_claim(reread_token) { true }

      document_type = resolve_document_type(pdf_import, process_result)
      return if cancelled.call

      upload_to_vector_store(pdf_import, family:, document_type:)
      return if cancelled.call

      # For statements with transactions (bank/credit card), extract and generate import rows
      if statement_with_transactions?(document_type)
        Rails.logger.info("ProcessPdfJob: Extracting transactions for #{document_type} import #{pdf_import.id}")
        pdf_import.advance_progress!("extracting", reread_token:)
        return unless pdf_import.extract_transactions(reread_token:, cancelled:)
        Rails.logger.info("ProcessPdfJob: Extracted #{pdf_import.extracted_transactions.size} transactions")

        pdf_import.advance_progress!("matching", reread_token:)
        return unless pdf_import.with_claim(reread_token) { pdf_import.generate_rows_from_extracted_data; true }
        Rails.logger.info("ProcessPdfJob: Generated #{pdf_import.rows_count} import rows")

        return unless review_ambiguous_rows(pdf_import, reread_token:, cancelled:)
        return unless categorize_rows(pdf_import, reread_token:, cancelled:)
        return unless pdf_import.with_claim(reread_token) { pdf_import.sync_mappings; true }
      elsif pdf_import.investment_document?
        pdf_import.advance_progress!("extracting", reread_token:)
        return unless pdf_import.extract_investment(reread_token:, cancelled:)

        pdf_import.advance_progress!("matching", reread_token:)
        return unless pdf_import.with_claim(reread_token) { pdf_import.generate_rows_from_extracted_data; true }
        Rails.logger.info("ProcessPdfJob: Generated #{pdf_import.rows_count} investment rows for import #{pdf_import.id}")
      elsif pdf_import.balance_document?
        pdf_import.advance_progress!("extracting", reread_token:)
        return unless pdf_import.extract_balance(reread_token:, cancelled:)
        return unless pdf_import.with_claim(reread_token) { pdf_import.generate_rows_from_extracted_data; true }
      elsif pdf_import.payment_document? || pdf_import.bill_document?
        pdf_import.advance_progress!("extracting", reread_token:)
        return unless pdf_import.extract_payment_document(reread_token:, cancelled:)

        pdf_import.advance_progress!("matching", reread_token:)
        return unless pdf_import.with_claim(reread_token) { pdf_import.generate_rows_from_extracted_data; true }
        if pdf_import.payment_document?
          return unless categorize_rows(pdf_import, reread_token:, cancelled:)
          return unless pdf_import.with_claim(reread_token) { pdf_import.sync_mappings; true }
        end
      end

      # Statements and investment statements with rows go to pending for user review/publish
      # Other document types are marked complete (no further action needed)
      importable = statement_with_transactions?(document_type) || pdf_import.importable_document?
      final_status = importable && pdf_import.rows_count > 0 ? :pending : :complete
      return unless pdf_import.with_claim(reread_token) { pdf_import.update!(status: final_status, reread_token: nil, processing_progress: pdf_import.finished_progress) }

      # Only once the result is written: a Stop that wins the last claim check sends no email.
      user = family.users.find_by(role: :admin) || family.users.first
      pdf_import.send_next_steps_email(user) if user
    rescue Ai::Error::Base, DocumentFile::Error => e
      # The outer rescue records these through the same claim fence.
      raise
    rescue StandardError => e
      sanitized_error = sanitize_error_message(e)
      Rails.logger.error("PDF processing failed for import #{pdf_import.id}: #{e.class.name} - #{sanitized_error}")
      begin
        record_failed_status(pdf_import, e, reread_token: reread_token, message: sanitized_error)
      rescue StandardError => update_error
        Rails.logger.error("Failed to update import status: #{update_error.message}")
      end
      raise
    end

    # Asks the model about the lines the counterparty rules left open and keeps its questions on
    # them for the review. The model call is outside the import's lock; the answers are saved under
    # the claim. False when the claim was lost.
    def review_ambiguous_rows(pdf_import, reread_token:, cancelled:)
      return true unless pdf_import.rows_count.positive? && PdfImport::AmbiguityReview.enabled?(pdf_import)

      reviews = PdfImport::AmbiguityReview.new(pdf_import, cancelled:).call
      pdf_import.with_claim(reread_token) do
        PdfImport::AmbiguityReview.record(pdf_import, reviews)
        true
      end
    end

    # Gives the rows with no category one from the family's, when its AI categorization is on. The
    # model call is outside the import's lock; the answers are saved under the claim, so a stale
    # attempt writes nothing. False when the claim was lost.
    def categorize_rows(pdf_import, reread_token:, cancelled:)
      return true unless pdf_import.rows_count.positive? && PdfImport::Categorization.enabled?(pdf_import.family)

      pdf_import.advance_progress!("categorizing", reread_token:)
      answers = PdfImport::Categorization.new(pdf_import, cancelled:).call
      pdf_import.with_claim(reread_token) do
        answers.each { |row_ids, name| pdf_import.rows.where(id: row_ids).update_all(category: name) }
        true
      end
    end

    # Account errors are distinguishable without showing the provider's message: that text can
    # echo request details, so only fixed, class-specific text reaches the import page.
    ACCOUNT_ERRORS = {
      Ai::Error::NoCredit => "no_credit",
      Ai::Error::Unauthorized => "unauthorized",
      Ai::Error::RateLimited => "rate_limited",
      Ai::Error::ModelMissing => "model_missing"
    }.freeze

    # What the import page shows: why no model could read it (the router's reason or the way's),
    # fixed text for an account error, a rendering failure's concrete reason (#3275),
    # or the error class. Any other provider message can quote the statement back (an account
    # number), which the key scrubber doesn't catch, so it's never shown or logged.
    def sanitize_error_message(error)
      case error
      when Ai::Error::Unavailable then PdfImport.unavailable_message(error.reason)
      when *ACCOUNT_ERRORS.keys
        I18n.t("imports.pdf_import.account_errors.#{ACCOUNT_ERRORS.fetch(error.class)}")
      when Ai::Error::Base
        I18n.t("imports.pdf_import.processing_failed_generic", error: error.class.name.demodulize)
      when DocumentFile::Error, RuntimeError, ArgumentError
        I18n.t("imports.pdf_import.processing_failed_with_message",
               message: error.message.truncate(500))
      else
        I18n.t("imports.pdf_import.processing_failed_generic",
               error: error.class.name.demodulize)
      end
    end

    # One search copy per statement, shared with IndexAccountStatementJob, which runs on another
    # queue in no fixed order: both check for the copy under the statement's row lock. Unlike a
    # vault upload, no user's AI switch is checked: starting a PDF import is asking for AI, and the
    # search copy is part of it. Who finds a copy follows its statement (FamilyDocument.readable_by),
    # so an import from before statements existed, which has none, gets no copy.
    def upload_to_vector_store(pdf_import, family:, document_type:)
      statement = pdf_import.account_statement
      return if statement.nil? || !Ai.available?(:embed, family:)

      statement.with_lock { upload_document(pdf_import, family, document_type, statement) }
    end

    def upload_document(pdf_import, family, document_type, statement)
      documents = family.family_documents.search_copies
      existing = documents.find_by("metadata->>'account_statement_id' = ?", statement.id) ||
                 documents.find_by("metadata->>'pdf_import_id' = ?", pdf_import.id)   # read again
      return existing.poll_index_later if existing

      family_document = family.upload_document(
        file_content: pdf_import.pdf_file_content,
        filename: pdf_import.pdf_filename,
        metadata: {
          "type" => document_type,
          "pdf_import_id" => pdf_import.id,
          "account_statement_id" => statement.id,
          "account_id" => statement.account_id
        }.compact
      )

      return if family_document

      Rails.logger.warn("ProcessPdfJob: Vector store upload failed for import #{pdf_import.id}")
    end

    def resolve_document_type(pdf_import, process_result)
      return process_result.document_type if process_result.respond_to?(:document_type) && process_result.document_type.present?

      pdf_import.reload.document_type
    end

    def statement_with_transactions?(document_type)
      document_type.in?(Ai::PdfReading::STATEMENT_TYPES)
    end

    # process itself records its failure; this covers an error raised before it
    # starts. A job whose claim was already released must not fail a newer one.
    def record_failed_status(pdf_import, error, reread_token: nil, message: nil)
      return true unless pdf_import.is_a?(PdfImport)

      pdf_import.with_claim(reread_token) do
        pdf_import.update!(status: :failed, error: message || sanitize_error_message(error), reread_token: nil)
      end
      true
    rescue StandardError => update_error
      Rails.logger.error("Failed to record ProcessPdfJob failure: #{update_error.message}")
      raise update_error   # not an Ai::Error, so discard_on can't retire this job
    end

    # A redelivery of a job whose worker stopped: the same recovery as the reaper's, so a
    # classified import can be read again and an unclassified one goes back to pending.
    def reset_processing_claim(pdf_import)
      needs_sync = pdf_import.with_lock do
        pdf_import.importing? && pdf_import.updated_at <= 30.minutes.ago && pdf_import.recover_lost_claim!
      end
      pdf_import.family.sync_later if needs_sync
    end
end

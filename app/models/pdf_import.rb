class PdfImport < Import
  include Ai::PdfReading::Remembered
  include PdfImport::Progress

  # Long documents are read in batches, so this bounds how long, and at what cost, one import runs.
  MAX_PAGES = 200

  has_one_attached :pdf_file, dependent: :purge_later

  # The transaction import an AI tool derived from this statement. One per source,
  # enforced by the unique partial index on imports.source_import_id. Deleting
  # the statement keeps its draft, just without the link back to it.
  has_one :derived_import, class_name: "Import", foreign_key: :source_import_id, dependent: :nullify

  # "Read as", per upload: Auto, or one way of reading the PDF.
  READ_AS = Ai::PdfReading::READ_AS.map(&:to_s).freeze
  # Reconciliation dependencies ride in extracted_data: a statement's own reading, not a new
  # schema, owns the list of existing entries it decided were already recorded. A later import
  # on the same statement can claim the same entry, so clearing one reading must hand that mark
  # back to another reading that still needs it.
  RECONCILED_IDS_KEY = "_reconciled_entry_ids".freeze
  # What ReadPdf says the document is.
  Analysis = Data.define(:summary, :document_type, :data_kinds, :extracted_data)

  validates :document_type, inclusion: { in: DOCUMENT_TYPES }, allow_nil: true
  validates :read_as, inclusion: { in: READ_AS }, allow_nil: true
  validate :account_statement_matches_import

  # Ahead of the rows and entries being destroyed, while the rows still say
  # what each linked counterpart was before.
  before_destroy :release_linked_records!, prepend: true

  class << self
    # PdfImport's importing status doubles as a processing claim: the AI
    # extraction claim from process_with_ai_later (no rows yet) or a regular
    # publish (rows being written). A lost job leaves the claim held forever —
    # ProcessPdfJob's own reclaim only runs when the job is redelivered.
    # Which claim died is observable from the data: no rows attached → the AI
    # claim, reclaim to pending so the user can re-trigger; rows attached →
    # the publish died after import!'s commit, so finalize as complete
    # (pending would let the user publish the same extracted rows again —
    # PdfImport#import! always builds new transactions). Stuck reverts go to
    # revert_failed like every other import, keeping the retry path exposed.
    def clean
      where(status: [ :importing, :reverting ])
        .where("updated_at < ?", Import::STUCK_AFTER.ago)
        .includes(:family)
        .find_each do |pdf_import|
          reap_stuck!(pdf_import)
        rescue => e
          # One bad record must not abort the sweep for the rest.
          Rails.logger.error("PdfImport.clean failed for #{pdf_import.id}: #{e.class}: #{e.message}")
          Sentry.capture_exception(e) { |scope| scope.set_tags(record_type: name, record_id: pdf_import.id) } if defined?(Sentry)
        end
    end

    def reap_stuck!(pdf_import)
      needs_sync = false
      # Read before the lock — see Import.reap_stuck!.
      family = pdf_import.family

      pdf_import.with_lock do
        next unless pdf_import.reapable_since?(Import::STUCK_AFTER.ago)

        previous_status = pdf_import.status
        if previous_status == "reverting"
          pdf_import.update!(status: :revert_failed, error: Import.interrupted_error_message, reread_token: nil)
        else
          needs_sync = pdf_import.recover_lost_claim!
        end

        DebugLogEntry.capture(
          category: "background_jobs",
          level: "warn",
          message: "Reclaimed PdfImport stuck in #{previous_status} for over #{Import::STUCK_AFTER.inspect} (→ #{pdf_import.status})",
          source: name,
          family: family,
          metadata: { record_type: name, record_id: pdf_import.id, previous_status: previous_status, new_status: pdf_import.status }
        )
      end

      # Outside the row lock — see Import.reap_stuck!.
      family.sync_later if needs_sync
    end

    def create_from_upload!(family:, file:, user:, read_as: nil)
      statement = AccountStatement.create_from_prepared_upload!(
        family: family,
        account: nil,
        prepared_upload: AccountStatement.prepare_upload!(file),
        uploader: user
      )

      create_from_statement!(statement: statement, read_as:)
    rescue AccountStatement::DuplicateUploadError => e
      raise unless e.statement.manageable_by?(user)

      create_from_statement!(statement: e.statement, read_as:)
    end

    def create_from_statement!(statement:, read_as: nil)
      read_as = read_as.presence_in(PdfImport::READ_AS)
      reusable_import = statement.latest_reusable_pdf_import
      if reusable_import && reusable_import.account_id == statement.account_id &&
         reusable_import.date_format == statement.family.date_format
        # Under its lock, and only while unclaimed: a job already reading it keeps its way.
        reusable_import.with_lock { reusable_import.update!(read_as:) if reusable_import.pending? && !reusable_import.ai_processed? } if read_as
        return reusable_import
      end

      create!(family: statement.family, account: statement.account, account_statement: statement, date_format: statement.family.date_format,
              status: :pending, read_as:)
    end

    # Why no model could read a PDF, from Ai::Error::Unavailable's reason: a reading reason
    # (:no_text_layer) or the last way's error class ("InvalidOutput").
    def unavailable_message(reason)
      I18n.t("imports.pdf_import.errors.unavailable.#{reason.to_s.underscore}", default: I18n.t("imports.pdf_import.errors.unavailable.default"), max_pages: MAX_PAGES)
    end
  end

  # The cancellation check passed through the reading and extraction calls. It asks the database,
  # not this object, so a request already sent sees a Stop made while it was running.
  def ai_cancelled? = self.class.cancelled.exists?(id)

  # Stop is a write under the same row lock as the job's status writes: a job finishing between
  # the page render and the click either owns the claim and completes, or leaves it to be stopped.
  def cancel_ai_processing!
    with_lock { reading? && update!(status: :cancelled, error: nil, reread_token: nil) }
  end

  # Only an AI reading can be stopped. A publish that is committing rows runs to its end.
  def reading? = importing? && claim == "read"

  def stoppable_by?(user) = reading? && stop_permitted_for?(user)

  # Stopping is a write. A legacy import has no statement to ask: its account decides, as for the
  # other import actions, and with neither, the baseline statement-manager permission (guests
  # don't have it even when they can view the import).
  def stop_permitted_for?(user)
    if account_statement.present?
      account_statement.manageable_by?(user)
    elsif account_id.present?
      accounts_writable_by?(user)
    else
      AccountStatement.statement_manager?(user)
    end
  end

  # A PdfImport's importing status is a processing claim (AI extraction or
  # publish). Release a lost claim (release_lost_claim!) so the user can re-trigger
  # processing, mirroring ProcessPdfJob's own reclaim; lost reverts keep the
  # base revert_failed behavior.
  def force_fail!(error_message = Import.lost_error_message)
    return super if reverting?

    needs_sync = with_lock do
      return false unless presumed_lost?

      recover_lost_claim!(error_message)
    end
    family.sync_later if needs_sync

    true
  end

  # Under the row lock. A publish whose ledger transaction committed finishes as complete (true:
  # the family needs a sync); publishing again would insert its rows twice. Otherwise the claim
  # is released.
  def recover_lost_claim!(error_message = Import.lost_error_message)
    if data_committed?
      update!(status: :complete, error: nil, reread_token: nil)
    else
      release_lost_claim!(error_message)
      false
    end
  end

  # A lost claim goes back to pending so the user can start it again, except a reading that had
  # already written something (a reread that cleared the previous reading, or an initial reading
  # that classified the document): pending with no rows shows "processing" with nothing to press,
  # so it fails instead, which offers "Read again".
  def release_lost_claim!(error_message = Import.lost_error_message)
    if rows_count.zero? && (reread_token.present? || ai_processed?)
      update!(status: :failed, error: error_message, reread_token: nil)
    else
      update!(status: :pending, reread_token: nil)
    end
  end

  def import!
    return import_bills! if bill_document?
    raise "Account required for PDF import" unless account.present?
    return import_investment! if investment_document?
    return import_balance! if balance_document?

    transaction do
      # Two statements of the family's accounts published at the same time
      # would each write the other's side; locking every account a line may
      # write to, in a fixed order, makes the second wait and then find the
      # first one's leg as already recorded.
      lock_publish_accounts!

      mappings.each(&:create_mappable!)

      # Rows were already filtered against existing records when they were
      # generated, but a provider sync can land in between, so check again here
      # the way TransactionImport#import! does.
      adapter = Account::ProviderImportAdapter.new(account)
      # Entries this statement already consumed during row generation are spoken
      # for. Without excluding them, a statement carrying two same-amount
      # transactions where the account held only one would re-match the surviving
      # row against that same entry and silently drop a genuinely new
      # transaction. Newly synced entries are still caught, because only the
      # already-reconciled ones are excluded.
      claimed = reconciled_entries.pluck(:id)
      reconciled_now = []
      reconciled_at = Time.current

      to_link = []
      to_learn = []
      recorded = recorded_matches(rows.to_a, adapter, claimed)
      new_transactions = rows.filter_map do |row|
        if (existing = recorded[row])
          reconciled_now << existing
          next
        end

        counterparty = counterparty_publish_attributes(row)
        transaction = Transaction.new(
          category: counterparty ? nil : mappings.categories.mappable_for(row.category),
          kind: counterparty&.dig(:kind) || "standard",
          own_untracked_account_id: counterparty&.dig(:own_untracked_account_id),
          entry: Entry.new(
            # Set here so a refund can name a purchase from the same statement.
            id: SecureRandom.uuid,
            account: account,
            date: row.date_iso,
            amount: row.signed_amount,
            name: row.name,
            currency: row.currency,
            notes: row.notes,
            import: self,
            import_locked: true,
            # Born reconciled: the statement being imported is the evidence.
            # Set by id rather than association so activerecord-import writes the
            # column directly on the recursive insert.
            reconciled_at: reconciled_at,
            reconciled_by_statement_id: account_statement&.id,
            reconciled_by_import_id: id
          )
        )
        to_link << [ row, transaction ] if counterparty&.dig(:link)
        to_learn << row if row.counterparty_user_set && counterparty
        transaction
      end

      PdfImport::CardCredits.new(account: account, transactions: new_transactions).apply! if account.credit_card?
      Transaction.import!(new_transactions, recursive: true) if new_transactions.any?
      attach_document!(Transaction.where(id: new_transactions.map(&:id))) if payment_document? # a match waits for the user: match_awaiting_document
      reconcile_entries!(reconciled_now, at: reconciled_at)
      link_counterparts!(to_link)
      learn_identifiers!(to_learn)
      apply_statement_details_to_account!
      # Complete in the ledger's own transaction: a publish whose rows all matched existing
      # entries creates none, so recovery couldn't otherwise tell it committed and would publish
      # it again.
      update!(status: :complete, error: nil)
    end
  end

  # The statement account's last four digits as the statement itself gave
  # them, or as the family entered them. One only a model supplied
  # (PdfImport::Enricher, checked just for being printed somewhere) may be a
  # counterparty's number from a row, so it is neither evidence about which
  # account a line names nor put in a new account's name.
  def statement_identifier_last4
    last4 = account_statement&.account_last4_hint.presence
    return last4 unless last4 && extracted_data.is_a?(Hash) && Array(extracted_data["ai_filled"]).include?("account_last4")

    last4 unless extracted_data["account_number"].to_s.gsub(/\D/, "").last(4) == last4
  end

  # Accounts beyond the import's own that reverting or deleting it changes:
  # the other side of each transfer its transactions are part of. Before
  # publishing there are none; prepare_counterparty_for_publish! keeps only
  # links the publisher may make.
  def preexisting_target_account_ids
    transaction_ids = entries.where(entryable_type: "Transaction").select(:entryable_id)
    counterpart_ids = Transfer.where(outflow_transaction_id: transaction_ids).select(:inflow_transaction_id)
    other_side_ids = Transfer.where(inflow_transaction_id: transaction_ids).select(:outflow_transaction_id)

    Entry.where(entryable_type: "Transaction")
      .where(entryable_id: counterpart_ids).or(Entry.where(entryable_type: "Transaction", entryable_id: other_side_ids))
      .distinct.pluck(:account_id)
  end

  # Rows are edited only while the import waits to be published.
  def configuration_locked?
    !(pending? || failed?)
  end

  # Run as the publisher clicks Publish: a member without preview access
  # publishes plain lines, and a line is only linked to an account the
  # publisher may write to.
  def prepare_counterparty_for_publish!(user)
    return clear_counterparty_classification! unless user&.preview_features_enabled?

    linkable = counterparty_accounts_for(user).unscope(:order).pluck(:id)
    rows.where(counterparty_class: "internal_tracked")
      .where("counterparty_account_id IS NULL OR counterparty_account_id NOT IN (?)", linkable.presence || [ nil ])
      .update_all(counterparty_class: "unknown", counterparty_entry_id: nil)
  end

  # Statement lines are classified as internal or external only while a family
  # member has opted into preview features; the review shows the result only
  # to members who opted in themselves.
  def counterparty_classification_enabled?
    account.present? && family.preview_features_enabled?
  end

  # Drops every classification so publishing imports the lines as plain
  # transactions, for a member who cannot see the classification.
  def clear_counterparty_classification!
    rows.where.not(counterparty_class: nil).update_all(
      counterparty_class: nil, counterparty_account_id: nil, counterparty_entry_id: nil,
      counterparty_confidence: nil, counterparty_reasons: [], counterparty_user_set: false, counterparty_restore: {},
      counterparty_untracked_account_id: nil
    )
  end

  # Accounts a reviewer may name as the other side of a line: ones they can
  # write to, since publishing links a transaction there.
  def counterparty_accounts_for(user)
    family.accounts.visible.writable_by(user).where.not(id: account_id).alphabetically
  end

  # Counted the way publishing by this reviewer will treat each line: one
  # linked to an account they cannot link to needs a decision.
  def counterparty_summary(user)
    visible_ids = counterparty_accounts_for(user).unscope(:order).pluck(:id).to_set
    counts = Hash.new(0)
    rows.pluck(:counterparty_class, :counterparty_account_id).each do |klass, account_id|
      klass = "unknown" if klass == "internal_tracked" && !visible_ids.include?(account_id)
      counts[klass] += 1
    end
    total = counts.values.sum
    {
      internal: counts["internal_tracked"] + counts["internal_untracked"],
      needs_decision: counts["unknown"],
      questions: rows.where(counterparty_user_set: false).count(&:counterparty_question),
      total: total,
      classified: total - counts[nil]
    }
  end

  def revert
    @settled_purchase_ids = settled_purchase_ids
    super
  end

  # Re-targeting is destructive: it releases the statement's evidence on the
  # account being left and rebuilds the rows from scratch. Returns false rather
  # than doing any of that when the import is no longer re-targetable, so a
  # back-button or replayed PATCH cannot unwind a published import.
  def assign_account!(account)
    with_lock do
      return false unless reassignable?

      previous_account_id = account_id
      update!(account: account)

      if (statement = account_statement)
        statement.lock!
        statement.link_to_account!(account) if statement.account_id != account.id
      end
      apply_statement_details_to_account!(account)

      next true if previous_account_id == account.id

      # Matching is per-account, so anything reconciled against the old account
      # is no longer evidence-backed, and the rows have to be judged again.
      release_reconciliations!(previous_account_id)
      if has_extracted_transactions? || extracted_investment.present? || extracted_balance.present?
        generate_rows_from_extracted_data
        sync_mappings
        refresh_status_after_regeneration!
      end

      true
    end
  end

  # A published import's entries already live in the account it was published
  # to, and a running job owns the record while it is importing or reverting.
  # An import that reconciled every line is still re-targetable: it is complete
  # but committed nothing of its own, and the user may well have picked the
  # wrong account.
  def reassignable?
    !data_committed? && !importing? && !reverting?
  end

  def pdf_uploaded?
    statement_backed? || pdf_file.attached?
  end

  # ReadPdf has answered: every reading stores a document type, and the summary is optional prose.
  def ai_processed?
    document_type.present?
  end

  def process_with_ai_later
    # Clearing the token is part of taking the claim: a reread job delayed in
    # the queue must not find its old attempt still owning this processing run.
    return false unless with_lock { pending? && !ai_processed? && rows_count.zero? && pdf_uploaded? && update!(status: :importing, reread_token: nil, claim: "read", processing_progress: self.class.fresh_progress) }

    queued = begin
      ProcessPdfJob.perform_later(self)
    rescue StandardError => e
      Rails.logger.error("Failed to enqueue PDF processing for import #{id}: #{e.class.name}")
      false
    end
    return true if queued

    # perform_later can also return false without raising. A reread that claimed the import in the
    # meantime holds a token, and its claim isn't this attempt's to release.
    with_lock { update!(status: :pending) if importing? && reread_token.nil? }
    false
  end

  # What the document is (Ai::Generations::ReadPdf), read the way the upload asked for.
  def process_with_ai(reread_token: nil, cancelled: nil)
    outcome = pdf_reading.read(read_as: requested_way, cancelled:)
    analysis = Analysis.new(summary: outcome.value[:summary],
                            document_type: checked_document_type(outcome.value[:document_type] || "other"),
                            data_kinds: checked_data_kinds(outcome.value[:data_kinds]),
                            extracted_data: outcome.value[:extracted_data])
    return unless with_claim(reread_token) do
      update!(ai_summary: analysis.summary, document_type: analysis.document_type, document_data_kinds: analysis.data_kinds)
    end
    return unless with_claim(reread_token) { sync_statement_metadata_from_process_result(analysis); true }

    analysis
  end

  # The statement's rows, read by the rules or by a model (PdfImport::Extraction) the way the
  # upload asked for. A failing model extraction is kept and flagged for review, never dropped.
  def extract_transactions(reread_token: nil, cancelled: nil)
    return unless statement_with_transactions?

    extraction = PdfImport::Extraction.new(self, cancelled:).call(read_as: requested_way)
    # String keys: every reader here digs with strings, and jsonb keeps the hash as assigned
    # until the record is reloaded.
    data = extraction.data
    data = data.merge("transactions" => PdfImport::SourcePages.new(pdf_reading.text_pages, file: pdf_reading.file).call(data["transactions"])) if data["transactions"].present?
    return unless with_claim(reread_token) { update!(extracted_data: data, **extraction.attributes) }
    return unless with_claim(reread_token) { sync_statement_metadata_from_extracted_data(data); true }

    data
  end

  # The kinds of data the document holds that Sure does not import from it yet: a bank or card
  # statement's transactions and balances, and an investment statement's holdings, trades and
  # balance, are read into Sure.
  def unextracted_data_kinds
    imported = if statement_with_transactions? then %w[transactions balances]
    elsif investment_document? then %w[holdings trades balances]
    elsif balance_document? then %w[balances valuations]
    elsif document_type == "payslip" then %w[income transactions]
    elsif document_type == "receipt" then %w[transactions]
    elsif bill_document? then %w[bills]
    else []
    end
    document_data_kinds - imported
  end

  # An investment or retirement statement's positions, trades and balances
  # (Ai::Generations::ExtractInvestmentStatement), read by a model over every page.
  def extract_investment(reread_token: nil, cancelled: nil)
    return unless investment_document?

    outcome = pdf_reading.answer(Ai::Generations::ExtractInvestmentStatement, cancelled:)
    return if cancelled&.call

    data = { "investment" => PdfImport::IsinTickers.new(self).fill(outcome.value.deep_stringify_keys) }
    return unless with_claim(reread_token) { update!(extracted_data: data, **reading_attributes(outcome, tuned_model: pdf_reading.model&.name)) }

    data
  end

  def investment_document? = document_type.in?(INVESTMENT_DOCUMENT_TYPES)

  def extracted_investment
    extracted_data.is_a?(Hash) ? extracted_data["investment"].presence || {} : {}
  end

  def investment_adjustment_count = rows.where(resource_type: PdfImport::InvestmentRows::ADJUSTMENT).count

  # The statement's total value and its date, for the review: publishing sets the balance to it.
  def investment_statement_value
    value = extracted_investment["total_value"]
    date = Date.iso8601(extracted_investment["statement_date"].to_s)
    { date:, money: Money.new(value.to_d, account&.currency || self.class.iso_currency(extracted_investment["currency"]) || family.currency) } if value.present?
  rescue ArgumentError
    nil
  end

  # A loan statement's balance owed and terms, or a property valuation's value
  # (Ai::Generations::ExtractBalanceStatement).
  def extract_balance(reread_token: nil, cancelled: nil)
    return unless balance_document?

    outcome = pdf_reading.answer(Ai::Generations::ExtractBalanceStatement, cancelled:)
    data = { "balance" => outcome.value.deep_stringify_keys }
    return unless with_claim(reread_token) { update!(extracted_data: data, **reading_attributes(outcome, tuned_model: pdf_reading.model&.name)) }

    data
  end

  def balance_document? = document_type.in?(BALANCE_DOCUMENT_TYPES)

  def extracted_balance
    extracted_data.is_a?(Hash) ? extracted_data["balance"].presence || {} : {}
  end

  # A payslip, receipt or bill's payee or employer, amount and dates
  # (Ai::Generations::ExtractPaymentDocument). A payslip or receipt is kept as one extracted
  # transaction too, so it is matched, categorized and published as a statement's rows are.
  def extract_payment_document(reread_token: nil, cancelled: nil)
    return unless payment_document? || bill_document?

    outcome = pdf_reading.answer(Ai::Generations::ExtractPaymentDocument, cancelled:, document_type:)
    document = outcome.value.deep_stringify_keys
    data = { "document" => document }
    data["transactions"] = [ payment_transaction(document) ].compact if payment_document?
    return unless with_claim(reread_token) { update!(extracted_data: data, **reading_attributes(outcome, tuned_model: pdf_reading.model&.name)) }

    data
  end

  def payment_document? = document_type.in?(PAYMENT_DOCUMENT_TYPES)

  # The transaction already in the account that this receipt or payslip matched, while the PDF
  # isn't on it yet. The user attaches it, since only they can tell the match is right.
  def match_awaiting_document
    return unless payment_document? && complete?

    # From this import's own record: a later statement takes over the entry's reconciliation mark.
    entry = Entry.where(id: extraction_dependencies, account_id:, entryable_type: "Transaction").where.not(id: entries.select(:id)).first
    entry if entry && !document_attached?(entry.entryable)
  end

  # True once the PDF is on the transaction it matched.
  def attach_document_to_match!
    return false unless (entry = match_awaiting_document)

    attach_document!([ entry.entryable ])
    match_awaiting_document.nil?
  end

  def bill_document? = document_type.in?(BILL_DOCUMENT_TYPES)

  def extracted_document
    extracted_data.is_a?(Hash) ? extracted_data["document"].presence || {} : {}
  end

  # A document whose rows Sure can publish: a statement's transactions, an investment statement's
  # trades and position adjustments, a loan or property document's balance, a payslip or receipt's
  # payment, or a bill.
  def importable_document?
    statement_with_transactions? || investment_document? || balance_document? || payment_document? || bill_document?
  end

  # Bills this import declared, which reverting removes: they hang off the family, not the import.
  def created_bills
    ids = extracted_data.is_a?(Hash) ? Array(extracted_data["created_bill_ids"]) : []
    ids.any? ? family.recurring_transactions.where(id: ids) : RecurringTransaction.none
  end

  def data_committed?
    super || created_bills.exists?
  end

  # The checks a kept extraction failed, for the review flag.
  def failed_checks
    return [] unless extraction_flagged?
    # Other documents have no balances to check, only pages that may not have been read.
    return %w[complete] unless statement_with_transactions?

    Ai::Generations::ExtractBankStatement::Checks.from_h(extraction_checks).failed.map(&:to_s)
  end

  def extraction_flagged? = extraction_checks.present? && extraction_checks["passed"] == false

  # "Read again as…" is offered before anything is published: while the rows wait for review,
  # after a failure, or when a flagged reading finished without rows.
  def rereadable?
    !entries.exists? && (pending? || failed? || cancelled? || (complete? && extraction_flagged?))
  end

  # "Read again as…": a badly read statement, read another way without changing the config. The
  # import is claimed under its row lock with an attempt-specific token, as publishing claims it,
  # and the previous reading stays until ProcessPdfJob starts (#clear_reading!), so a job that
  # can't be queued loses nothing.
  def reread!(read_as)
    read_as = read_as.to_s
    raise ArgumentError, "unknown way #{read_as}" unless READ_AS.include?(read_as)
    return false unless pdf_uploaded?
    begin
      return false if read_as != "auto" && !pdf_reading.usable?(read_as)   # this file can't be read that way
      return false if pdf_reading.page_count.to_i > MAX_PAGES   # the job would drop the current reading, then refuse
    rescue Ai::Error::Unavailable   # the last route was removed after the form was shown
      return false
    end

    previous = nil
    token = with_lock do
      next false unless rereadable?

      previous = { status:, read_as: self.read_as }
      attempt = SecureRandom.uuid
      update!(read_as:, status: :importing, reread_token: attempt, claim: "read",
              processing_progress: self.class.fresh_progress.merge(processing_progress.slice("page_count"))) # same document
      attempt
    end
    return false unless token

    queued = begin
      ProcessPdfJob.perform_later(self, reread: true, reread_token: token)
    rescue StandardError => e
      Rails.logger.error("Failed to enqueue PDF reread for import #{id}: #{e.class.name}")
      false
    end
    return true if queued

    # Restore only while this attempt still owns the claim. A job that has
    # started reading owns the import now; its way must not change underneath it.
    with_lock do
      update!(status: previous[:status], read_as: previous[:read_as], reread_token: nil) if importing? && reread_token == token
    end
    :enqueue_failed
  end

  # Runs a write only while this attempt still owns the import. A long OCR read can outlive the
  # claim's recovery window; once another reread takes over, the stale job must leave the new
  # attempt's data and token alone. Stop clears the token as well as the status, so cancellation
  # needs its own check: a late model result must not overwrite a stopped import.
  def with_claim(token)
    with_lock do
      next false if cancelled?
      next false if token.blank? && reread_token.present?
      next false if token.present? && !(importing? && reread_token == token)

      yield
    end
  end

  # When a reread's job starts and still holds its own claim: the previous
  # reading goes, rows and all. A delayed job from an earlier attempt returns
  # false, leaving a newer reread or a publish intact. The token is kept so a retry after this
  # cleanup still owns the import; it is released when the job reaches a terminal status.
  def clear_reading!(reread_token: nil)
    with_lock do
      return false if reread_token.present? && !(importing? && self.reread_token == reread_token)

      release_reconciliations!(account_id)
      all_rows.delete_all
      all_rows.reset
      rows.reset
      self.class.reset_counters(id, :rows)
      update!(ai_summary: nil, document_type: nil, document_data_kinds: [], extracted_data: nil, extraction_checks: nil,
              read_with: nil, read_model: nil, error: nil)
      true
    end
  end

  # One reader per record, so a job's ReadPdf, extraction and enrichment share one download and
  # text layer. The file runs local OCR for an image-only PDF when its text is read, which only
  # happens inside the job; reread!'s usable? asks only text_layer?, which never runs OCR.
  def pdf_reading
    @pdf_reading ||= Ai::PdfReading.new(file: DocumentFile.new(pdf_file_content, filename: pdf_filename, ocr: true), family:)
  end

  # The account type a statement of this document type belongs to.
  STATEMENT_ACCOUNT_TYPES = { "bank_statement" => "Depository", "credit_card_statement" => "CreditCard",
                              "investment_statement" => "Investment", "retirement_statement" => "Investment",
                              "loan_statement" => "Loan", "property_valuation" => "Property",
                              "payslip" => "Depository" }.freeze
  INVESTMENT_DOCUMENT_TYPES = %w[investment_statement retirement_statement].freeze
  # Documents that state one balance or value: a loan's balance owed, a property's valuation.
  BALANCE_DOCUMENT_TYPES = %w[loan_statement property_valuation].freeze
  VALUATION_ROW = "valuation"
  # Documents that record one payment: a payslip's net pay, a receipt's total. They become one
  # transaction through the statement path, with the PDF attached.
  PAYMENT_DOCUMENT_TYPES = %w[payslip receipt].freeze
  BILL_DOCUMENT_TYPES = %w[bill].freeze
  BILL_ROW = "bill"

  AccountSuggestion = Data.define(:account, :last4)

  # Four digits written as an account number: "••1234", "•••• 1234",
  # "**** 1234", "XXXX-1234", "x1234", "...1234", "ending 1234", "#1234".
  MARKED_ACCOUNT_DIGITS = /(?:[•*]+|\.{2,}|\bx+|\bending\s+(?:in\s+)?|#)[\s-]?(\d{4})(?!\d)/i
  GENERIC_INSTITUTION_WORDS = %w[bank banking the of and card cards credit account accounts savings group limited ltd inc plc co corp financial].freeze

  # Statements often print a symbol where an ISO code is expected ("S$").
  CURRENCY_SYMBOL_CODES = {
    "S$" => "SGD", "A$" => "AUD", "AU$" => "AUD", "C$" => "CAD", "CA$" => "CAD", "NZ$" => "NZD",
    "HK$" => "HKD", "US$" => "USD", "R$" => "BRL", "€" => "EUR", "£" => "GBP", "₹" => "INR", "RM" => "MYR"
  }.freeze

  def self.iso_currency(value)
    raw = value.to_s.strip.upcase
    return nil if raw.blank?

    Money::Currency.new(CURRENCY_SYMBOL_CODES.fetch(raw, raw)).iso_code
  rescue Money::Currency::UnknownCurrencyError
    nil
  end

  def statement_account_type
    STATEMENT_ACCOUNT_TYPES[document_type]
  end

  # The account this statement most likely belongs to, among `accounts` (the
  # ones the reviewer can reach), for the review screen to preselect. Only
  # accounts of the statement's type are considered, and nothing is linked
  # until the reviewer saves it.
  def account_suggestion(accounts)
    return nil if account.present? || statement_account_type.nil?

    candidates = accounts.where(accountable_type: statement_account_type)
    conflicting = candidates.visible.select { |candidate| contradicts_statement?(candidate) }.map(&:id)
    candidates = candidates.where.not(id: conflicting) if conflicting.any?
    found = matched_account(candidates) || account_created_for_this_import(candidates)
    found && AccountSuggestion.new(account: found, last4: statement_last4)
  end

  # Starting values for an account created from this statement. Its balance is
  # the statement's opening balance on the day before the period starts, so
  # once the rows are published the account ends on the closing balance.
  # Without both, balance and date are left for the user to fill in.
  def new_account_attributes
    start_on = parse_statement_date(extracted_data&.dig("period", "start_date")) || account_statement&.period_start_on
    opening = statement_opening_balance
    known_start = opening.present? && start_on.present?

    {
      name: new_account_name,
      institution_name: statement_institution,
      currency: statement_currency_code,
      balance: (opening if known_start),
      opening_balance_date: (start_on - 1.day if known_start),
      subtype: statement_account_details["subtype"],
      accountable_attributes: statement_card_terms.presence
    }
  end

  # What the statement says about its account beyond the rows, as read by
  # PdfImport::Enricher: the product name, a depository subtype, card terms.
  def statement_account_details
    extracted_data&.dig("account_details") || {}
  end

  CARD_TERMS = %w[available_credit minimum_payment apr annual_fee due_day].freeze

  def statement_card_terms
    return {} unless statement_account_type == "CreditCard"

    terms = statement_account_details.slice(*CARD_TERMS).compact
    close_day = account_statement&.period_end_on&.day
    terms["statement_close_day"] = close_day if close_day
    terms.symbolize_keys
  end

  # Fills the account's own details from its statement where the account has
  # none yet: the bank, a depository subtype, card terms. A card's balance
  # terms describe this statement, so a later statement replaces them.
  def apply_statement_details_to_account!(target = account)
    return unless target

    target.institution_name = statement_institution if target.institution_name.blank? && statement_institution
    accountable = target.accountable
    if (subtype = statement_account_details["subtype"]) && accountable.respond_to?(:subtype=) && accountable.subtype.blank? &&
        accountable.class.const_defined?(:SUBTYPES) && accountable.class::SUBTYPES.key?(subtype)
      accountable.subtype = subtype
    end
    if accountable.is_a?(CreditCard)
      statement_card_terms.each do |attr, value|
        next unless accountable.enrichable?(attr)
        next if attr.in?(%i[due_day statement_close_day]) && accountable.public_send(attr).present?

        accountable.public_send("#{attr}=", value)
      end
    end
    target.save! if target.changed? || accountable.changed?
  rescue ActiveRecord::RecordInvalid => e
    DebugLogEntry.capture(
      category: "import",
      level: "warn",
      message: "PdfImport: could not apply statement details to the account (#{e.record.errors.full_messages.to_sentence})",
      source: "pdf_import",
      family: family,
      account: target,
      metadata: { import_id: id }
    )
  end

  # The opening balance as a number. A model can return it as printed
  # ("1,050.00 DR"); anything but a plain number is left for the user.
  def statement_opening_balance
    statement_balance("opening_balance")
  end

  def statement_closing_balance
    statement_balance("closing_balance")
  end

  # Both of the statement's balances with the days they hold on, shown beside
  # the opening balance a new account takes: a statement often prints only its
  # closing balance, and the opening one is worked out from the rows. Nil
  # unless both balances and the period are known.
  def statement_balance_summary
    opening = statement_opening_balance
    closing = statement_closing_balance
    start_on = parse_statement_date(extracted_data&.dig("period", "start_date")) || account_statement&.period_start_on
    end_on = parse_statement_date(extracted_data&.dig("period", "end_date")) || account_statement&.period_end_on
    return unless opening && closing && start_on && end_on

    currency = statement_currency_code
    { opening: Money.new(opening, currency), opening_on: start_on - 1.day, closing: Money.new(closing, currency), closing_on: end_on }
  end

  def statement_institution
    account_statement&.sanitized_parser_output&.dig("extracted_institution").presence
  end

  # The statement row defaults to the family currency at upload; the one
  # read from the document is the account's own.
  def statement_currency_code
    document_currency_code || account_statement&.statement_currency.presence || family.currency
  end

  # The currency read from the document itself, nil until something has read
  # one. Unlike #statement_currency_code it never falls back to a default, so
  # it is safe to hand to a reader as a fact about the statement.
  def document_currency_code
    self.class.iso_currency(account_statement&.sanitized_parser_output&.dig("extracted_currency"))
  end

  # "DBS Bank Credit card ••1234": what the statement is, and the digits that
  # let next month's statement find this account again.
  def new_account_name
    product = statement_account_details["account_name"].presence
    product = nil if product && statement_institution && product.downcase.include?(statement_institution.downcase)
    kind = product || I18n.t("imports.pdf_import.new_account_kind.#{statement_account_type.to_s.underscore}", default: "").presence
    last4 = statement_identifier_last4
    [ statement_institution, kind, last4 && "••#{last4}" ].compact.join(" ").presence
  end

  def statement_last4
    account_statement&.account_last4_hint.presence
  end

  def credit_card_statement?
    document_type == "credit_card_statement" || account&.classification == "liability"
  end

  def bank_statement?
    document_type == "bank_statement"
  end

  def statement_with_transactions?
    document_type.in?(Ai::PdfReading::STATEMENT_TYPES)
  end

  def has_extracted_transactions?
    extracted_data.present? && extracted_data["transactions"].present?
  end

  def extracted_transactions
    extracted_data&.dig("transactions") || []
  end

  def generate_rows_from_extracted_data
    return generate_investment_rows if investment_document?
    return generate_balance_rows if balance_document?
    return generate_bill_rows if bill_document?

    transaction do
      # insert_all! below bypasses ActiveRecord, so the `rows` association is
      # never populated with what it wrote. Reload before destroying, or a second
      # call on the same in-memory record (assign_account! regenerating after
      # ProcessPdfJob already generated) clears a stale empty collection, deletes
      # nothing, and collides on (import_id, source_row_number).
      clear_rows!

      unless has_extracted_transactions?
        update_column(:rows_count, 0)
        return
      end

      # The amounts are in the statement's currency, or their section's when a
      # multi-currency statement was read by rules; an account in another
      # currency converts them when it syncs.
      currency = document_currency_code || account&.currency || statement_currency_code
      candidates = extracted_transactions.map.with_index(1) do |txn, index|
        Import::Row.new(
          import: self,
          source_row_number: index,
          date: format_date_for_import(txn["date"]),
          amount: txn["amount"].to_s,
          name: txn["name"].to_s,
          original_name: txn["original_name"].presence,
          category: txn["category"].to_s,
          notes: txn["notes"].to_s,
          source_page: txn["page"],
          currency: self.class.iso_currency(txn["currency"]) || currency
        )
      end

      lock_accounts!([]) if account.present?
      unmatched, matched_entries = partition_already_recorded(candidates)

      reconcile_entries!(matched_entries)

      classifications = if counterparty_classification_enabled?
        remember_statement_identifiers!
        Import::CounterpartyClassifier.new(self).classify(unmatched)
      else
        []
      end

      mapped_rows = unmatched.map.with_index(1) do |row, index|
        classification = classifications[index - 1]
        {
          import_id: id,
          source_row_number: index,
          date: row.date,
          amount: row.amount,
          name: row.name,
          original_name: row.original_name,
          category: row.category,
          notes: row.notes,
          source_page: row.source_page,
          currency: row.currency,
          counterparty_class: classification&.counterparty_class,
          counterparty_account_id: classification&.account_id,
          counterparty_entry_id: classification&.entry_id,
          counterparty_confidence: classification&.confidence,
          counterparty_reasons: classification&.reasons || [],
          counterparty_untracked_account_id: classification&.untracked_account_id
        }
      end

      Import::Row.insert_all!(mapped_rows) if mapped_rows.any?
      # Drop the now-stale association cache so later reads (sync_mappings, the
      # view) see what was actually written.
      rows.reset
      update_column(:rows_count, mapped_rows.size)
    end
  end

  # Transactions this statement reconciled against records that already existed.
  # Derived from the statement link rather than stored, so it cannot go stale.
  def reconciled_entries
    return Entry.none if account_statement.blank?

    Entry.reconciled_by_statement(account_statement)
  end

  def extraction_dependencies = Array(extracted_data&.dig(RECONCILED_IDS_KEY)).map(&:to_s)

  # The half of reconciled_entries this import did not create -- transactions the
  # account already held when the statement arrived. Everything this import
  # creates is born reconciled too, so the two have to be told apart before
  # either count means anything.
  def already_recorded_entries
    reconciled_entries.where.not(id: entries.select(:id))
  end

  # The next three are memoized because the summary dialog and the review screen
  # each read them more than once, and every read is its own COUNT -- rendering
  # the dialog issued roughly fifteen queries for a static summary. They report
  # a finished outcome for display, so a value cached for the life of the
  # request is what callers want; anything re-judging the import recomputes from
  # the entries directly. (`||=` is safe here: 0 is truthy in Ruby.)
  def already_recorded_count
    @already_recorded_count ||= already_recorded_entries.count
  end

  # Lines written into the statement's own account; provisional legs this
  # import wrote into other accounts are not lines of this statement.
  def imported_count
    @imported_count ||= entries.where(account_id: account_id).count
  end

  # Rows still on offer. import! creates an entry per row and leaves the rows in
  # place as the record of what was published, so past that point rows_count is
  # a history, not a queue. Memoized mostly for data_committed?, which is two
  # more EXISTS queries every time it is asked.
  def awaiting_review_count
    @awaiting_review_count ||= data_committed? ? 0 : rows_count
  end

  # No query: extracted_data is already in memory.
  def extracted_count
    extracted_transactions.size
  end

  # Whether the statement described transactions the account already had. The
  # difference between "nothing to import" and "nothing was found".
  def reconciled_anything?
    already_recorded_count.positive?
  end

  # The reading that queued the email goes with it: a reread before it's delivered would otherwise
  # change what it says.
  def send_next_steps_email(user)
    PdfImportMailer.with(
      user: user,
      pdf_import: self,
      reading: { document_type:, summary: ai_summary, failed_checks: }
    ).next_steps.deliver_later
  end

  def uploaded?
    pdf_uploaded?
  end

  def configured?
    ai_processed? && rows_count > 0
  end

  def cleaned?
    configured? && rows.all?(&:valid?)
  end

  def publishable?
    (account.present? || bill_document?) && importable_document? && cleaned? && mappings.all?(&:valid?)
  end

  def cleaned_from_validation_stats?(invalid_rows_count:)
    (account.present? || bill_document?) && importable_document? && super
  end

  def publishable_from_validation_stats?(invalid_rows_count:)
    (account.present? || bill_document?) && importable_document? && super
  end

  def column_keys
    if investment_document? then %i[date entity_type ticker qty price amount name]
    elsif balance_document? then %i[date amount name]
    elsif bill_document? then %i[date amount name entity_type notes]
    else %i[date amount name category notes]
    end
  end

  def requires_csv_workflow?
    false
  end

  def pdf_file_content
    return @pdf_file_content if defined?(@pdf_file_content)
    return @pdf_file_content = account_statement.original_file.download if statement_backed?

    @pdf_file_content = pdf_file.download if pdf_file.attached?
  end

  def pdf_filename
    return account_statement.filename if statement_backed?

    pdf_file.filename.to_s if pdf_file.attached?
  end

  def statement_backed?
    account_statement&.original_file&.attached?
  end

  def required_column_keys
    investment_document? ? %i[date entity_type amount] : %i[date amount]
  end

  def mapping_steps
    base = []
    # Only include CategoryMapping if rows have non-empty categories
    base << Import::CategoryMapping if rows.where.not(category: [ nil, "" ]).exists?
    # Note: PDF imports use direct account selection in the UI, not AccountMapping
    # AccountMapping is designed for CSV imports where rows have different account values
    base
  end

  # A reread can replace rows that had categories with rows that have none. mapping_steps then
  # has no category step, so the superclass leaves the old mapping behind and publishing creates
  # an obsolete category. Drop mappings whose key no longer occurs in the rows.
  def sync_mappings(keep_choices: false)
    super
    keys = rows.where.not(category: [ nil, "" ]).distinct.pluck(:category)
    mappings.where(type: Import::CategoryMapping.name).where.not(key: keys).destroy_all
  end

  private
    def requested_way = read_as.presence&.to_sym || :auto

    # The model calls a statement a statement reliably, but mixes up a card's and
    # a bank account's often enough that the document's own wording decides
    # between the two. Its text layer is enough; OCR is left to extraction.
    def generate_investment_rows
      transaction do
        clear_rows!
        attributes = PdfImport::InvestmentRows.new(self).attributes
        Import::Row.insert_all!(attributes) if attributes.any?
        rows.reset
        update_column(:rows_count, attributes.size)
      end
    end

    # Trades and position adjustments become the account's trades, and the statement's total value
    # its balance on the statement date. Each entry belongs to this import, so reverting removes it.
    def import_investment!
      transaction do
        lock_accounts!([])
        trades = rows.map { |row| investment_trade(row) }
        Trade.import!(trades, recursive: true) if trades.any?
        record_statement_value!
        update!(status: :complete, error: nil)
      end
    end

    def investment_trade(row)
      security = investment_security(row.ticker, row.exchange_operating_mic)
      label = row.entity_type
      cash_only = label.in?(%w[Dividend Interest Fee])
      qty = cash_only ? 0 : row.qty.to_d.abs * (label == "Sell" ? -1 : 1)
      price = cash_only ? 0 : row.price.to_d
      # Entry amounts are outflows when positive: a buy or fee spends cash, a sale or income adds it.
      amount = cash_only ? row.amount.to_d.abs * (label == "Fee" ? 1 : -1) : qty * price
      Trade.new(
        security:, qty:, price:, currency: row.currency.presence || account.currency, investment_activity_label: label,
        entry: Entry.new(account:, date: row.date_iso, amount:, name: row.name, currency: row.currency.presence || account.currency,
                         import: self, import_locked: true)
      )
    end

    def investment_security(ticker, exchange_operating_mic)
      @investment_securities ||= {}
      return nil if ticker.blank?

      @investment_securities[[ ticker, exchange_operating_mic ]] ||= Security::Resolver.new(ticker, exchange_operating_mic: exchange_operating_mic.presence).resolve
    end

    # The statement's total value as the account's balance on the statement date. A valuation the
    # account already had that day is left alone: it isn't this import's to revert.
    def record_statement_value!
      value = extracted_investment["total_value"]
      date = iso_date(extracted_investment["statement_date"])
      record_valuation!(value.to_d, date) if value.present? && date
    end

    # The document's balance or value as one row for review, unless the account already has a
    # valuation that day.
    def generate_balance_rows
      transaction do
        clear_rows!
        balance = extracted_balance["balance"]
        date = iso_date(extracted_balance["statement_date"])
        attributes = []
        if balance.present? && date && !account&.entries&.valuations&.exists?(date:)
          attributes << { import_id: id, source_row_number: 1, resource_type: VALUATION_ROW, date: date.strftime(date_format),
                          amount: balance.to_d.abs.to_s, currency: account&.currency || balance_currency,
                          name: I18n.t("imports.pdf_import.balance.row_name.#{document_type}") }
        end
        Import::Row.insert_all!(attributes) if attributes.any?
        rows.reset
        update_column(:rows_count, attributes.size)
      end
    end

    def balance_currency = self.class.iso_currency(extracted_balance["currency"]) || family.currency

    # Each row becomes the account's balance on its date, and a loan's printed terms fill the
    # loan's own where it has none.
    def import_balance!
      transaction do
        lock_accounts!([])
        rows.each { |row| record_valuation!(row.amount.to_d.abs, Date.strptime(row.date, date_format)) }
        apply_loan_terms!
        update!(status: :complete, error: nil)
      end
    end

    LOAN_TERMS = { "interest_rate" => :interest_rate, "rate_type" => :rate_type, "loan_type" => :subtype,
                   "original_amount" => :initial_balance }.freeze

    def apply_loan_terms!
      loan = account.accountable
      return unless loan.is_a?(Loan)

      LOAN_TERMS.each do |key, attr|
        value = extracted_balance[key]
        next if value.blank? || loan.public_send(attr).present? || !loan.enrichable?(attr)

        loan.public_send("#{attr}=", value)
      end
      loan.save! if loan.changed?
    end

    # A balance on `date` that belongs to this import, so reverting removes it. A valuation the
    # account already had that day is left alone: it isn't this import's to revert.
    def record_valuation!(amount, date)
      return if account.entries.valuations.exists?(date:)

      result = Account::ReconciliationManager.new(account).reconcile_balance(balance: amount, date:)
      raise "Could not record the statement value: #{result.error_message}" unless result.success?

      account.entries.valuations.where(date:).update_all(import_id: id, import_locked: true)
    end

    # A payslip's net pay as income, or a receipt's total as spending, in the extracted
    # transactions' shape (positive is money in).
    def payment_transaction(document)
      date = iso_date(document["document_date"])
      amount = (document_type == "payslip" ? document["net_pay"].presence || document["amount"] : document["amount"])&.to_d
      return unless date && amount&.nonzero?

      counterparty = document["counterparty"].presence || I18n.t("imports.document_types.#{document_type}")
      notes = if document_type == "payslip" && document["gross_pay"].present?
        I18n.t("imports.pdf_import.payment.payslip_notes", gross: document["gross_pay"], deductions: document["total_deductions"] || 0)
      else
        document["description"]
      end
      { "date" => date.iso8601, "amount" => (document_type == "payslip" ? amount.abs : -amount.abs).to_f, "name" => counterparty,
        "notes" => notes.to_s, "category" => "" }
    end

    # Active Storage replaces some characters of a name when it reads it back.
    def document_attached?(transaction)
      name = ActiveStorage::Filename.new(pdf_filename.to_s).to_s
      transaction.attachments.any? { _1.filename.to_s == name }
    end

    # The uploaded PDF on each transaction, once: a receipt or payslip is the payment's evidence.
    def attach_document!(transactions)
      content, filename = pdf_file_content, pdf_filename
      return if content.blank? || filename.blank? || content.bytesize > Transaction::MAX_ATTACHMENT_SIZE

      transactions.compact.each do |transaction|
        next unless transaction.is_a?(Transaction)
        next if document_attached?(transaction)
        next if transaction.attachments.size >= Transaction::MAX_ATTACHMENTS_PER_TRANSACTION

        transaction.attachments.attach(io: StringIO.new(content), filename:, content_type: "application/pdf")
      end
    end

    # A bill as one row: payee, amount due, first due date and how often it recurs.
    def generate_bill_rows
      transaction do
        clear_rows!
        document = extracted_document
        due = iso_date(document["due_date"]) || iso_date(document["document_date"])
        attributes = []
        if document["amount"].present? && due
          attributes << { import_id: id, source_row_number: 1, resource_type: BILL_ROW, date: due.strftime(date_format),
                          amount: document["amount"].to_d.abs.to_s, name: document["counterparty"].presence || document["description"].to_s,
                          entity_type: document["frequency"].presence || "monthly", notes: document["description"].to_s,
                          currency: self.class.iso_currency(document["currency"]) || account&.currency || family.currency }
        end
        Import::Row.insert_all!(attributes) if attributes.any?
        rows.reset
        update_column(:rows_count, attributes.size)
      end
    end

    # Each bill row becomes a declared bill (RecurringTransaction::DeclaredBill), on the chosen
    # account if there is one. Their ids are kept so reverting can remove them.
    def import_bills!
      transaction do
        created = rows.map do |row|
          series = RecurringTransaction::DeclaredBill.new(family:, user: bill_owner, attrs: {
            name: row.name, amount: row.amount, first_due_on: Date.strptime(row.date, date_format).iso8601,
            frequency_preset: row.entity_type, account_id: account_id, notes: row.notes,
            payment_url: extracted_document["payment_url"], currency: row.currency
          }).build
          raise ActiveRecord::RecordInvalid.new(series) unless series.errors.none? && RecurringTransaction::DeclaredBill.save(series)

          series
        end
        update!(extracted_data: extracted_data.merge("created_bill_ids" => created.map(&:id)), status: :complete, error: nil)
      end
    end

    # Whose write access decides the bill's account: the account was already checked when the
    # reviewer chose it, so the family's admin, who may write to every account.
    def bill_owner = family.users.find_by(role: :admin) || family.users.first

    def iso_date(value)
      Date.iso8601(value.to_s)
    rescue ArgumentError
      nil
    end

    def checked_data_kinds(flags)
      return [] unless flags.is_a?(Hash)

      DOCUMENT_DATA_KINDS.select { flags[_1.to_sym] == true || flags[_1] == true }
    end

    def checked_document_type(document_type)
      return document_type unless document_type.in?(Ai::PdfReading::STATEMENT_TYPES)

      text = DocumentFile::TextLayer.pages(pdf_file_content, max_pages: 3).join("\n")
      detected = DocumentFile::StatementKind.detect(text)
      if detected && detected != document_type
        Rails.logger.info("PdfImport #{id}: statement wording reads as #{detected}, not #{document_type}")
      end
      detected || document_type
    rescue StandardError => e
      Rails.logger.warn("PdfImport #{id}: could not check statement type (#{e.class})")
      document_type
    end

    # A shared entry can be owned by only one import at a time. Another reading on the same
    # statement and account that recorded the same entry as its dependency still needs the mark,
    # so clearing this reading reassigns ownership to it rather than dropping the evidence.
    def surviving_owners_for(entry_ids, account_scope_id)
      return {} if entry_ids.empty?

      wanted = entry_ids.map(&:to_s)
      self.class.where(account_id: account_scope_id, account_statement_id:).where.not(id:).find_each.each_with_object({}) do |other, owners|
        (other.extraction_dependencies & wanted).each { owners[_1] ||= other.id }
      end
    end

    # A statement's posting date routinely differs by a day or two from the date
    # a provider recorded for the same transaction, so matching allows a small
    # window rather than demanding an exact date.
    RECONCILIATION_DATE_WINDOW = 3

    # Splits candidate rows into those that are genuinely new and the existing
    # entries the rest already correspond to. Matching is per-account, so with no
    # account assigned yet every row is treated as new and judged again once the
    # user picks one (see assign_account!).
    # How a classified line is written. Lines between the family's own
    # accounts carry no category and a transfer kind, so they stay out of
    # income and spending; a line to a tracked account is linked to the
    # other side once both exist.
    def counterparty_publish_attributes(row)
      case row.counterparty_class
      when "internal_tracked"
        target = counterparty_target(row)
        return nil if target.nil?

        kind = row.signed_amount.negative? ? "funds_movement" : Transfer.kind_for_account(target, from_account: account)
        { kind: kind, link: true, target: target }
      when "internal_untracked"
        untracked_id = row.counterparty_untracked_account_id && family.own_untracked_accounts.where(id: row.counterparty_untracked_account_id).pick(:id)
        { kind: "funds_movement", link: false, own_untracked_account_id: untracked_id }
      end
    end

    def counterparty_target(row)
      return if row.counterparty_account_id.blank? || row.counterparty_account_id == account_id

      @counterparty_targets ||= {}
      @counterparty_targets.fetch(row.counterparty_account_id) do
        @counterparty_targets[row.counterparty_account_id] = family.accounts.visible.find_by(id: row.counterparty_account_id)
      end
    end

    def lock_publish_accounts!
      lock_accounts!(rows.where(counterparty_class: "internal_tracked").where.not(counterparty_account_id: nil).distinct.pluck(:counterparty_account_id))
    end

    # Each link runs in its own savepoint: a counterpart claimed, edited or
    # removed since review leaves that line a plain transaction instead of
    # failing the whole publish.
    def link_counterparts!(pairs)
      pairs.each do |row, transaction|
        counterpart = counterpart_transaction_for(row, transaction)
        if counterpart.nil?
          write_provisional_leg!(row, transaction)
          next
        end

        # Linking changes the counterpart's kind (and may add a category);
        # remembered so reverting this import can put them back.
        previous = { "entry_id" => counterpart.entry.id, "kind" => counterpart.kind, "category_id" => counterpart.category_id }
        Transfer.transaction(requires_new: true) do
          Transfer::Matcher.new(transaction).match_with!(counterpart)
          row.update_columns(counterparty_restore: previous)
        end
      rescue Transfer::Matcher::Error => e
        DebugLogEntry.capture(
          category: "import",
          level: "warn",
          message: "PdfImport: could not link statement line to its counterpart (#{e.code})",
          source: "pdf_import",
          family: family,
          account: account,
          metadata: { import_id: id, source_row_number: row.source_row_number, counterparty_account_id: row.counterparty_account_id, error_code: e.code }
        )
      end
    end

    # Undoes each transfer publishing made and gives the counterpart back the
    # kind and category it had. A counterpart no longer linked to this
    # import's transaction (unlinked or relinked since) is left as it is now.
    def release_linked_records!
      lock_accounts!(entries.where.not(account_id: account_id).distinct.pluck(:account_id))
      AccountIdentifier.where(learned_by_import_id: id).delete_all
      keep_claimed_legs!

      own_transaction_ids = entries.where(entryable_type: "Transaction").pluck(:entryable_id).to_set
      return if own_transaction_ids.empty?

      rows.where("counterparty_restore <> '{}'::jsonb").find_each do |row|
        state = row.counterparty_restore
        counterpart = Entry.find_by(id: state["entry_id"], entryable_type: "Transaction")&.entryable
        transfer = counterpart&.transfer
        next if transfer.nil?
        next unless own_transaction_ids.include?(transfer.inflow_transaction_id) || own_transaction_ids.include?(transfer.outflow_transaction_id)

        transfer.destroy!
        category_id = family.categories.where(id: state["category_id"]).pick(:id)
        counterpart.reload.update!(kind: state["kind"], category_id: category_id)
      end
    end

    # The other side of a line, written into a manual account whose own
    # statement has not been imported yet. It stays this import's entry, not
    # yet reconciled, until that account's statement claims it as already
    # recorded. Skipped wherever it could duplicate or override something.
    def write_provisional_leg!(row, transaction)
      target = counterparty_target(row)
      return if target.nil? || !provisional_leg_allowed?(target, transaction.entry)

      Transfer.transaction(requires_new: true) do
        Transfer::Matcher.new(transaction).match_to_account!(target, entry_attributes: { import: self, import_locked: true })
        target.ensure_opening_anchor_precedes_entries
      end
    rescue Transfer::Matcher::Error => e
      DebugLogEntry.capture(
        category: "import",
        level: "warn",
        message: "PdfImport: could not write the other side of a statement line (#{e.code})",
        source: "pdf_import",
        family: family,
        account: account,
        metadata: { import_id: id, source_row_number: row.source_row_number, counterparty_account_id: target.id, error_code: e.code }
      )
    end

    def provisional_leg_allowed?(target, entry)
      target.provisional_leg_blocker_for(date: entry.date, amount: -entry.amount, currency: entry.currency).nil?
    end

    # A leg another statement has claimed (or the family reconciled by hand)
    # is that account's own record now: reverting or deleting this import
    # keeps it, detached from this import, still a transfer-kind line.
    def keep_claimed_legs!
      own_transaction_ids = entries.where(account_id: account_id, entryable_type: "Transaction").pluck(:entryable_id).to_set
      entries.where.not(account_id: account_id).where.not(reconciled_at: nil).where(entryable_type: "Transaction").find_each do |leg|
        transaction = leg.entryable
        kind = transaction.kind
        transfer = transaction.transfer
        # Only the transfer this import made; one the family linked since is theirs.
        if transfer && (own_transaction_ids.include?(transfer.inflow_transaction_id) || own_transaction_ids.include?(transfer.outflow_transaction_id))
          transfer.destroy!
        end
        # The statement that claimed it now owns it, so reverting that import
        # offers its line again instead of leaving an orphan nothing matches.
        # Only a published one: a pending import that owned an entry could
        # no longer change account, and discarding it would delete the line.
        claimer_id = PdfImport.where(account_statement_id: leg.reconciled_by_statement_id, account_id: leg.account_id, status: "complete").pick(:id) if leg.reconciled_by_statement_id
        leg.update_columns(import_id: claimer_id, updated_at: Time.current)
        transaction.reload.update!(kind: kind) if transaction.kind != kind
      end
    end

    # Accounts a revert or publish changes besides the import's own, locked in
    # a fixed order so concurrent publishes, reverts and row generation of the
    # family's statements never write or claim the same leg twice.
    def lock_accounts!(ids)
      Account.where(id: ([ account_id ] + ids).compact.uniq).order(:id).lock.pluck(:id)
    end

    # A reviewer who says which account a line is about teaches that account
    # the partial numbers and handles the line prints.
    def learn_identifiers!(rows)
      rows.each do |row|
        owner = case row.counterparty_class
        when "internal_tracked" then counterparty_target(row)
        when "internal_untracked" then row.counterparty_untracked_account_id && family.own_untracked_accounts.find_by(id: row.counterparty_untracked_account_id)
        end
        next if owner.nil?

        AccountIdentifier.learn_from_line!(
          owner, Transaction::CounterpartyParser.parse(row.counterparty_text),
          import: self, outgoing: row.signed_amount.positive?, exclude_values: own_identifier_values
        )
      end
    end

    # Values that identify the statement's own account: never learned for
    # the other side.
    def own_identifier_values
      @own_identifier_values ||= begin
        values = account.account_identifiers.pluck(:value)
        values << statement_identifier_last4 if statement_identifier_last4
        values += "#{account.name} #{account.institution_name}".scan(Import::CounterpartyClassifier::MASKED_LAST4).flatten
        values.map { |value| value.to_s.downcase }.to_set
      end
    end

    def counterpart_transaction_for(row, transaction)
      scope = Import::CounterpartyClassifier.mirror_scope(
        account_ids: [ row.counterparty_account_id ],
        amounts: [ -transaction.entry.amount ],
        currencies: [ transaction.entry.currency ],
        dates: [ transaction.entry.date ]
      )
      entry = (row.counterparty_entry_id && scope.find_by(id: row.counterparty_entry_id)) ||
        scope.order(Arel.sql(ActiveRecord::Base.sanitize_sql_array([ "ABS(entries.date - ?::date), entries.id", transaction.entry.date ]))).first
      entry&.entryable
    end

    # What the statement says about the account it is imported into, kept so
    # other statements' lines can be traced back to it. A statement moved to
    # another account takes its identifiers with it.
    def remember_statement_identifiers!
      return if account_statement.blank? || account.blank?

      AccountIdentifier.release_statement!(account_statement, keep_account_id: account.id)
      return unless account_statement.account_id == account.id

      AccountIdentifier.remember_from_statement!(
        account_statement,
        document_type: document_type,
        holder_name: extracted_data.is_a?(Hash) ? extracted_data["account_holder"] : nil,
        last4: statement_identifier_last4
      )
    end

    def partition_already_recorded(candidates)
      return [ candidates, [] ] if account.blank?

      adapter = Account::ProviderImportAdapter.new(account)
      recorded = recorded_matches(candidates, adapter, [])
      [ candidates.reject { |row| recorded.key?(row) }, candidates.filter_map { |row| recorded[row] } ]
    end

    # Which rows the account already holds, as { row => entry }. Exact matches
    # go first, row by row; only then may a provisional leg another statement
    # wrote here be claimed over the wider window a transfer between two banks
    # can take to post, by the row nearest to it in date. So a line that is
    # really that transfer never loses its leg to an unrelated one of the same
    # amount. claimed collects every entry matched.
    def recorded_matches(rows, adapter, claimed)
      matches = {}
      rows.each do |row|
        next unless (existing = already_recorded_entry(adapter, row, claimed))

        claimed << existing.id
        matches[row] = existing
      end

      remaining = rows.reject { |row| matches.key?(row) }
      leg_pairs(remaining, claimed).each do |row, leg|
        next if matches.key?(row) || claimed.include?(leg.id)

        claimed << leg.id
        matches[row] = leg
      end
      matches
    end

    # Every (row, provisional leg) pair close enough to be the same money,
    # nearest first. The rows are this statement's own lines, so a transfer
    # that leaves on 30 January and lands on 3 February is still claimed by
    # the February statement.
    def leg_pairs(rows, claimed)
      dated = rows.filter_map do |row|
        [ row, Date.iso8601(row.date_iso), row.signed_amount, row.currency ]
      rescue ArgumentError, TypeError
        nil
      end
      return [] if dated.empty?

      window = Account::ProvisionalLegs::PROVISIONAL_LEG_WINDOW
      dates = dated.map { |_, date| date }
      range = (dates.min - window)..(dates.max + window)

      legs = unclaimed_provisional_legs.where(date: range, amount: dated.map { |*, amount, _| amount }.uniq).where.not(id: claimed).to_a
      dated.flat_map do |row, date, amount, currency|
        legs.select { |leg| leg.amount == amount && leg.currency == currency && (leg.date - date).abs <= window }
          .map { |leg| [ (leg.date - date).abs, row, leg ] }
      end.sort_by { |distance, _, leg| [ distance, leg.id ] }.map { |_, row, leg| [ row, leg ] }
    end

    # Legs other statement imports wrote into this account and no statement
    # has claimed yet.
    def unclaimed_provisional_legs
      Entry.joins(:import)
        .where(account_id: account_id, entryable_type: "Transaction", reconciled_at: nil, parent_entry_id: nil)
        .where(imports: { type: "PdfImport" }).where.not(imports: { id: id }).where.not(imports: { account_id: account_id })
    end

    # Name is deliberately not part of the match: statement descriptions and
    # provider names for the same transaction rarely agree, and the adapter makes
    # the same choice for provider sync.
    def already_recorded_entry(adapter, row, claimed)
      adapter.find_duplicate_transaction(
        date: row.date_iso,
        amount: row.signed_amount,
        currency: row.currency,
        exclude_entry_ids: claimed,
        date_window: RECONCILIATION_DATE_WINDOW,
        include_provider_entries: true
      )
    rescue ArgumentError, TypeError => e # Date::Error subclasses ArgumentError
      # A row whose date or amount will not parse cannot be judged. Offer it for
      # import rather than dropping it silently -- the review step surfaces it.
      DebugLogEntry.capture(
        category: "import",
        level: "warn",
        message: "PdfImport: could not evaluate statement row for reconciliation (#{e.class})",
        source: "pdf_import",
        family: family,
        account: account,
        metadata: {
          import_id: id,
          account_statement_id: account_statement_id,
          source_row_number: row.source_row_number,
          raw_date: row.date,
          raw_amount: row.amount,
          error_class: e.class.name
        }
      )
      nil
    end

    def reconcile_entries!(entries, at: Time.current)
      return if entries.blank?

      ids = entries.map { _1.id.to_s }
      Entry.where(id: ids).update_all(
        reconciled_at: at,
        reconciled_by_statement_id: account_statement&.id,
        reconciled_by_import_id: id,
        updated_at: at
      )
      data = extracted_data.to_h
      recorded = Array(data[RECONCILED_IDS_KEY])
      data[RECONCILED_IDS_KEY] = (recorded + ids).uniq
      update_column(:extracted_data, data)
    end

    # Regeneration can empty the row set (everything now matches) or refill it
    # (the new account matches nothing). Status has to follow, using the same
    # rule ProcessPdfJob applies after initial processing -- otherwise a
    # fully-matched import sits at pending with no rows, which renders as the
    # processing screen forever and cannot be restarted.
    def refresh_status_after_regeneration!
      return if data_committed?
      return unless pending? || complete?

      target = importable_document? && rows_count > 0 ? "pending" : "complete"
      update!(status: target) unless status.to_s == target
    end

    # Releases the marks this import wrote on one account's entries. Another import on the same
    # statement may rely on a mark too: a mark another reading still depends on is handed to it, a
    # mark this import solely supported is cleared, and so are older statement-only marks from
    # before owner ids existed. A mark another import owns is never this import's to release, and
    # every write re-checks the owner, so a mark another import took meanwhile is left alone. A NULL
    # statement id matches nothing. The import's own list goes too: what still matches is recorded
    # again when the rows are.
    def release_reconciliations!(account_scope_id)
      return if account_scope_id.blank?

      update_column(:extracted_data, extracted_data.except(RECONCILED_IDS_KEY)) if extracted_data&.key?(RECONCILED_IDS_KEY)

      now = Time.current
      owned = Entry.where(account_id: account_scope_id, reconciled_by_import_id: id)
      survivors = surviving_owners_for(owned.pluck(:id), account_scope_id)
      survivors.each do |entry_id, owner_id|
        owned.where(id: entry_id).update_all(reconciled_by_import_id: owner_id, updated_at: now)
      end
      owned.where.not(id: survivors.keys)
           .update_all(reconciled_at: nil, reconciled_by_statement_id: nil, reconciled_by_import_id: nil, updated_at: now)
      return unless (statement_id = account_statement&.id)

      Entry.where(account_id: account_scope_id, reconciled_by_import_id: nil, reconciled_by_statement_id: statement_id)
           .update_all(reconciled_at: nil, reconciled_by_statement_id: nil, updated_at: now)
    end

    # Reverting a statement import unwinds its evidence as well as its rows. The
    # entries it created are already destroyed by the time this runs; the ones it
    # only matched keep marks this statement no longer backs. Releasing and then
    # regenerating re-judges every statement line against what the account
    # actually holds now, so the review screen offers exactly what is missing.
    def revert_derived_state!
      if bill_document?
        created_bills.destroy_all
        update_column(:extracted_data, extracted_data.except("created_bill_ids"))
      end
      restore_settled_purchases!
      release_reconciliations!(account_id)
      return unless has_extracted_transactions?

      generate_rows_from_extracted_data
      # A line that matched at publish time carried no row and so no mapping.
      # If it no longer matches it is a row again, and needs one.
      sync_mappings
    end

    # A refund this import published may have settled a purchase recorded
    # before it, excluding that purchase from reports. Its own entries are gone
    # by now, so the purchases were noted when the revert began.
    def restore_settled_purchases!
      return if @settled_purchase_ids.blank?

      Entry.where(id: @settled_purchase_ids, excluded: true).update_all(excluded: false, updated_at: Time.current)
    end

    def settled_purchase_ids
      key = PdfImport::CardCredits::EXTRA_KEY
      Transaction.where(id: entries.where(account_id: account_id, entryable_type: "Transaction").select(:entryable_id))
        .where("transactions.extra -> ? ->> 'settled' = 'true'", key)
        .pluck(Arel.sql(ActiveRecord::Base.sanitize_sql_array([ "transactions.extra -> ? ->> 'entry_id'", key ])))
    end

    # A statement whose every line still matches something -- a provider-synced
    # account, say -- reverts to zero rows. Returning that to pending renders the
    # processing screen with no way out, so an import with nothing left to offer
    # finishes as complete, the same way refresh_status_after_regeneration! ends
    # a fully reconciled import.
    def status_after_revert
      importable_document? && rows_count > 0 ? :pending : :complete
    end

    def format_date_for_import(date_str)
      return "" if date_str.blank?

      Date.parse(date_str).strftime(date_format)
    rescue ArgumentError
      date_str.to_s
    end

    def account_statement_matches_import
      return if account_statement.blank? || (account_statement.family_id == family_id && account_statement.pdf?)

      errors.add(:account_statement, :invalid)
    end

    def matched_account(candidates)
      return nil unless account_statement

      institutions = [ statement_institution, account_statement.institution_name_hint ].compact_blank.uniq
      (institutions.presence || [ nil ]).each do |institution|
        match = AccountStatement::AccountMatcher.best_match(
          family: family,
          accounts: candidates,
          institution_hint: institution,
          account_name_hint: account_statement.account_name_hint,
          account_last4_hint: statement_last4,
          currency: account_statement.statement_currency
        )
        return match.account if match
      end

      # The last four digits alone are below the matcher's threshold, but
      # among accounts of the statement's own type one showing them as its
      # number ("Visa ••1234"), at the statement's bank, is the account.
      return nil unless statement_last4

      by_last4 = candidates.visible.select do |candidate|
        "#{candidate.name} #{candidate.institution_name}".scan(MARKED_ACCOUNT_DIGITS).flatten.include?(statement_last4) &&
          same_institution?(candidate)
      end
      by_last4.one? ? by_last4.first : nil
    end

    # An account that shows a different number ("Altitude ••9999" for a
    # statement ending 1234) is not this statement's, however well the rest of
    # it matches. Only a number written as one counts: a year in a name
    # ("Visa 2024") says nothing. Nor is an account in another currency than the
    # document's: a multi-currency account has one number for all of them.
    def contradicts_statement?(candidate)
      return true if document_currency_code && document_currency_code != candidate.currency
      return false unless statement_last4

      numbers = "#{candidate.name} #{candidate.institution_name}".scan(MARKED_ACCOUNT_DIGITS).flatten
      numbers.any? && numbers.exclude?(statement_last4)
    end

    # Creating an account from this screen returns here, so the one account
    # of this type made since the upload is the statement's, provided it is
    # in the statement's currency and, when the statement names its bank,
    # names it too.
    def account_created_for_this_import(candidates)
      recent = candidates.visible.where(created_at: created_at..).to_a
      return nil unless recent.one?

      account = recent.first
      account.currency == statement_currency_code && same_institution?(account) ? account : nil
    end

    # Whether an account can be at the statement's bank: its name or
    # institution carries the bank's own word ("dbs" in "DBS Bank Ltd", "us" in
    # "U.S. Bank"), not just a shared place name. True when the statement
    # names no bank.
    def same_institution?(account)
      brand = institution_words(statement_institution).first
      brand.nil? || institution_words("#{account.name} #{account.institution_name}").include?(brand)
    end

    def institution_words(text)
      text.to_s.downcase.delete(".").scan(/[[:alnum:]]+/) - GENERIC_INSTITUTION_WORDS
    end

    def sync_statement_metadata_from_extracted_data(data)
      return unless statement_backed?

      start_date = data.dig("period", "start_date").presence
      end_date = data.dig("period", "end_date").presence
      opening_bal = data["opening_balance"]
      closing_bal = data["closing_balance"]
      bank_name = data["bank_name"].presence
      last4 = data["account_number"].presence&.to_s&.last(4)
      currency = data["currency"].presence || account_statement.sanitized_parser_output&.dig("extracted_currency").presence

      apply_statement_metadata_updates(
        start_date: start_date,
        end_date: end_date,
        opening_balance: opening_bal,
        closing_balance: closing_bal,
        institution_name: bank_name,
        account_last4: last4,
        currency: currency
      )
    end

    def sync_statement_metadata_from_process_result(result)
      return unless statement_backed?
      return unless result.respond_to?(:extracted_data) && result.extracted_data.is_a?(Hash)

      data = result.extracted_data.deep_stringify_keys
      start_date = data["statement_period_start"].presence
      end_date = data["statement_period_end"].presence
      opening_bal = data["opening_balance"]
      closing_bal = data["closing_balance"]
      institution = data["institution_name"].presence
      currency = data["currency"].presence || account_statement.sanitized_parser_output&.dig("extracted_currency").presence

      apply_statement_metadata_updates(
        start_date: start_date,
        end_date: end_date,
        opening_balance: opening_bal,
        closing_balance: closing_bal,
        institution_name: institution,
        account_last4: nil,
        currency: currency
      )
    end

    def apply_statement_metadata_updates(start_date:, end_date:, opening_balance:, closing_balance:, institution_name:, account_last4:, currency: nil)
      updates = {}
      currency = self.class.iso_currency(currency) || currency

      if currency.present?
        if account_statement.currency.blank? && account_statement.account_id.blank?
          updates[:currency] = currency.to_s.upcase
        end
        parser_output = (account_statement.sanitized_parser_output || {}).dup
        if parser_output["extracted_currency"] != currency.to_s.upcase
          parser_output["extracted_currency"] = currency.to_s.upcase
          updates[:sanitized_parser_output] = parser_output
        end
      end

      # Only sync balances when currency is compatible with the statement's currency,
      # as AccountStatement does for the balances it reads from the statement text.
      target_currency = updates[:currency] || account_statement.statement_currency
      currency_compatible = currency.blank? || target_currency.blank? || currency.to_s.casecmp?(target_currency)

      if currency_compatible
        # The statement text's own figure keeps its account-derived sign.
        updates[:opening_balance] = opening_balance if opening_balance.present? && !account_statement.detected_balance?(:opening_balance, opening_balance, currency: target_currency)
        updates[:closing_balance] = closing_balance if closing_balance.present? && !account_statement.detected_balance?(:closing_balance, closing_balance, currency: target_currency)
      else
        DebugLogEntry.capture(
          category: "import",
          level: "warn",
          message: "PdfImport: extracted balance currency '#{currency}' does not match statement currency '#{target_currency}'",
          source: "pdf_import",
          family: family,
          account: account,
          metadata: {
            import_id: id,
            account_statement_id: account_statement.id,
            extracted_currency: currency,
            statement_currency: target_currency
          }
        )
      end

      bounded_institution = institution_name.presence&.to_s&.strip&.first(200)&.presence
      updates[:institution_name_hint] = bounded_institution if bounded_institution && account_statement.institution_name_hint.blank?
      # The hint above is often a guess from the filename; the name read from
      # the document is kept apart so account suggestions can prefer it.
      if bounded_institution
        parser_output = (updates[:sanitized_parser_output] || account_statement.sanitized_parser_output || {}).dup
        if parser_output["extracted_institution"] != bounded_institution
          parser_output["extracted_institution"] = bounded_institution
          updates[:sanitized_parser_output] = parser_output
        end
      end
      updates[:account_last4_hint] = account_last4 if account_last4.present? && account_statement.account_last4_hint.blank?

      parsed_start = parse_statement_date(start_date)
      parsed_end = parse_statement_date(end_date)

      proposed_start = parsed_start || account_statement.period_start_on
      proposed_end = parsed_end || account_statement.period_end_on

      if proposed_start && proposed_end && proposed_start > proposed_end
        DebugLogEntry.capture(
          category: "import",
          level: "warn",
          message: "PdfImport: extracted statement period is inverted or conflicts with existing period",
          source: "pdf_import",
          family: family,
          account: account,
          metadata: {
            import_id: id,
            account_statement_id: account_statement.id,
            parsed_start: parsed_start&.iso8601,
            parsed_end: parsed_end&.iso8601,
            existing_start: account_statement.period_start_on&.iso8601,
            existing_end: account_statement.period_end_on&.iso8601
          }
        )
      else
        updates[:period_start_on] = parsed_start if parsed_start
        updates[:period_end_on] = parsed_end if parsed_end
      end

      return if updates.empty?

      # An AI balance the statement text doesn't give in the target currency
      # is the AI's from then on, even when it equals the stored balance, so
      # the statement keeps it rather than reading it again in a new currency.
      account_statement.assign_attributes(updates)
      account_statement.mark_balances_edited(updates.slice(:opening_balance, :closing_balance).keys)

      unless account_statement.save
        DebugLogEntry.capture(
          category: "import",
          level: "warn",
          message: "PdfImport: failed to sync statement metadata (#{account_statement.errors.full_messages.to_sentence})",
          source: "pdf_import",
          family: family,
          account: account,
          metadata: {
            import_id: id,
            account_statement_id: account_statement.id,
            updates: updates,
            errors: account_statement.errors.messages
          }
        )
      end
    end

    def statement_balance(key)
      value = extracted_data&.dig(key).presence || account_statement&.public_send(key)
      case value
      when Numeric then value.to_d
      when String then value.strip.match?(/\A-?[\d,]*\.?\d+\z/) ? value.delete(",").to_d : nil
      end
    end

    def parse_statement_date(date_str)
      return nil if date_str.blank?

      date = date_str.is_a?(Date) ? date_str : Date.parse(date_str.to_s)
      return date if Import.reasonable_date_range.cover?(date)

      DebugLogEntry.capture(
        category: "import",
        level: "warn",
        message: "PdfImport: statement date '#{date_str}' falls outside reasonable date range",
        source: "pdf_import",
        family: family,
        account: account,
        metadata: {
          import_id: id,
          account_statement_id: account_statement&.id,
          raw_date: date_str,
          parsed_date: date.iso8601
        }
      )
      nil
    rescue Date::Error, ArgumentError => e
      DebugLogEntry.capture(
        category: "import",
        level: "warn",
        message: "PdfImport: failed to parse statement date '#{date_str}' (#{e.message})",
        source: "pdf_import",
        family: family,
        account: account,
        metadata: {
          import_id: id,
          account_statement_id: account_statement&.id,
          raw_date: date_str
        }
      )
      nil
    end
end

# Where a reading is, for the processing page: the stage ProcessPdfJob is in, when each stage
# started and how long finished ones took, and an estimate of the time left.
#
# The estimate comes from this family's earlier readings: the median time each stage took, with
# extraction measured per page because it reads the statement page by page. A family with no
# earlier reading starts from DEFAULT_SECONDS.
#
# processing_progress:
#   { "stage" => "extracting", "page_count" => 4,
#     "stages" => { "queued" => { "started_at" => iso8601, "seconds" => 2.1 }, ..., "extracting" => { "started_at" => iso8601 } } }
module PdfImport::Progress
  extend ActiveSupport::Concern

  STAGES = %w[queued reading extracting matching categorizing].freeze
  DONE = "done".freeze
  # Seconds per stage with nothing to go by; extracting's is per page.
  DEFAULT_SECONDS = { "queued" => 5.0, "reading" => 20.0, "extracting" => 12.0, "matching" => 5.0, "categorizing" => 30.0 }.freeze
  PER_PAGE_STAGES = %w[extracting].freeze
  HISTORY_SIZE = 20

  class_methods do
    def fresh_progress(at: Time.current)
      { "stage" => "queued", "stages" => { "queued" => { "started_at" => at.iso8601(3) } } }
    end
  end

  # Moves the job's progress on to stage, closing the one before. Fenced like the job's other
  # writes, so a stale attempt can't overwrite a newer one's progress. update_columns leaves
  # updated_at alone: the stuck-import reaper reads it as the time the claim was taken.
  def advance_progress!(stage, reread_token: nil, page_count: nil, at: Time.current)
    raise ArgumentError, "unknown stage #{stage}" unless STAGES.include?(stage)

    with_claim(reread_token) do
      progress = closed_progress(at:)
      progress["stage"] = stage
      progress["page_count"] = page_count if page_count.to_i.positive?
      progress["stages"][stage] = { "started_at" => at.iso8601(3) }
      update_columns(processing_progress: progress)
      true
    end
  end

  # The progress to store with the final status: the running stage closed, nothing left.
  def finished_progress(at: Time.current)
    closed_progress(at:).merge("stage" => DONE)
  end

  def processing_stage
    processing_progress["stage"].presence || "queued"
  end

  # The stages this reading goes through. A document that turned out not to be a statement
  # stops after reading.
  def processing_stages
    return STAGES.first(2) if ai_processed? && !statement_with_transactions?

    categorizing_rows? ? STAGES : STAGES - %w[categorizing]
  end

  def stage_state(stage)
    return :done if processing_stage == DONE

    current = STAGES.index(processing_stage) || 0
    index = STAGES.index(stage)
    if index < current then :done
    elsif index == current then :current
    else :pending
    end
  end

  # Seconds a finished stage took, or the running one has taken so far.
  def stage_seconds(stage, now: Time.current)
    entry = stage_entry(stage)
    return if entry.nil?
    return entry["seconds"].to_f if entry["seconds"]

    started = parse_time(entry["started_at"])
    started && [ now - started, 0 ].max
  end

  def processing_started_at
    parse_time(stage_entry("queued")&.dig("started_at")) || updated_at
  end

  # Seconds still expected, never below zero. A stage running past its estimate counts as
  # nearly done rather than pushing the total negative.
  def remaining_seconds(now: Time.current)
    stages = processing_stages
    current = stages.index(processing_stage)
    return 0 if current.nil?

    running = expected_seconds(stages[current])
    left = [ running - stage_seconds(stages[current], now:).to_f, 0 ].max
    left + stages.drop(current + 1).sum { expected_seconds(_1) }
  end

  # The running stage has taken more than twice its estimate.
  def taking_longer_than_expected?(now: Time.current)
    stage = processing_stage
    return false unless processing_stages.include?(stage)

    stage_seconds(stage, now:).to_f > 2 * expected_seconds(stage)
  end

  # Elapsed over elapsed plus the estimate left, held below 100 while the job runs.
  def progress_percent(now: Time.current)
    elapsed = [ now - processing_started_at, 0 ].max
    remaining = remaining_seconds(now:)
    return 0 if (elapsed + remaining).zero?

    [ (100 * elapsed / (elapsed + remaining)).round, 95 ].min
  end

  def expected_seconds(stage)
    samples = progress_history.filter_map { |progress| sample_seconds(progress, stage) }
    base = samples.any? ? median(samples) : DEFAULT_SECONDS.fetch(stage)
    PER_PAGE_STAGES.include?(stage) ? base * [ processing_progress["page_count"].to_i, 1 ].max : base
  end

  private
    # Categorizing is a step only for a family whose AI categorization is on.
    def categorizing_rows?
      return @categorizing_rows if defined?(@categorizing_rows)

      @categorizing_rows = PdfImport::Categorization.enabled?(family)
    end

    def closed_progress(at:)
      progress = (processing_progress.presence || self.class.fresh_progress(at: processing_started_at)).deep_dup
      progress["stages"] ||= {}
      entry = progress["stages"][progress["stage"]]
      if entry && entry["seconds"].nil? && (started = parse_time(entry["started_at"]))
        entry["seconds"] = [ at - started, 0 ].max.round(1)
      end
      progress
    end

    def stage_entry(stage)
      processing_progress.dig("stages", stage)
    end

    # Earlier readings in this family that got as far as a result.
    def progress_history
      @progress_history ||= self.class.where(family_id:, status: %w[pending complete])
                                      .where.not(id:)
                                      .where("processing_progress ->> 'stage' = ?", DONE)
                                      .order(updated_at: :desc)
                                      .limit(HISTORY_SIZE)
                                      .pluck(:processing_progress)
    end

    def sample_seconds(progress, stage)
      seconds = progress.dig("stages", stage, "seconds")
      return if seconds.nil?
      return seconds.to_f unless PER_PAGE_STAGES.include?(stage)

      pages = progress["page_count"].to_i
      seconds.to_f / pages if pages.positive?
    end

    def median(values)
      sorted = values.sort
      mid = sorted.size / 2
      sorted.size.odd? ? sorted[mid] : (sorted[mid - 1] + sorted[mid]) / 2.0
    end

    def parse_time(value)
      Time.zone.parse(value.to_s) if value.present?
    rescue ArgumentError
      nil
    end
end

require "test_helper"

class PdfImport::ProgressTest < ActiveSupport::TestCase
  setup do
    @import = imports(:pdf)
    @now = Time.zone.parse("2026-12-06 12:00:00")
    @import.update!(status: :importing, claim: "read", processing_progress: PdfImport.fresh_progress(at: @now))
  end

  test "advancing closes the previous stage and records the page count" do
    @import.advance_progress!("reading", page_count: 4, at: @now + 3.seconds)
    @import.advance_progress!("extracting", at: @now + 23.seconds)

    @import.reload
    assert_equal "extracting", @import.processing_stage
    assert_equal 4, @import.processing_progress["page_count"]
    assert_equal 3.0, @import.stage_seconds("queued")
    assert_equal 20.0, @import.stage_seconds("reading")
    assert_equal 7.0, @import.stage_seconds("extracting", now: @now + 30.seconds)
    assert_equal %i[done done current pending], PdfImport::Progress::STAGES.map { @import.stage_state(_1) }
  end

  test "advancing leaves updated_at alone, so the stuck-import reaper still sees when the claim was taken" do
    @import.update_columns(updated_at: 1.hour.ago)

    assert_no_changes -> { @import.reload.updated_at } do
      @import.advance_progress!("reading")
    end
  end

  test "a stale attempt cannot move another attempt's progress" do
    @import.update!(reread_token: "current")

    assert_not @import.advance_progress!("reading", reread_token: "stale")
    assert_equal "queued", @import.reload.processing_stage
  end

  test "the estimate starts from defaults, with extraction scaled by pages" do
    @import.advance_progress!("reading", page_count: 3, at: @now)
    defaults = PdfImport::Progress::DEFAULT_SECONDS

    expected = defaults["reading"] + defaults["extracting"] * 3 + defaults["matching"]
    assert_in_delta expected, @import.remaining_seconds(now: @now), 0.01
    assert_in_delta expected - 5, @import.remaining_seconds(now: @now + 5.seconds), 0.01
  end

  test "the estimate follows this family's earlier readings, per page for extraction" do
    [ [ 10, 2, 40 ], [ 30, 4, 40 ], [ 20, 1, 4 ] ].each do |reading, pages, extracting|
      past_reading(reading:, pages:, extracting:)
    end
    @import.advance_progress!("extracting", page_count: 5, at: @now)

    # Extraction took 20s, 10s and 4s a page: a median of 10s a page, so 50s for five pages.
    assert_in_delta 50.0, @import.expected_seconds("extracting"), 0.01
    assert_in_delta 20.0, @import.expected_seconds("reading"), 0.01
    assert_in_delta 50.0 + 2.0, @import.remaining_seconds(now: @now), 0.01
  end

  test "another family's readings don't inform the estimate" do
    past_reading(reading: 300, pages: 1, extracting: 300, family: families(:empty))

    assert_equal PdfImport::Progress::DEFAULT_SECONDS["reading"], @import.expected_seconds("reading")
  end

  test "a stage running past twice its estimate is reported as slow and counts as nearly done" do
    @import.advance_progress!("reading", at: @now)
    late = @now + (PdfImport::Progress::DEFAULT_SECONDS["reading"] * 2 + 1).seconds

    assert @import.taking_longer_than_expected?(now: late)
    assert_operator @import.progress_percent(now: late), :<=, 95
    assert_in_delta PdfImport::Progress::DEFAULT_SECONDS.values_at("extracting", "matching").sum,
                    @import.remaining_seconds(now: late), 0.01
  end

  test "a document that isn't a statement stops after reading" do
    @import.update!(document_type: "financial_document")

    assert_equal %w[queued reading], @import.processing_stages
  end

  test "finished progress closes the running stage" do
    @import.advance_progress!("matching", at: @now)

    progress = @import.reload.finished_progress(at: @now + 4.seconds)

    assert_equal PdfImport::Progress::DONE, progress["stage"]
    assert_equal 4.0, progress.dig("stages", "matching", "seconds")
  end

  private
    def past_reading(reading:, pages:, extracting:, family: @import.family)
      family.imports.create!(
        type: "PdfImport", status: :pending,
        processing_progress: {
          "stage" => "done", "page_count" => pages,
          "stages" => { "queued" => { "seconds" => 1 }, "reading" => { "seconds" => reading },
                        "extracting" => { "seconds" => extracting }, "matching" => { "seconds" => 2 } }
        }
      )
    end
end

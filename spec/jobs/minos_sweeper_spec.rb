# frozen_string_literal: true

# Discourse tier: needs the plugin harness (`bin/rspec plugins/minos-moderation/spec`).
# The five-minute sweep: timeouts, lost retries, lost verdict jobs, old entries.
RSpec.describe Jobs::MinosSweeper do
  fab!(:reviewable) { Fabricate(:reviewable_queued_post) }

  let(:now) { Time.now.to_i }
  let(:timeout) { SiteSetting.minos_timeout_minutes * 60 }

  before { SiteSetting.minos_enabled = true }

  def store(entry)
    MinosModeration::Store.set(reviewable.id, entry)
  end

  def entry
    MinosModeration::Store.get(reviewable.id)
  end

  def sweep
    described_class.new.execute({})
  end

  it "is scheduled every five minutes" do
    expect(described_class.every).to eq(5.minutes)
  end

  describe "a post without a verdict after the timeout" do
    before do
      store("status" => "submitted", "queued_at" => now, "submitted_at" => now - timeout - 1)
    end

    it "is left to the moderators under fail-closed" do
      sweep
      expect(reviewable.reload).to be_pending
      expect(entry).to include("status" => "done", "reason" => "timeout")
    end

    it "is published under fail-open" do
      SiteSetting.minos_failure_mode = "fail-open"
      sweep
      expect(reviewable.reload).to be_approved
      expect(entry["status"]).to eq("auto_published")
    end

    it "stays with the moderators under fail-open when Discourse held it itself" do
      SiteSetting.minos_failure_mode = "fail-open"
      store(entry.merge("core_hold" => "watched_word"))
      sweep
      expect(reviewable.reload).to be_pending
      expect(entry).to include("status" => "done", "reason" => "core_hold")
    end
  end

  it "waits twenty minutes even when a lower timeout was stored before the minimum" do
    # Discourse checks `min` only when a value is written, so a 16 saved earlier stays.
    allow(SiteSetting).to receive(:minos_timeout_minutes).and_return(16)
    store("status" => "submitted", "queued_at" => now, "submitted_at" => now - (16 * 60) - 1)
    sweep
    expect(entry["status"]).to eq("submitted")

    store("status" => "submitted", "queued_at" => now, "submitted_at" => now - (20 * 60) - 1)
    sweep
    expect(entry).to include("status" => "done", "reason" => "timeout")
  end

  it "waits for a post still within the timeout" do
    store("status" => "submitted", "queued_at" => now, "submitted_at" => now - 60)
    sweep
    expect(entry["status"]).to eq("submitted")
  end

  it "resubmits a due retry whose job was lost" do
    store("status" => "queued", "queued_at" => now - 120, "retry_at" => now - 1)
    expect_enqueued_with(job: :minos_submit, args: { reviewable_id: reviewable.id }) { sweep }
  end

  it "resubmits a send that died half-way" do
    store("status" => "sending", "queued_at" => now - 300, "sending_at" => now - 200)
    expect_enqueued_with(job: :minos_submit, args: { reviewable_id: reviewable.id }) { sweep }
  end

  it "applies again a verdict whose job was lost" do
    verdict = { "status" => "nieocenione" }
    store("status" => "received", "received_at" => now - 300, "verdict" => verdict)
    expect_enqueued_with(job: :minos_apply_verdict, args: { reviewable_id: reviewable.id }) do
      sweep
    end
  end

  it "gives up on a verdict it could not apply for a day, and leaves the post" do
    verdict = { "status" => "ocenione", "kwalifikacja" => "bezpieczne" }
    store("status" => "received", "received_at" => now - (24 * 3600) - 1, "verdict" => verdict)
    expect_not_enqueued_with(job: :minos_apply_verdict) { sweep }
    expect(reviewable.reload).to be_pending
    expect(entry).to include("status" => "done", "reason" => "apply_stuck")
  end

  describe "a finished entry whose support signal waits (support_due)" do
    let(:support) do
      { "status" => "ocenione", "kwalifikacja" => "zablokowane", "wsparcie" => true }
    end

    def finished(due_at)
      store(
        "status" => "done",
        "outcome" => "leave",
        "reason" => "timeout",
        "handled_at" => now - 3600,
        "received_at" => due_at,
        "support_due" => due_at,
        "verdict" => support,
      )
    end

    it "raises the signal again when its job was lost" do
      finished(now - 300)
      expect_enqueued_with(job: :minos_apply_verdict, args: { reviewable_id: reviewable.id }) do
        sweep
      end
    end

    it "gives the signal up after a day, with a warning in the log, and stops trying" do
      finished(now - (24 * 3600) - 1)
      allow(Rails.logger).to receive(:warn).and_call_original
      expect_not_enqueued_with(job: :minos_apply_verdict) { sweep }
      expect(Rails.logger).to have_received(:warn).with(a_string_including("given up"))
      expect(entry).not_to have_key("support_due")
      expect(entry["support_given_up_at"]).to be_a(Integer)
      expect(entry).to include("status" => "done", "verdict" => support)
      expect_not_enqueued_with(job: :minos_apply_verdict) { sweep }
    end
  end

  it "forgets a finished entry after thirty days, and keeps a recent one" do
    store("status" => "done", "handled_at" => now - (31 * 24 * 3600))
    sweep
    expect(entry).to be_nil

    store("status" => "done", "handled_at" => now - 3600)
    sweep
    expect(entry).to be_present
  end

  # Shared plugin rule F6. `Store.each_entry` goes by the rows' primary key, so the order in
  # which the entries are written is the order of the pass; the guard below checks it.
  describe "with an entry whose handling fails" do
    let(:secret) { "sekret-testowy-przemiatacza" }
    let(:key) { "wgb2b_klucz_testowy_0000000000000000" }
    let(:message) { "tekst wyjątku, który może cytować post" }
    let(:late) do
      { "status" => "submitted", "queued_at" => now, "submitted_at" => now - timeout - 1 }
    end

    before do
      SiteSetting.minos_api_key = key
      SiteSetting.minos_webhook_secret = secret
    end

    # @return [Array<Integer>] the ids of a post past its time-out, a due retry and an old
    #   finished entry, written in this order.
    def healthy
      timed_out, due, old = Array.new(3) { Fabricate(:reviewable_queued_post).id }
      MinosModeration::Store.set(timed_out, late)
      MinosModeration::Store.set(due, "status" => "queued", "queued_at" => now, "retry_at" => now - 1)
      MinosModeration::Store.set(old, "status" => "done", "handled_at" => now - (31 * 24 * 3600))
      [timed_out, due, old]
    end

    { "before" => true, "after" => false }.each do |place, first|
      it "still handles every other entry, the broken one #{place} them, and logs one line" do
        store(late) if first
        timed_out, due, old = healthy
        store(late) unless first

        visited = []
        allow(MinosModeration::Decision).to receive(:for_entry).and_wrap_original do |original, held, **named|
          visited << held
          original.call(held, **named)
        end
        broken = 0
        allow(MinosModeration::VerdictApplier).to receive(:new).and_wrap_original do |original, id|
          original.call(id).tap do |applier|
            next if id != reviewable.id

            allow(applier).to receive(:apply_failure) do
              broken += 1
              raise ArgumentError, message
            end
          end
        end
        logged = []
        allow(Rails.logger).to receive(:warn) { |line| logged << line.to_s }

        expect_enqueued_with(job: :minos_submit, args: { reviewable_id: due }) { sweep }

        # The broken entry was reached, at the end of the pass this example is about.
        expect(broken).to eq(1)
        expect(visited.size).to eq(4)
        expect(visited[first ? 0 : -1]).to eq(late)

        expect(MinosModeration::Store.get(timed_out)).to include("status" => "done", "reason" => "timeout")
        expect(MinosModeration::Store.get(old)).to be_nil
        expect(entry).to eq(late)

        lines = logged.grep(/sweeping reviewable/)
        expect(lines.size).to eq(1)
        expect(lines.first).to include("reviewable #{reviewable.id} ", "ArgumentError")
        [message, key, secret, reviewable.payload["raw"]].each do |value|
          expect(logged.join("\n")).not_to include(value)
        end
      end
    end

    it "still deletes what is due while the plugin is disabled (A8)" do
      SiteSetting.minos_enabled = false
      store("status" => "done", "handled_at" => now - (31 * 24 * 3600))
      _timed_out, _due, old = healthy
      allow(MinosModeration::Store).to receive(:remove).and_wrap_original do |original, id|
        raise ArgumentError, message if id == reviewable.id

        original.call(id)
      end
      sweep
      expect(MinosModeration::Store.get(old)).to be_nil
      expect(entry).to be_present
    end
  end

  it "gives an entry it does not understand the failure mode" do
    store("status" => "nieznany")
    sweep
    expect(entry).to include("status" => "done", "reason" => "timeout")
  end

  it "does nothing while the plugin is disabled" do
    SiteSetting.minos_enabled = false
    store("status" => "submitted", "queued_at" => now, "submitted_at" => now - timeout - 1)
    sweep
    expect(entry["status"]).to eq("submitted")
  end

  # Shared plugin rule A8 holds whatever the switch: the README and the privacy notices
  # promise 30 days, and at most a day for the gateway's masked text.
  describe "while the plugin is disabled, its own retention" do
    before { SiteSetting.minos_enabled = false }

    it "forgets a finished entry after thirty days" do
      store("status" => "done", "handled_at" => now - (31 * 24 * 3600))
      sweep
      expect(entry).to be_nil
    end

    it "drops the masked text of a verdict that waited over a day, and applies nothing" do
      masked = {
        "id" => "discourse:#{reviewable.id}",
        "status" => "ocenione",
        "kwalifikacja" => "ocenzurowane",
        "kategorie" => [],
        "ocenzurowany" => "#{MinosModeration::Text::MASK * 5} tekst",
      }
      store("status" => "received", "received_at" => now - (24 * 3600) - 1, "verdict" => masked)
      expect_not_enqueued_with(job: :minos_apply_verdict) { sweep }
      expect(entry["status"]).to eq("received")
      expect(entry["verdict"]).to include("kwalifikacja" => "ocenzurowane")
      expect(entry["verdict"]).not_to have_key("ocenzurowany")
      expect(reviewable.reload).to be_pending
    end

    it "keeps a verdict's masked text for its first day" do
      masked = { "status" => "ocenione", "kwalifikacja" => "ocenzurowane", "ocenzurowany" => "x" }
      store("status" => "received", "received_at" => now - 3600, "verdict" => masked)
      sweep
      expect(entry["verdict"]).to have_key("ocenzurowany")
    end
  end
end

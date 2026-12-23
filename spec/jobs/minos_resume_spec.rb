# frozen_string_literal: true

# Discourse tier: needs the plugin harness (`bin/rspec plugins/minos-moderation/spec`).
# Switching the plugin on again (shared plugin rule F9): what waited is sent again with a
# fresh time-out, and is never given the failure mode for the time the plugin was off.
# Written through the switch itself and the jobs' public entries. No real post: the
# fabricated queued posts carry invented text, and the gateway is stubbed.
RSpec.describe Jobs::MinosResume do
  fab!(:reviewable) { Fabricate(:reviewable_queued_post) }

  let(:key) { "wgb2b_klucz_testowy_0000000000000000" }
  let(:endpoint) { "https://gateway.wergiliusz.app/api/v1/b2b/oceny" }
  let(:start) { Time.utc(2026, 12, 1, 12, 0) }
  let(:timeout) { SiteSetting.minos_timeout_minutes * 60 }
  let(:digest) { MinosModeration::Text.for_submission(reviewable.payload["raw"])[:digest] }

  before do
    freeze_time(start)
    SiteSetting.minos_enabled = true
    SiteSetting.minos_api_key = key
    SiteSetting.minos_webhook_secret = "sekret-testowy"
  end

  def entry(id = reviewable.id)
    MinosModeration::Store.get(id)
  end

  def store(fields, id = reviewable.id)
    MinosModeration::Store.set(id, fields)
  end

  # A post sent once, whose verdict never came.
  def submitted(at = Time.now.to_i - 60)
    {
      "status" => "submitted",
      "queued_at" => at,
      "submitted_at" => at,
      "attempts" => 1,
      "attempt" => 1,
      "text_digest" => digest,
      "digests" => { "1" => digest },
    }
  end

  def off_and_on(after: 3.hours)
    SiteSetting.minos_enabled = false
    freeze_time(Time.now + after)
    SiteSetting.minos_enabled = true
  end

  def sweep
    Jobs::MinosSweeper.new.execute({})
  end

  def resume
    described_class.new.execute({})
  end

  def submit(id = reviewable.id)
    Jobs::MinosSubmit.new.execute(reviewable_id: id)
  end

  def accept_posts
    ids = []
    stub_request(:post, endpoint).to_return do |request|
      ids.concat(JSON.parse(request.body)["elementy"].map { |item| item["id"] })
      { status: 202, body: { "przyjete" => [ids.last] }.to_json }
    end
    ids
  end

  %w[fail-open fail-closed].each do |mode|
    it "sends a post past its time-out again as the next attempt, and decides nothing (#{mode})" do
      SiteSetting.minos_failure_mode = mode
      ids = accept_posts
      store(submitted)
      off_and_on

      # The sweeper comes first, before the switch's own job: it must not see a time-out.
      expect_enqueued_with(job: :minos_submit, args: { reviewable_id: reviewable.id }) { sweep }
      expect(reviewable.reload).to be_pending
      expect(entry).to include("status" => "queued", "queued_at" => Time.now.to_i)

      submit
      submit
      sweep
      expect(ids).to eq(["discourse:#{reviewable.id}.2"])
      expect(entry).to include("status" => "submitted", "submitted_at" => Time.now.to_i)
      expect(reviewable.reload).to be_pending

      # The failure mode comes only after a time-out of its own.
      freeze_time(Time.now + timeout + 1)
      sweep
      expect(entry["reason"]).to eq("timeout")
    end
  end

  %w[queued sending].each do |status|
    it "starts a #{status} entry again too" do
      at = Time.now.to_i - 30
      store("status" => status, "queued_at" => at, "retry_at" => at, "sending_at" => at, "attempts" => 1)
      off_and_on
      resume
      expect(entry).to include("status" => "queued", "retry_at" => Time.now.to_i, "attempts" => 1)
      expect(entry).not_to have_key("sending_at")
    end
  end

  it "is enqueued by the switch, and only when something waited" do
    expect_not_enqueued_with(job: :minos_resume) { SiteSetting.minos_enabled = true }
    store(submitted)
    expect_enqueued_with(job: :minos_resume) { off_and_on }
  end

  it "takes everything stored until now when the switch-off was not heard" do
    store(submitted)
    SiteSetting.minos_enabled = false
    PluginStore.remove(MinosModeration::PLUGIN_NAME, "switched_off")
    freeze_time(Time.now + 3.hours)
    expect_enqueued_with(job: :minos_resume) { SiteSetting.minos_enabled = true }
    sweep
    expect(entry).to include("status" => "queued", "queued_at" => Time.now.to_i)
  end

  it "restarts nothing for another setting, or while nothing was switched" do
    waiting = submitted
    store(waiting)
    expect_not_enqueued_with(job: :minos_resume) do
      SiteSetting.minos_failure_mode = "fail-open"
      SiteSetting.minos_webhook_secret = "inny-sekret"
      SiteSetting.minos_enabled = true
    end
    resume
    expect(entry).to eq(waiting)
  end

  it "keeps a verdict for an earlier attempt of the same text valid" do
    accept_posts
    store(submitted)
    off_and_on
    submit
    verdict = {
      "id" => "discourse:#{reviewable.id}.1",
      "status" => "ocenione",
      "kwalifikacja" => "bezpieczne",
      "kategorie" => [],
      "wsparcie" => false,
    }
    expect(MinosModeration::Receiver.accept(verdict)).to eq(:accepted)
  end

  it "does not send a post a moderator decided while the plugin was off" do
    ids = accept_posts
    store(submitted)
    SiteSetting.minos_enabled = false
    reviewable.perform(Discourse.system_user, :reject_post)
    freeze_time(Time.now + 3.hours)
    SiteSetting.minos_enabled = true
    resume
    submit
    sweep
    expect(ids).to be_empty
    expect(entry).to include("status" => "done", "outcome" => "resolved_elsewhere")
  end

  it "leaves finished entries, and posts the failure mode published, as they are" do
    [
      { "status" => "done", "outcome" => "leave", "reason" => "timeout" },
      { "status" => "auto_published", "reason" => "timeout", "auto_published" => true },
    ].each do |finished|
      stored = finished.merge("queued_at" => Time.now.to_i - 60, "handled_at" => Time.now.to_i)
      store(stored)
      off_and_on(after: 1.hour)
      resume
      expect(entry).to eq(stored)
    end
  end

  it "applies a verdict received before the switch-off, with a fresh day to do it" do
    verdict = { "status" => "ocenione", "kwalifikacja" => "bezpieczne", "kategorie" => [] }
    store(submitted.merge("status" => "received", "received_at" => Time.now.to_i, "verdict" => verdict))
    off_and_on(after: 2.days)
    expect_enqueued_with(job: :minos_apply_verdict, args: { reviewable_id: reviewable.id }) { sweep }
    Jobs::MinosApplyVerdict.new.execute(reviewable_id: reviewable.id)
    expect(reviewable.reload).to be_approved
  end

  it "never keeps the gateway's masked text longer than a day for it (A8)" do
    masked = { "status" => "ocenione", "kwalifikacja" => "ocenzurowane", "ocenzurowany" => "█" }
    store(submitted.merge("status" => "received", "received_at" => Time.now.to_i, "verdict" => masked))
    off_and_on(after: 23.hours)
    sweep
    expect(entry["verdict"]).to have_key("ocenzurowany")
    freeze_time(Time.now + 2.hours)
    sweep
    expect(entry["status"]).to eq("received")
    expect(entry["verdict"]).not_to have_key("ocenzurowany")
  end

  it "still raises a support signal that waited while the plugin was off (A7)" do
    due = Time.now.to_i
    store(
      "status" => "done",
      "outcome" => "leave",
      "reason" => "timeout",
      "handled_at" => due,
      "support_due" => due,
      "verdict" => { "status" => "ocenione", "kwalifikacja" => "bezpieczne", "wsparcie" => true },
    )
    off_and_on(after: 2.days)
    expect_enqueued_with(job: :minos_apply_verdict, args: { reviewable_id: reviewable.id }) { sweep }
    expect(entry).to have_key("support_due")
  end

  it "spreads a long queue, each post with a time-out from its own turn" do
    stub_const(MinosModeration::Resume, :BATCH, 1) do
      others = Array.new(2) { Fabricate(:reviewable_queued_post) }
      everyone = [reviewable, *others].map(&:id)
      everyone.each { |id| store(submitted, id) }
      off_and_on
      resume
      turns = everyone.map { |id| entry(id)["queued_at"] - Time.now.to_i }
      expect(turns).to contain_exactly(0, 60, 120)

      # A job of the first turn does not take a post of a later one.
      ids = accept_posts
      everyone.each { |id| submit(id) }
      expect(ids.size).to eq(1)
    end
  end

  it "takes a post again when the plugin is switched off again before its turn" do
    stub_const(MinosModeration::Resume, :BATCH, 1) do
      other = Fabricate(:reviewable_queued_post)
      ids = [reviewable.id, other.id]
      ids.each { |id| store(submitted, id) }
      off_and_on
      resume
      freeze_time(Time.now + 30)
      # Off before the second turn, and for longer than its time-out.
      off_and_on
      sweep
      ids.each do |id|
        expect(entry(id)["status"]).to eq("queued")
        expect(entry(id)["queued_at"]).to be >= Time.now.to_i
      end
    end
  end

  it "stops when the plugin is switched off again meanwhile, and restarts the rest next time" do
    other = Fabricate(:reviewable_queued_post)
    [reviewable.id, other.id].each { |id| store(submitted, id) }
    off_and_on
    # Switched off "in another process", after the first entry was restarted.
    restarts = 0
    allow(MinosModeration::Decision).to receive(:resumed).and_wrap_original do |original, *args, **named|
      restarts += 1
      result = original.call(*args, **named)
      if restarts == 1
        SiteSetting.provider.save(:minos_enabled, "f", SiteSetting.types[:bool])
        MinosModeration::Store.record_switched_off(Time.now.to_i + 1)
      end
      result
    end
    resume
    expect(restarts).to eq(1)

    SiteSetting.provider.save(:minos_enabled, "t", SiteSetting.types[:bool])
    freeze_time(Time.now + 2.hours)
    sweep
    expect([reviewable.id, other.id].map { |id| entry(id)["queued_at"] }).to all(eq(Time.now.to_i))
  end

  it "restarts a post in its own submission, before its old time-out can decide it" do
    # The gateway's pause ends after the post's old time-out (F5c), not after its new one.
    SiteSetting.minos_failure_mode = "fail-open"
    store(submitted.merge("status" => "queued", "retry_at" => Time.now.to_i))
    SiteSetting.minos_enabled = false
    freeze_time(Time.now + 15.minutes)
    MinosModeration::Store.record_pause(until_at: Time.now.to_i + 600, gateway: true, http: 429, code: "x")
    SiteSetting.minos_enabled = true
    submit
    expect(reviewable.reload).to be_pending
    expect(entry).to include("status" => "queued", "retry_at" => Time.now.to_i + 600)
  end

  it "forgets the old key's limit when the key is replaced while the plugin is off" do
    SiteSetting.minos_failure_mode = "fail-open"
    ids = accept_posts
    store(submitted)
    SiteSetting.minos_enabled = false
    MinosModeration::Store.record_pause(until_at: Time.now.to_i + 36_000, gateway: true, http: 429, code: "x")
    SiteSetting.minos_api_key = "wgb2b_klucz_inny_000000000000000000"
    freeze_time(Time.now + 2.hours)
    SiteSetting.minos_enabled = true
    submit
    expect(ids).to eq(["discourse:#{reviewable.id}.2"])
  end

  it "notes a switch-off nobody told it about, from the sweeper" do
    store(submitted)
    SiteSetting.provider.save(:minos_enabled, "f", SiteSetting.types[:bool])
    sweep
    expect(entry["status"]).to eq("submitted")

    freeze_time(Time.now + 3.hours)
    SiteSetting.provider.save(:minos_enabled, "t", SiteSetting.types[:bool])
    sweep
    expect(entry).to include("status" => "queued", "queued_at" => Time.now.to_i)
  end

  it "leaves an entry whose restart failed alone, and tries it again (F6)" do
    SiteSetting.minos_failure_mode = "fail-open"
    healthy = Fabricate(:reviewable_queued_post)
    [reviewable.id, healthy.id].each { |id| store(submitted, id) }
    off_and_on
    broken = true
    allow(MinosModeration::Store).to receive(:update).and_wrap_original do |original, id, &block|
      raise "tekst wyjątku" if broken && id == reviewable.id

      original.call(id, &block)
    end
    logged = []
    allow(Rails.logger).to receive(:warn) { |line| logged << line }

    sweep
    expect(entry(healthy.id)["status"]).to eq("queued")
    expect(reviewable.reload).to be_pending
    expect(entry["status"]).to eq("submitted")
    expect(logged.grep(/resuming reviewable #{reviewable.id} failed \(RuntimeError\)/).size).to eq(1)
    expect(logged.join).not_to include("tekst wyjątku")

    broken = false
    sweep
    expect(entry["status"]).to eq("queued")
    expect(MinosModeration::Store.switched_off).to be_nil
  end

  it "sends a post once for a switch off and on within one second, another one failing" do
    ids = accept_posts
    healthy = Fabricate(:reviewable_queued_post)
    [reviewable.id, healthy.id].each { |id| store(submitted, id) }
    allow(MinosModeration::Store).to receive(:update).and_wrap_original do |original, id, &block|
      raise "awaria" if id == reviewable.id

      original.call(id, &block)
    end
    off_and_on(after: 0)
    3.times do
      sweep
      submit(healthy.id)
    end
    expect(ids).to eq(["discourse:#{healthy.id}.2"])
    expect(MinosModeration::Store.switched_off).not_to be_nil
  end

  # The switch turned off "in another process": this one's cache still says on.
  def off_elsewhere
    SiteSetting.provider.save(:minos_enabled, "f", SiteSetting.types[:bool])
  end

  it "keeps a switch-off that comes while the pass ends, for the next time" do
    store(submitted)
    off_and_on(after: 0)
    allow(MinosModeration::Decision).to receive(:resumed).and_wrap_original do |original, *args, **named|
      result = original.call(*args, **named)
      off_elsewhere
      # In the same second as the switch-off the pass is about.
      MinosModeration::Store.record_switched_off(Time.now.to_i)
      result
    end
    resume
    expect(MinosModeration::Store.switched_off).not_to be_nil

    SiteSetting.provider.save(:minos_enabled, "t", SiteSetting.types[:bool])
    freeze_time(Time.now + 3.hours)
    sweep
    expect(entry).to include("status" => "queued", "queued_at" => Time.now.to_i)
    expect(reviewable.reload).to be_pending
  end

  it "applies no time-out when the plugin is switched off while the sweep resumes (F3)" do
    SiteSetting.minos_failure_mode = "fail-open"
    late = submitted(Time.now.to_i - timeout - 60)
    store(late)
    allow(MinosModeration::Resume).to receive(:run).and_wrap_original do |original, *args|
      original.call(*args).tap { off_elsewhere }
    end
    sweep
    expect(entry).to eq(late)
    expect(reviewable.reload).to be_pending
  end

  it "sends and applies nothing when the plugin was switched off in another process (F3)" do
    ids = accept_posts
    waiting = submitted.merge("status" => "queued", "retry_at" => Time.now.to_i)
    store(waiting)
    off_elsewhere
    submit
    expect(ids).to be_empty
    expect(entry).to eq(waiting)

    verdict = { "status" => "ocenione", "kwalifikacja" => "bezpieczne", "kategorie" => [] }
    received = submitted.merge("status" => "received", "received_at" => Time.now.to_i, "verdict" => verdict)
    store(received)
    Jobs::MinosApplyVerdict.new.execute(reviewable_id: reviewable.id)
    expect(SiteSetting.minos_enabled).to eq(true)
    expect(entry).to eq(received)
    expect(reviewable.reload).to be_pending
  end

  it "gives the later posts of a long queue the failure mode when the gateway refuses for longer (F5c)" do
    stub_const(MinosModeration::Resume, :BATCH, 1) do
      later = Fabricate(:reviewable_queued_post)
      [reviewable.id, later.id].each { |id| store(submitted, id) }
      off_and_on
      resume
      MinosModeration::Store.record_pause(until_at: Time.now.to_i + (3 * timeout), gateway: true, http: 429, code: "x")
      freeze_time(Time.now + 60)
      submit(later.id)
      expect(entry(later.id)["status"]).to eq("done")
      expect(later.reload).to be_pending
    end
  end

  it "never breaks the administrator's change of the switch" do
    store(submitted)
    allow(MinosModeration::Store).to receive(:record_switched_off).and_raise(StandardError)
    expect { SiteSetting.minos_enabled = false }.not_to raise_error
    expect(SiteSetting.minos_enabled).to eq(false)
  end
end

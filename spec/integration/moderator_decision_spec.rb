# frozen_string_literal: true

# Discourse tier: needs the plugin harness (`bin/rspec plugins/minos-moderation/spec`).
# A moderator's decision against a verdict becomes one queued report (shared plugin rules
# R1, R2, R3, R5), through Discourse's own actions: the review queue, deleting, recovering,
# a flag agreed, a post shown again. No real post: the queued post carries invented text.
RSpec.describe "Reports of a moderator's decision against a verdict" do
  fab!(:moderator)
  fab!(:user) { Fabricate(:user, trust_level: TrustLevel[2]) }
  fab!(:reviewable) { Fabricate(:reviewable_queued_post) }

  let(:sent) do
    MinosModeration::Text.for_submission(reviewable.payload["raw"], reviewable.payload["title"])
  end

  before { SiteSetting.minos_enabled = true }

  # The entry of a post whose verdict the plugin holds, as `VerdictApplier` leaves it.
  def holds(qualification, entry = {})
    MinosModeration::Store.set(
      reviewable.id,
      {
        "status" => "done",
        "outcome" => "leave",
        "reason" => "blocked_setting",
        "queued_at" => Time.now.to_i,
        "handled_at" => Time.now.to_i,
        "attempt" => 1,
        "text_digest" => sent[:digest],
        "truncated" => false,
        "profile" => "forum_teen",
        "verdict" => {
          "id" => "discourse:#{reviewable.id}.1",
          "status" => "ocenione",
          "kwalifikacja" => qualification,
          "kategorie" => %w[wulgaryzmy nekanie],
          "wersja" => "3f0c9a41d2b7e8c5",
          "wsparcie" => false,
        },
      }.merge(entry),
    )
  end

  def queued
    MinosModeration::ReportStore.rows(MinosModeration::ReportStore::REPORT).map(&:last)
  end

  # The plugin's own publication, as `VerdictApplier` does it.
  def published_by_the_plugin
    reviewable.perform(Discourse.system_user, :approve_post)
    Post.find(reviewable.reload.target_id)
  end

  describe "restoring a post the gateway blocked (R1, R2)" do
    it "queues one report with the item id, wersja, both labels and the profile" do
      holds("zablokowane")
      reviewable.perform(moderator, :approve_post)

      expect(queued.size).to eq(1)
      report = queued.first
      expect(report["report"]).to eq(
        "id" => "discourse:#{reviewable.id}.1",
        "wersja" => "3f0c9a41d2b7e8c5",
        "zwrocona" => {
          "kwalifikacja" => "zablokowane",
          "kategoria" => "nekanie",
        },
        "poprawna" => {
          "kwalifikacja" => "bezpieczne",
          "kategoria" => nil,
        },
      )
      expect(report["profile"]).to eq("forum_teen")
      # Nothing about the people: no user id, no name.
      expect(report.to_s).not_to include(moderator.username)
      expect(report.to_s).not_to include(reviewable.target_created_by.username)
    end

    it "queues nothing when the plugin itself publishes the post" do
      holds("zablokowane")
      reviewable.perform(Discourse.system_user, :approve_post)
      expect(queued).to be_empty
    end

    it "queues nothing for a post without a verdict" do
      holds(nil, "verdict" => { "id" => "discourse:#{reviewable.id}.1", "status" => "nieocenione" })
      reviewable.perform(moderator, :approve_post)
      expect(queued).to be_empty
    end

    it "queues nothing while the plugin is disabled (F3)" do
      holds("zablokowane")
      SiteSetting.minos_enabled = false
      reviewable.perform(moderator, :approve_post)
      expect(queued).to be_empty
    end

    it "queues nothing when a held masked post is approved: no block was restored" do
      holds("ocenzurowane")
      reviewable.perform(moderator, :approve_post)
      expect(queued).to be_empty
    end
  end

  describe "hiding a post the gateway let through (R1)" do
    it "queues a report when a moderator rejects it in the queue" do
      holds("bezpieczne", "reason" => "core_hold")
      reviewable.perform(moderator, :reject_post)
      expect(queued.map { |row| row.dig("report", "poprawna", "kwalifikacja") }).to eq(["zablokowane"])
    end

    it "queues a report when a moderator deletes the published post, none when its author does" do
      holds("bezpieczne", "outcome" => "approve", "reason" => "verdict")
      post = published_by_the_plugin
      # The author's own deletion is no moderation decision.
      MinosModeration::ModeratorDecision.post_destroyed(post, post.user)
      expect(queued).to be_empty

      PostDestroyer.new(moderator, post).destroy
      expect(queued.size).to eq(1)
    end

    it "does not report a post whose beginning alone was assessed (S4a)" do
      holds("bezpieczne", "outcome" => "approve", "truncated" => true)
      post = published_by_the_plugin
      PostDestroyer.new(moderator, post).destroy
      expect(queued).to be_empty
    end

    it "queues one report for a flag agreed with a deletion, heard twice (R5)" do
      holds("bezpieczne", "outcome" => "approve", "reason" => "verdict")
      post = published_by_the_plugin
      flag = PostActionCreator.create(user, post, :inappropriate).reviewable
      flag.perform(moderator, :delete_and_agree)
      expect(queued.size).to eq(1)
    end

    it "queues a report for a flag agreed with hiding the post" do
      holds("bezpieczne", "outcome" => "approve", "reason" => "verdict")
      post = published_by_the_plugin
      flag = PostActionCreator.create(user, post, :inappropriate).reviewable
      flag.perform(moderator, :agree_and_hide)
      expect(post.reload).to be_hidden
      expect(queued.size).to eq(1)
    end

    it "queues nothing for a flag agreed while the post stays" do
      holds("bezpieczne", "outcome" => "approve", "reason" => "verdict")
      post = published_by_the_plugin
      flag = PostActionCreator.create(user, post, :inappropriate).reviewable
      flag.perform(moderator, :agree_and_keep)
      expect(queued).to be_empty
    end
  end

  describe "one report per decision (R5)" do
    it "reports a reversal again, and the same decision only once" do
      holds("bezpieczne", "outcome" => "approve", "reason" => "verdict")
      post = published_by_the_plugin
      PostDestroyer.new(moderator, post).destroy
      PostDestroyer.new(moderator, post.reload).recover
      PostDestroyer.new(moderator, post.reload).destroy
      expect(queued.size).to eq(2)
      keys = MinosModeration::ReportStore.rows(MinosModeration::ReportStore::REPORT).map(&:first)
      expect(keys).to eq(["report:#{reviewable.id}:1", "report:#{reviewable.id}:2"])
    end

    it "reports a post the plugin hid after a late block, when a moderator shows it again" do
      holds(
        "zablokowane",
        "status" => "done",
        "outcome" => "hide",
        "reason" => "verdict",
        "auto_published" => true,
      )
      post = published_by_the_plugin
      post.hide!(PostActionType.types[:inappropriate])
      expect(queued).to be_empty

      post.acting_user = moderator
      post.unhide!
      expect(queued.map { |row| row.dig("report", "poprawna", "kwalifikacja") }).to eq(["bezpieczne"])
    end
  end

  describe "the text, only behind the consent (R3)" do
    it "keeps no text while the consent is off, the default" do
      expect(SiteSetting.minos_report_consent).to be(false)
      holds("zablokowane")
      reviewable.perform(moderator, :approve_post)
      expect(queued.first["text"]).to eq("")
    end

    it "keeps the text that was assessed while the consent is on" do
      SiteSetting.minos_report_consent = true
      holds("zablokowane")
      reviewable.perform(moderator, :approve_post)
      expect(queued.first["text"]).to eq(sent[:text])
      expect(queued.first["text_digest"]).to eq(Digest::SHA256.hexdigest(sent[:text]))
    end

    it "keeps no text when the post is no longer the text that was assessed (A1)" do
      SiteSetting.minos_report_consent = true
      holds("zablokowane", "text_digest" => "0" * 64)
      reviewable.perform(moderator, :approve_post)
      expect(queued.first["text"]).to eq("")
    end
  end

  it "never breaks the moderator's action when the report cannot be queued (F6)" do
    holds("zablokowane")
    MinosModeration::ReportStore.stubs(:record_decision).raises(StandardError)
    result = reviewable.perform(moderator, :approve_post)
    expect(result.success?).to be(true)
    expect(reviewable.reload).to be_approved
  end
end

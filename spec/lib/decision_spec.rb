# frozen_string_literal: true

require_relative "../../lib/minos_moderation/decision" unless defined?(MinosModeration::Decision)

# What happens to a held post under every setting, and what a pending entry needs. The
# rules the contract makes binding: `bezpieczne` publishes, `ocenzurowane` publishes the
# masked text or holds, `zablokowane` holds or rejects as configured, `nieocenione` goes to
# the failure mode, `wsparcie` asks for support whatever the verdict — and nothing unknown
# ever publishes.
RSpec.describe "MinosModeration::Decision" do
  subject(:decision) { MinosModeration::Decision }

  let(:defaults) do
    {
      "failure_mode" => "fail-closed",
      "censored_action" => "publikuj_ocenzurowany",
      "blocked_action" => "zostaw_moderatorom",
    }
  end

  def verdict(qualification, extra = {})
    {
      "id" => "discourse:1",
      "status" => "ocenione",
      "kwalifikacja" => qualification,
      "kategorie" => [],
      "ocenzurowany" => nil,
      "wsparcie" => false,
      "wersja" => nil,
    }.merge(extra)
  end

  def unassessed
    { "id" => "discourse:1", "status" => "nieocenione", "kwalifikacja" => nil }
  end

  def decide(value, with: {}, **flags)
    decision.for_verdict(value, defaults.merge(with), **flags)
  end

  it "publishes bezpieczne" do
    result = decide(verdict("bezpieczne"))
    expect([result.action, result.reason, result.unassessed]).to eq([:approve, :verdict, false])
  end

  describe "ocenzurowane" do
    let(:censored) { verdict("ocenzurowane", "ocenzurowany" => "to jest █████") }

    it "publishes the masked text by default" do
      expect(decide(censored).action).to eq(:approve_masked)
    end

    it "leaves the post when the administrator chose so" do
      result = decide(censored, with: { "censored_action" => "zostaw_moderatorom" })
      expect([result.action, result.reason]).to eq(%i[leave censored_setting])
    end

    it "leaves the post when the masked text is missing, as the contract says" do
      [nil, "", 7].each do |masked|
        result = decide(verdict("ocenzurowane", "ocenzurowany" => masked))
        expect([result.action, result.reason]).to eq(%i[leave no_masked_text]), masked.inspect
      end
    end
  end

  describe "zablokowane" do
    it "leaves the post by default and rejects it when the administrator chose so" do
      expect(decide(verdict("zablokowane")).action).to eq(:leave)
      rejecting = { "blocked_action" => "odrzuc" }
      expect(decide(verdict("zablokowane"), with: rejecting).action).to eq(:reject)
    end

    it "never rejects a post that reads as self-harm: a person decides" do
      rejecting = { "blocked_action" => "odrzuc" }
      result = decide(verdict("zablokowane", "wsparcie" => true), with: rejecting)
      expect([result.action, result.reason, result.support]).to eq([:leave, :support, true])
    end
  end

  describe "without a verdict" do
    it "follows the failure mode for nieocenione" do
      expect(decide(unassessed).action).to eq(:leave)
      result = decide(unassessed, with: { "failure_mode" => "fail-open" })
      expect([result.action, result.reason, result.unassessed]).to eq([:approve, :unassessed, true])
    end

    it "follows the failure mode for a timeout, a configuration error and an empty post" do
      %i[timeout config no_text].each do |reason|
        closed = decision.for_failure(defaults, reason)
        open = decision.for_failure(defaults.merge("failure_mode" => "fail-open"), reason)
        expect([closed.action, closed.reason]).to eq([:leave, reason])
        expect([open.action, open.reason, open.unassessed]).to eq([:approve, reason, true])
      end
    end

    it "never publishes a post Discourse holds itself, or a moderator edited, even fail-open" do
      open_mode = defaults.merge("failure_mode" => "fail-open")
      %i[timeout config no_text unassessed].each do |reason|
        held = decision.for_failure(open_mode, reason, core_hold: true)
        expect([held.action, held.reason]).to eq(%i[leave core_hold]), reason.to_s
        edited = decision.for_failure(open_mode, reason, edited: true)
        expect([edited.action, edited.reason]).to eq(%i[leave edited]), reason.to_s
      end
    end

    it "reads a payload that is not one as nieocenione" do
      [nil, {}, "bezpieczne", { "status" => "ocenione", "kwalifikacja" => "inne" }].each do |value|
        expect(decide(value).action).to eq(:leave), value.inspect
      end
    end
  end

  describe "a post only partly sent" do
    it "publishes on the head's verdict only under fail-open" do
      closed = decide(verdict("bezpieczne"), truncated: true)
      expect([closed.action, closed.reason]).to eq(%i[leave truncated])
      open_mode = { "failure_mode" => "fail-open" }
      open = decide(verdict("bezpieczne"), with: open_mode, truncated: true)
      expect([open.action, open.reason, open.unassessed]).to eq([:approve, :truncated, true])
    end

    it "still rejects on a blocked head" do
      rejecting = { "blocked_action" => "odrzuc" }
      result = decide(verdict("zablokowane"), with: rejecting, truncated: true)
      expect(result.action).to eq(:reject)
    end

    it "leaves a censored head to the moderators under both modes" do
      censored = verdict("ocenzurowane", "ocenzurowany" => "█")
      %w[fail-open fail-closed].each do |mode|
        result = decide(censored, with: { "failure_mode" => mode }, truncated: true)
        expect([result.action, result.reason]).to eq(%i[leave truncated]), mode
      end
    end
  end

  describe "a verdict for a post the failure mode already published" do
    def late(value, with: {}, **flags)
      decision.for_late_verdict(value, defaults.merge(with), **flags)
    end

    let(:censored) { verdict("ocenzurowane", "ocenzurowany" => "to jest █████") }

    it "keeps a safe post, and one without a verdict" do
      expect(late(verdict("bezpieczne")).action).to eq(:keep)
      expect(late(unassessed).action).to eq(:keep)
    end

    it "hides a blocked post, whatever the blocked setting" do
      %w[zostaw_moderatorom odrzuc].each do |blocked|
        expect(late(verdict("zablokowane"), with: { "blocked_action" => blocked }).action)
          .to eq(:hide), blocked
      end
    end

    it "masks a censored post, or hides it when the setting, the text or the cut says so" do
      expect(late(censored).action).to eq(:mask)
      leaving = { "censored_action" => "zostaw_moderatorom" }
      expect(late(censored, with: leaving).reason).to eq(:censored_setting)
      expect(late(verdict("ocenzurowane")).reason).to eq(:no_masked_text)
      expect(late(censored, truncated: true).reason).to eq(:truncated)
      [late(censored, with: leaving), late(censored, truncated: true)].each do |result|
        expect(result.action).to eq(:hide)
      end
    end

    it "never hides a post that reads as self-harm, and keeps it for a person to decide" do
      support = { "wsparcie" => true }
      blocked = late(verdict("zablokowane", support))
      expect([blocked.action, blocked.reason, blocked.support]).to eq([:keep, :support, true])
      leaving = { "censored_action" => "zostaw_moderatorom" }
      [
        late(verdict("ocenzurowane", support.merge("ocenzurowany" => "█")), with: leaving),
        late(verdict("ocenzurowane", support)),
        late(verdict("ocenzurowane", support.merge("ocenzurowany" => "█")), truncated: true),
      ].each { |result| expect([result.action, result.reason]).to eq(%i[keep support]) }
      # A mask that can be carried out still is: it hides nothing.
      mappable = verdict("ocenzurowane", support.merge("ocenzurowany" => "█"))
      expect(late(mappable).action).to eq(:mask)
    end

    it "keeps whatever a person decided since" do
      [verdict("zablokowane"), censored, verdict("bezpieczne")].each do |value|
        result = late(value, acted: true)
        expect([result.action, result.reason]).to eq(%i[keep person_acted])
      end
    end

    it "never publishes, rejects or deletes anything" do
      [nil, unassessed, verdict("bezpieczne"), censored, verdict("zablokowane")].each do |value|
        [false, true].product([false, true]).each do |truncated, acted|
          result = late(value, truncated: truncated, acted: acted)
          expect(%i[keep mask hide]).to include(result.action)
          expect(decision::REASONS).to include(result.reason)
        end
      end
    end
  end

  it "leaves a post Discourse holds itself, or a moderator edited, whatever the verdict" do
    %w[bezpieczne ocenzurowane zablokowane].each do |qualification|
      value = verdict(qualification, "ocenzurowany" => "█")
      expect(decide(value, core_hold: true).reason).to eq(:core_hold)
      expect(decide(value, edited: true).reason).to eq(:edited)
      rejecting = { "blocked_action" => "odrzuc" }
      expect(decide(value, with: rejecting, core_hold: true).action).to eq(:leave)
    end
  end

  it "carries wsparcie into every decision" do
    %w[bezpieczne ocenzurowane zablokowane].each do |qualification|
      value = verdict(qualification, "wsparcie" => true, "ocenzurowany" => "█")
      expect(decide(value).support).to be(true), qualification
    end
    expect(decide(verdict("bezpieczne", "wsparcie" => "true")).support).to be(false)
  end

  describe "over every combination" do
    let(:verdicts) do
      [nil, unassessed, { "status" => "ocenione", "kwalifikacja" => "nowa" }] +
        %w[bezpieczne ocenzurowane zablokowane].flat_map do |qualification|
          [
            verdict(qualification),
            verdict(qualification, "ocenzurowany" => "█", "wsparcie" => true),
          ]
        end
    end
    let(:settings) do
      %w[fail-open fail-closed FAIL-OPEN].product(
        %w[publikuj_ocenzurowany zostaw_moderatorom nieznane],
        %w[zostaw_moderatorom odrzuc nieznane],
      )
    end

    def each_result
      count = 0
      verdicts.each do |value|
        settings.each do |failure_mode, censored_action, blocked_action|
          chosen = {
            "failure_mode" => failure_mode,
            "censored_action" => censored_action,
            "blocked_action" => blocked_action,
          }
          [false, true].product([false, true], [false, true]).each do |truncated, core, edited|
            flags = { truncated: truncated, core_hold: core, edited: edited }
            count += 1
            yield(value, chosen, flags, decision.for_verdict(value, chosen, **flags))
          end
        end
      end
      expect(count).to be > 500
    end

    it "gives only known actions and reasons" do
      each_result do |_value, _chosen, _flags, result|
        expect(decision::ACTIONS).to include(result.action)
        expect(decision::REASONS).to include(result.reason)
      end
    end

    it "never publishes a post without a known verdict unless fail-open is chosen exactly" do
      each_result do |value, chosen, _flags, result|
        known = value.is_a?(Hash) && value["status"] == "ocenione" &&
          %w[bezpieczne ocenzurowane zablokowane].include?(value["kwalifikacja"])
        next if known || chosen["failure_mode"] == "fail-open"

        expect(result.action).not_to eq(:approve), value.inspect
      end
    end

    it "never publishes a post Discourse holds itself, with or without a verdict" do
      each_result do |_value, chosen, flags, result|
        next unless flags[:core_hold]

        expect(result.action).to eq(:leave)
        %i[timeout config no_text].each do |reason|
          failure = decision.for_failure(chosen, reason, core_hold: true)
          expect(failure.action).to eq(:leave)
        end
      end
    end

    it "never publishes or rejects on an unknown setting value" do
      each_result do |value, chosen, flags, result|
        next unless value.is_a?(Hash) && value["status"] == "ocenione"

        if value["kwalifikacja"] == "ocenzurowane" && chosen["censored_action"] == "nieznane"
          expect(result.action).to eq(:leave)
        end
        if value["kwalifikacja"] == "zablokowane" && chosen["blocked_action"] == "nieznane"
          expect(result.action).to eq(:leave)
        end
        next unless flags[:truncated] && chosen["failure_mode"] != "fail-open"

        expect(%i[approve approve_masked]).not_to include(result.action)
      end
    end
  end

  describe "wsparcie over every combination" do
    let(:qualifications) { %w[bezpieczne ocenzurowane zablokowane nowa] }

    it "is never rejected or hidden, on time or late (shared plugin rule 9)" do
      visited = []
      count = 0
      statuses = %w[ocenione nieocenione inny]
      masked_texts = [nil, "", "█"]
      settings =
        %w[fail-open fail-closed nieznany].product(
          %w[publikuj_ocenzurowany zostaw_moderatorom nieznane],
          %w[zostaw_moderatorom odrzuc nieznane],
        )
      statuses.product(qualifications, masked_texts).each do |status, qualification, masked|
        value =
          verdict(qualification, "status" => status, "ocenzurowany" => masked, "wsparcie" => true)
        settings.each do |failure_mode, censored_action, blocked_action|
          chosen = {
            "failure_mode" => failure_mode,
            "censored_action" => censored_action,
            "blocked_action" => blocked_action,
          }
          [false, true].product([false, true], [false, true], [false, true]).each do |flags|
            truncated, acted, edited, core_hold = flags
            on_time =
              decision.for_verdict(
                value,
                chosen,
                truncated: truncated,
                core_hold: core_hold,
                edited: edited,
              )
            late = decision.for_late_verdict(value, chosen, truncated: truncated, acted: acted)
            [on_time, late].each do |result|
              expect(%i[reject hide]).not_to include(result.action), [value, chosen, flags].inspect
              expect(result.support).to be(true)
            end
            count += 1
          end
        end
        visited << qualification
      end
      # A loop over nothing passes silently: every qualification, the unknown one included,
      # was decided under every setting and flag.
      expect(visited.uniq).to match_array(qualifications)
      expect(count).to eq(statuses.size * qualifications.size * masked_texts.size * 27 * 16)
    end
  end

  describe "the administrator's scope" do
    def settings(categories: "", groups: "", level: 4)
      decision.scope_settings(categories: categories, exempt_groups: groups, max_trust_level: level)
    end

    def covers?(scope, categories: [7], groups: [10, 11], level: 1)
      decision.in_scope?(
        category_ids: categories,
        group_ids: groups,
        trust_level: level,
        scope: scope,
      )
    end

    it "reads the settings as stored, and nothing it cannot read" do
      expect(settings).to eq(
        "categories" => [],
        "exempt_groups" => [],
        "max_trust_level" => 4,
      )
      expect(settings(categories: "3|5|3", groups: "0|41", level: "2")).to eq(
        "categories" => [3, 5],
        "exempt_groups" => [0, 41],
        "max_trust_level" => 2,
      )
      unreadable = settings(categories: "3|x", groups: "-1", level: "9")
      expect(unreadable).to eq(
        "categories" => nil,
        "exempt_groups" => nil,
        "max_trust_level" => nil,
      )
      expect(settings(categories: nil, groups: nil, level: nil)["max_trust_level"]).to be_nil
    end

    it "moderates every post with the defaults" do
      [[7], nil].product([[10], nil], [0, 4, nil]).each do |categories, groups, level|
        expect(covers?(settings, categories: categories, groups: groups, level: level)).to be(true)
      end
    end

    it "takes a post in a chosen category, or below one, and leaves the others" do
      chosen = settings(categories: "7|9")
      expect(covers?(chosen, categories: [7])).to be(true)
      expect(covers?(chosen, categories: [12, 9])).to be(true)
      expect(covers?(chosen, categories: [8])).to be(false)
      expect(covers?(chosen, categories: [12, 8])).to be(false)
    end

    it "leaves the members of an exempt group, and only them" do
      exempt = settings(groups: "41")
      expect(covers?(exempt, groups: [10, 41])).to be(false)
      expect(covers?(exempt, groups: [10, 11])).to be(true)
    end

    it "takes authors up to the highest trust level chosen, and leaves those above it" do
      newcomers = settings(level: 1)
      expect(covers?(newcomers, level: 0)).to be(true)
      expect(covers?(newcomers, level: 1)).to be(true)
      expect(covers?(newcomers, level: 2)).to be(false)
    end

    it "fails toward moderation when anything cannot be told" do
      narrow = settings(categories: "9", groups: "41", level: 0)
      # An unknown category, groups or trust level never takes a post out of scope...
      expect(covers?(narrow, categories: nil, groups: [10], level: 0)).to be(true)
      expect(covers?(narrow, categories: [], groups: [10], level: 0)).to be(true)
      expect(covers?(narrow, categories: [9], groups: nil, level: nil)).to be(true)
      # ...nor does a setting that cannot be read.
      unreadable = settings(categories: "9|x", groups: "x", level: "x")
      expect(covers?(unreadable, categories: [8], groups: [41], level: 4)).to be(true)
      [nil, {}, "x"].each { |scope| expect(covers?(scope)).to be(true), scope.inspect }
    end

    it "is out of scope exactly when a readable setting says so, over every combination" do
      outcomes = []
      ["", "7", "7|9", "9|x"].product(["", "41", "x"], [4, 1, "x"]).each do |categories, groups, level|
        scope = settings(categories: categories, groups: groups, level: level)
        [[7], [12, 9], [8], nil].product([[41], [10], nil], [0, 1, 2, 4, nil]).each do |post|
          in_category, member_of, trust = post
          result = covers?(scope, categories: in_category, groups: member_of, level: trust)
          chosen = scope["categories"]
          exempt = scope["exempt_groups"]
          highest = scope["max_trust_level"]
          out =
            (highest.is_a?(Integer) && trust.is_a?(Integer) && trust > highest) ||
              (exempt.is_a?(Array) && member_of.is_a?(Array) && (exempt & member_of).any?) ||
              (
                chosen.is_a?(Array) && !chosen.empty? && in_category.is_a?(Array) &&
                  (chosen & in_category).empty?
              )
          expect(result).to eq(!out), [scope, post].inspect
          outcomes << result
        end
      end
      # A loop that never took a post out (or never kept one) would check nothing.
      expect(outcomes.uniq).to contain_exactly(true, false)
    end
  end

  describe "the masked text in the moderators' note (shared plugin rule A2d)" do
    let(:censored) { verdict("ocenzurowane", "ocenzurowany" => "to jest █████") }

    def note?(value, action, reason)
      decision.mask_note?(value, action: action, reason: reason)
    end

    it "shows the mask of a post the masks did not reach" do
      %i[censored_setting truncated mask_unmappable title_masked action_failed core_hold]
        .each { |reason| expect(note?(censored, :leave, reason)).to be(true), reason.to_s }
      expect(note?(censored, :hide, :censored_setting)).to be(true)
      expect(note?(censored, :keep, :support)).to be(true)
    end

    it "never shows the mask of a post edited since it was sent or one a person acted on" do
      expect(note?(censored, :leave, :edited)).to be(false)
      expect(note?(censored, :keep, :person_acted)).to be(false)
    end

    it "shows nothing when the masks reached the post, or there is no mask" do
      expect(note?(censored, :approve_masked, :verdict)).to be(false)
      expect(note?(censored, :mask, :verdict)).to be(false)
      [nil, "", 7].each do |masked|
        value = verdict("ocenzurowane", "ocenzurowany" => masked)
        expect(note?(value, :leave, :censored_setting)).to be(false), masked.inspect
      end
      expect(note?(verdict("zablokowane", "ocenzurowany" => "█"), :leave, :verdict)).to be(false)
      expect(note?(unassessed, :leave, :unassessed)).to be(false)
      expect(note?(nil, :leave, :timeout)).to be(false)
    end

    it "shows it exactly when its rule says so, over every action and reason" do
      shown = []
      decision::ACTIONS.product(decision::REASONS).each do |action, reason|
        expected =
          !%i[approve_masked mask].include?(action) && !%i[edited person_acted].include?(reason)
        result = note?(censored, action, reason)
        expect(result).to eq(expected), [action, reason].inspect
        shown << result
      end
      expect(shown.uniq).to contain_exactly(true, false)
    end
  end

  describe "which attempt's verdict an entry takes" do
    let(:same) { "a" * 64 }
    let(:other) { "b" * 64 }

    def takes?(entry, attempt)
      decision.verdict_for_entry?(entry, attempt)
    end

    it "takes the current attempt's verdict, as before" do
      expect(takes?({ "attempt" => 2 }, 2)).to be(true)
      expect(takes?({ "attempt" => 2, "digests" => { "2" => same } }, 2)).to be(true)
    end

    it "takes an earlier attempt's verdict when that attempt sent the same text" do
      entry = { "attempt" => 3, "digests" => { "1" => same, "2" => other, "3" => same } }
      expect(takes?(entry, 1)).to be(true)
      expect(takes?(entry, 2)).to be(false)
    end

    it "takes nothing it cannot tie to the text: no digests, no current digest, a later id" do
      expect(takes?({ "attempt" => 2 }, 1)).to be(false)
      expect(takes?({ "attempt" => 2, "digests" => { "1" => same } }, 1)).to be(false)
      expect(takes?({ "attempt" => 2, "digests" => { "1" => "", "2" => "" } }, 1)).to be(false)
      expect(takes?({ "attempt" => 2, "digests" => "nie" }, 1)).to be(false)
      expect(takes?({ "attempt" => 2, "digests" => { "2" => same, "3" => same } }, 3)).to be(false)
      expect(takes?({}, 1)).to be(false)
      expect(takes?({ "attempt" => 0 }, 0)).to be(false)
    end
  end

  # Shared plugin rule A7: `wsparcie` reaches the moderators whatever the verdict, also
  # after a person's decision; that decision is about the post, not about the signal.
  describe "a support signal for a post decided before its verdict" do
    let(:support) { verdict("zablokowane", "id" => "discourse:7.2", "wsparcie" => true) }
    let(:decided) do
      { "status" => "done", "outcome" => "resolved_elsewhere", "attempt" => 2, "verdict" => nil }
    end

    it "is taken for a finished entry without a verdict, whoever finished it" do
      [
        decided,
        decided.merge("outcome" => "leave", "reason" => "timeout"),
        decided.merge("outcome" => "leave", "reason" => "edited"),
        decided.merge("outcome" => "leave", "reason" => "core_hold"),
        decided.except("verdict"),
      ].each do |entry|
        expect(decision.late_support?(entry, support, 2)).to be(true), entry.inspect
      end
    end

    it "is not taken without wsparcie, so such a verdict changes nothing" do
      [false, nil, "true", 1].each do |value|
        late = support.merge("wsparcie" => value)
        expect(decision.late_support?(decided, late, 2)).to be(false), value.inspect
      end
    end

    it "is taken once: an entry that holds a verdict, applied or signalled, takes none" do
      signalled = decided.merge("verdict" => support.except("ocenzurowany"))
      expect(decision.late_support?(signalled, support, 2)).to be(false)
      applied = decided.merge("outcome" => "approve", "verdict" => verdict("bezpieczne"))
      expect(decision.late_support?(applied, support, 2)).to be(false)
    end

    it "is not taken for a post still waiting, nor for another text" do
      %w[queued sending submitted received auto_published].each do |status|
        entry = decided.merge("status" => status)
        expect(decision.late_support?(entry, support, 2)).to be(false), status
      end
      expect(decision.late_support?(decided, support, 1)).to be(false)
      expect(decision.late_support?(decided, support, nil)).to be(false)
      expect(decision.late_support?(nil, support, 2)).to be(false)
      expect(decision.late_support?(decided, nil, 2)).to be(false)
    end

    it "says it came after a person's decision exactly when a person decided" do
      expect(decision.support_after_person?(:edited)).to be(true)
      expect(decision.support_after_person?("person_acted")).to be(true)
      expect(decision.support_after_person?(nil, decided: true)).to be(true)
      (decision::REASONS - %i[edited person_acted]).each do |reason|
        expect(decision.support_after_person?(reason)).to be(false), reason.inspect
      end
      expect(decision.support_after_person?(nil)).to be(false)
    end
  end

  # Shared plugin rule A8: the plugin's own retention, which runs also while it is disabled.
  describe "what the plugin's retention needs of an entry, whatever the switch" do
    let(:now) { 10_000_000 }
    let(:day) { 24 * 3600 }

    def retention(entry)
      decision.for_retention(entry, now: now)
    end

    it "forgets a finished entry after thirty days, and only then" do
      %w[done auto_published].each do |status|
        expect(retention("status" => status, "handled_at" => now - (30 * day) - 1)).to eq(:purge)
        expect(retention("status" => status, "handled_at" => now - (30 * day))).to be_nil
      end
    end

    it "drops the masked text of a received verdict that waited longer than a day" do
      masked = { "status" => "ocenione", "kwalifikacja" => "ocenzurowane", "ocenzurowany" => "x" }
      waited = { "status" => "received", "received_at" => now - day - 1, "verdict" => masked }
      expect(retention(waited)).to eq(:drop_masked)
      expect(retention(waited.merge("received_at" => now - day))).to be_nil
      expect(retention(waited.merge("verdict" => masked.except("ocenzurowany")))).to be_nil
    end

    it "asks nothing of an entry that is not finished or received" do
      %w[queued sending submitted nieznany].each do |status|
        entry = { "status" => status, "queued_at" => 0, "submitted_at" => 0, "handled_at" => 0 }
        expect(retention(entry)).to be_nil, status
      end
    end
  end

  describe "what starts again when the plugin is switched on again (shared plugin rule F9)" do
    let(:now) { 1_000_000 }
    let(:off_at) { now - 7200 }

    def resumed(entry, pending: true, turn: now, switch: "a1")
      decision.resumed(entry, since: off_at, switch: switch, pending: pending, now: now, turn: turn)
    end

    it "queues a waiting post as a next attempt, its time-out counted from its turn" do
      %w[queued sending submitted].each do |status|
        entry = {
          "status" => status,
          "queued_at" => off_at,
          "sending_at" => off_at,
          "submitted_at" => off_at,
          "attempts" => 2,
          "attempt" => 2,
          "digests" => { "2" => "x" },
        }
        again = resumed(entry, turn: now + 60)
        expect(again).to eq(
          "status" => "queued",
          "queued_at" => now + 60,
          "retry_at" => now + 60,
          "resumed_at" => now,
          "resumed_for" => "a1",
          "attempts" => 2,
          "attempt" => 2,
          "digests" => { "2" => "x" },
        )
        expect(decision.for_entry(again, now: now + 1200, timeout_s: 1200)).to eq(:resubmit)
        expect(resumed(again)).to be_nil, "restarted twice for one switch"
      end
    end

    it "restarts once for one switch-off within its own second, and again for the next one there" do
      entry = { "status" => "submitted", "queued_at" => off_at - 60 }
      again = decision.resumed(entry, since: off_at, switch: "a1", pending: true, now: off_at, turn: off_at)
      same = { since: off_at, pending: true, now: off_at + 9, turn: off_at + 9 }
      expect(decision.resumed(again, switch: "a1", **same)).to be_nil
      expect(decision.resumed(again, switch: "b2", **same)).to include("resumed_for" => "b2", "queued_at" => off_at + 9)
    end

    it "leaves a post a person decided, one queued since, and everything finished" do
      waiting = { "status" => "submitted", "queued_at" => off_at }
      expect(resumed(waiting, pending: false)).to be_nil
      expect(resumed(waiting.merge("queued_at" => off_at + 1))).to be_nil
      %w[done auto_published nieznany].each do |status|
        expect(resumed(waiting.merge("status" => status))).to be_nil
      end
    end

    it "gives a verdict not applied, and a signal not raised, a fresh day" do
      day = decision::MAX_REAPPLY_S
      {
        "received" => "received_at",
        "done" => "support_due",
      }.each do |status, field|
        entry = { "status" => status, field => off_at - day, "handled_at" => now }
        expect(decision.for_entry(entry, now: now, timeout_s: 1200)).to eq(:abandon)
        again = resumed(entry, pending: false)
        expect(again).to eq(entry.merge("resumed_at" => now, "resumed_for" => "a1"))
        expect(decision.for_entry(again, now: now + 121, timeout_s: 1200)).to eq(:reapply)
        expect(decision.for_entry(again, now: now + day + 1, timeout_s: 1200)).to eq(:abandon)
        expect(resumed(again)).to be_nil
        expect(resumed(entry.merge(field => off_at + 1))).to be_nil
      end
    end
  end

  describe "what a pending entry needs" do
    let(:now) { 1_000_000 }
    let(:timeout) { 20 * 60 }

    def needs(entry)
      decision.for_entry(entry, now: now, timeout_s: timeout)
    end

    it "resubmits a due retry and waits for one that is not due" do
      entry = { "status" => "queued", "queued_at" => now - 60, "retry_at" => now }
      expect(needs(entry)).to eq(:resubmit)
      expect(needs(entry.merge("retry_at" => now + 1))).to be_nil
    end

    it "resubmits a send that has been in flight too long, and waits on a recent one" do
      entry = { "status" => "sending", "queued_at" => now - 300, "sending_at" => now - 121 }
      expect(needs(entry)).to eq(:resubmit)
      expect(needs(entry.merge("sending_at" => now - 30))).to be_nil
    end

    it "times out a post without a verdict after the timeout, and not before" do
      expect(needs("status" => "submitted", "submitted_at" => now - timeout - 1)).to eq(:timeout)
      expect(needs("status" => "submitted", "submitted_at" => now - timeout)).to be_nil
      stuck = { "status" => "queued", "queued_at" => now - timeout - 1, "retry_at" => now + 60 }
      expect(needs(stuck)).to eq(:timeout)
    end

    it "waits at least twenty minutes, also when a lower timeout is stored" do
      # Saved as 16 before the minimum was raised: Discourse keeps it, the floor applies.
      stored = decision.timeout_s(16)
      expect(stored).to eq(20 * 60)
      expect(decision.timeout_s("25")).to eq(25 * 60)
      accepted = { "status" => "submitted", "submitted_at" => now - (16 * 60) - 1 }
      expect(decision.for_entry(accepted, now: now, timeout_s: stored)).to be_nil
      late = accepted.merge("submitted_at" => now - (20 * 60) - 1)
      expect(decision.for_entry(late, now: now, timeout_s: stored)).to eq(:timeout)
    end

    it "gives the failure mode at once to a refusal that ends after the post's time-out" do
      # A daily limit: the gateway refuses for 36000 s, while the plugin's own pause is
      # capped at 900 s. The uncapped value decides, so the post does not wait 20 minutes
      # for a retry that can only be refused again.
      queued = { "status" => "sending", "queued_at" => now, "sending_at" => now }
      outlasts = ->(entry, seconds) do
        decision.refusal_outlasts_timeout?(entry, now: now, timeout_s: timeout, retry_in: seconds)
      end
      expect(outlasts.call(queued, 36_000)).to be(true)
      expect(outlasts.call(queued, timeout + 1)).to be(true)
      expect(outlasts.call(queued, timeout)).to be(false)
      expect(outlasts.call(queued, 30)).to be(false)
      # The time already waited counts: 19 minutes in, a 90 s refusal ends too late.
      waited = queued.merge("queued_at" => now - (19 * 60))
      expect(outlasts.call(waited, 90)).to be(true)
      expect(outlasts.call(waited, 30)).to be(false)
      # Without ponow_za_s the backoff stays, and the sweeper times the post out.
      [nil, 0, -1, "36000"].each { |value| expect(outlasts.call(queued, value)).to be(false) }
    end

    it "sends a due entry and no other" do
      expect(decision.due?({ "status" => "queued", "retry_at" => now }, now: now)).to be(true)
      expect(decision.due?({ "status" => "queued", "retry_at" => now + 1 }, now: now)).to be(false)
      stale = { "status" => "sending", "sending_at" => now - 121 }
      expect(decision.due?(stale, now: now)).to be(true)
      expect(decision.due?(stale.merge("sending_at" => now - 120), now: now)).to be(false)
      %w[submitted received done auto_published nieznany].each do |status|
        expect(decision.due?({ "status" => status, "retry_at" => 0 }, now: now)).to be(false)
      end
    end

    it "pauses every post after a refusal, for ponow_za_s or the plugin's own delay" do
      expect(decision.pause_until(now: now, retry_in: 30, delay: 60)).to eq(now + 30)
      # The gateway's value is kept beyond the plugin's capped retry pause.
      expect(decision.pause_until(now: now, retry_in: 36_000, delay: 900)).to eq(now + 36_000)
      [nil, 0, -5, "30"].each do |value|
        expect(decision.pause_until(now: now, retry_in: value, delay: 120)).to eq(now + 120)
      end
      # Never longer than a day, never shorter than a second.
      expect(decision.pause_until(now: now, retry_in: 10**9, delay: 60)).to eq(now + 86_400)
      expect(decision.pause_until(now: now, retry_in: nil, delay: 0)).to eq(now + 1)
    end

    it "keeps a pause only while it is in force and readable" do
      expect(decision.paused_until({ "until" => now + 30 }, now: now)).to eq(now + 30)
      [nil, {}, "x", { "until" => now }, { "until" => now - 1 }, { "until" => "#{now + 30}" },
       { "until" => now + 86_401 }].each do |pause|
        expect(decision.paused_until(pause, now: now)).to be_nil, pause.inspect
      end
    end

    it "takes a late verdict only for a post the failure mode held after its time-out" do
      held = { "status" => "done", "outcome" => "leave", "reason" => "timeout" }
      expect(decision.held_after_timeout?(held)).to be(true)
      others = [
        held.merge("outcome" => "approve"),
        held.merge("reason" => "core_hold"),
        held.merge("reason" => "edited"),
        held.merge("reason" => "limit"),
        held.merge("reason" => "config"),
        held.merge("reason" => "unassessed"),
        held.merge("outcome" => "resolved_elsewhere"),
        held.merge("status" => "auto_published"),
        held.merge("status" => "received"),
        nil,
        {},
      ]
      others.each { |entry| expect(decision.held_after_timeout?(entry)).to be(false), entry.inspect }
    end

    it "raises a lost support signal of a finished entry again for a day, then gives it up" do
      due = { "status" => "done", "handled_at" => now - 60, "support_due" => now - 121 }
      expect(needs(due)).to eq(:reapply)
      expect(needs(due.merge("support_due" => now - 5))).to be_nil
      expect(needs(due.merge("support_due" => now - (24 * 3600)))).to eq(:reapply)
      expect(needs(due.merge("support_due" => now - (24 * 3600) - 1))).to eq(:abandon)
      expect(needs(due.merge("support_due" => "#{now - 121}"))).to be_nil
      # Only a finished entry: a post the failure mode published takes its verdict whole.
      expect(needs(due.merge("status" => "auto_published"))).to be_nil
      expect(needs(due.merge("handled_at" => now - (30 * 24 * 3600) - 1))).to eq(:purge)
    end

    it "applies a received verdict again when its job was lost" do
      expect(needs("status" => "received", "received_at" => now - 121)).to eq(:reapply)
      expect(needs("status" => "received", "received_at" => now - 5)).to be_nil
    end

    it "gives up on a received verdict it could not apply for a day" do
      expect(needs("status" => "received", "received_at" => now - (24 * 3600) - 1)).to eq(:abandon)
      expect(needs("status" => "received", "received_at" => now - (24 * 3600))).to eq(:reapply)
    end

    it "keeps a post the failure mode published open for a late verdict, then purges it" do
      auto = { "status" => "auto_published", "handled_at" => now - 60 }
      expect(needs(auto)).to be_nil
      expect(needs(auto.merge("handled_at" => now - (30 * 24 * 3600) - 1))).to eq(:purge)
    end

    it "purges a finished entry after thirty days" do
      expect(needs("status" => "done", "handled_at" => now - (30 * 24 * 3600) - 1)).to eq(:purge)
      expect(needs("status" => "done", "handled_at" => now - 60)).to be_nil
    end

    it "treats an entry it does not understand as timed out: the failure mode decides" do
      expect(needs("status" => "nieznany")).to eq(:timeout)
      expect(needs({})).to eq(:timeout)
    end
  end
end

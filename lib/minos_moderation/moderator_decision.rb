# frozen_string_literal: true

module MinosModeration
  # Hears a moderator decide about a post the plugin holds a verdict for, and queues the
  # report of a wrong verdict (shared plugin rules R1, R2, R3, R5); `ReportSender` sends it.
  #
  # What Discourse tells, and what it means (`plugin.rb` registers the hooks, which run only
  # while the plugin is enabled, F3):
  #
  # - `:reviewable_transitioned_to` of a held post (`ReviewableQueuedPost`): `approved` is
  #   `bezpieczne`, `rejected` (also with a suspension, a silencing, or "revise") is
  #   `zablokowane`. The person is the event's `acting_user`; a Discourse that does not
  #   pass one reports nothing;
  # - `:reviewable_transitioned_to` of a flag (`ReviewableFlaggedPost`) `approved` (the flag
  #   agreed) when it left the post hidden or deleted: `zablokowane`;
  # - `:post_destroyed` by a person: `zablokowane`; `:post_recovered`: `bezpieczne`;
  # - a post's `hidden` turned off (`after_save`) by a person Discourse names as its
  #   `acting_user` (the "unhide" action, a disagreed flag): `bezpieczne`.
  #
  # Whose: a person (`User#human?`: never the plugin's own system-user actions, its failure
  # mode or its late verdicts), who is staff or a moderator of the post's category, and
  # not the post's author (a deletion the author asked for is no moderation decision).
  #
  # What is reported (`Reports.report_for`): `bezpieczne` on a post the gateway blocked,
  # `zablokowane` on one it let through, never for a post without a verdict. Once per
  # decision (`ReportStore.record_decision`): the label is remembered for the post, so the
  # same decision heard twice (a flag agreed with a deletion) is one report, and a reversal
  # is a new decision. The text goes into the report only when the consent is on, and only
  # when the forum still has the text that was assessed (its digest, A1); `ReportSender`
  # reads the consent again when it sends.
  #
  # A failure never breaks the moderator's action: the work runs in a savepoint of its
  # own, and an error is logged by step and review item, never with its message.
  module ModeratorDecision
    # @param status [Symbol, String] the reviewable's new status.
    # @param reviewable [Reviewable] the review item.
    # @param acting_user [User, nil] who acted.
    # @return [void]
    def self.transitioned(status, reviewable, acting_user)
      guarded(reviewable.id) do
        case reviewable
        when ::ReviewableQueuedPost
          queued_post(status.to_sym, reviewable, acting_user)
        when ::ReviewableFlaggedPost
          flag_agreed(reviewable, acting_user) if status.to_sym == :approved
        end
      end
    end

    # @param post [Post] a post just deleted.
    # @param user [User, nil] who deleted it.
    # @return [void]
    def self.post_destroyed(post, user)
      guarded(post.id) { published_post(post, user, Reports::BLOCKED) }
    end

    # @param post [Post] a post just recovered.
    # @param user [User, nil] who recovered it.
    # @return [void]
    def self.post_recovered(post, user)
      guarded(post.id) { published_post(post, user, Reports::SAFE) }
    end

    # @param post [Post] a post whose `hidden` was just turned off.
    # @return [void]
    def self.post_unhidden(post)
      guarded(post.id) { published_post(post, post.acting_user, Reports::SAFE) }
    end

    # A held post approved or rejected from the review queue.
    #
    # @return [void]
    def self.queued_post(status, reviewable, user)
      label = { approved: Reports::SAFE, rejected: Reports::BLOCKED }[status]
      return unless label && moderator?(user, reviewable.category)
      return if user.id == reviewable.target_created_by_id

      post = label == Reports::SAFE ? ::Post.find_by(id: reviewable.target_id) : nil
      decided(reviewable.id, label, post)
    end

    # A flag a moderator agreed with: a decision about the post when it left it hidden or
    # deleted (`agree_and_hide`, `delete_and_agree`); one that kept it is none.
    #
    # @return [void]
    def self.flag_agreed(reviewable, user)
      post = ::Post.with_deleted.find_by(id: reviewable.target_id)
      return unless post && (post.hidden? || post.deleted_at)

      published_post(post, user, Reports::BLOCKED)
    end

    # A decision about a published post: the review item it was published from.
    #
    # @return [void]
    def self.published_post(post, user, label)
      topic = ::Topic.with_deleted.find_by(id: post.topic_id)
      return unless moderator?(user, topic&.category)
      return if user.id == post.user_id

      reviewable_id =
        ::ReviewableQueuedPost.where(target_type: "Post", target_id: post.id).order(:id).pick(:id)
      decided(reviewable_id, label, post) if reviewable_id
    end

    # Queues the report of a decision, if it is one, and remembers the decision.
    #
    # @param reviewable_id [Integer] the post's review item.
    # @param label [String] `Reports::SAFE` or `Reports::BLOCKED`.
    # @param post [Post, nil] the published post, when there is one.
    # @return [void]
    def self.decided(reviewable_id, label, post)
      entry = Store.get(reviewable_id)
      verdict = entry && entry["verdict"]
      return unless verdict.is_a?(Hash) && verdict["status"] == "ocenione"
      return unless Reports::LABELS.include?(verdict["kwalifikacja"])

      report = Reports.report_for(verdict, label: label, truncated: entry["truncated"] == true)
      text = report && Settings.consent_now? ? assessed_text(reviewable_id, entry, post) : nil
      ReportStore.record_decision(
        reviewable_id,
        label: label,
        report: report,
        profile: entry["profile"].to_s.empty? ? Settings.profile : entry["profile"],
        text: text,
        now: Time.now.to_i,
      )
    end

    # The text that was assessed (shared plugin rule A1), if the forum still has it: the
    # held post's queued text while its digest is the one sent for the verdict, and, for a
    # published post, while the post still reads as that text. A post published masked, or
    # edited since, has it no more: its report goes without a text.
    #
    # @return [String, nil]
    def self.assessed_text(reviewable_id, entry, post)
      reviewable = ::ReviewableQueuedPost.find_by(id: reviewable_id)
      return nil unless reviewable

      raw = reviewable.payload["raw"].to_s
      sent = Text.for_submission(raw, reviewable.payload["title"])
      return nil if sent[:text].empty? || sent[:digest] != entry["text_digest"]
      return nil if post && !reads_as?(post, raw)

      sent[:text]
    end

    # @return [Boolean] whether a published post still reads as its queued text, after
    #   Discourse's normalisation on publication (as `VerdictApplier#acted_on?` compares).
    def self.reads_as?(post, raw)
      normal = ->(value) { Text.plain(::TextCleaner.normalize_whitespaces(value.to_s).rstrip) }
      normal.call(post.raw) == normal.call(raw)
    end

    # @param user [User, nil] who acted.
    # @param category [Category, nil] the post's category.
    # @return [Boolean] whether a person who moderates the post acted.
    def self.moderator?(user, category)
      return false unless user.respond_to?(:human?) && user.human?

      user.staff? || user.guardian.is_category_group_moderator?(category)
    end

    # Runs a step in a savepoint of its own: a failure rolls back only the step, is logged
    # by step and id, and never reaches the moderator's action (F6).
    #
    # @return [void]
    def self.guarded(id)
      ::ActiveRecord::Base.transaction(requires_new: true) { yield }
    rescue StandardError => e
      ::Rails.logger.warn(
        "[#{PLUGIN_NAME}] recording a moderator's decision on #{Integer(id)} failed (#{e.class.name})",
      )
    end

    private_class_method :queued_post,
                         :flag_agreed,
                         :published_post,
                         :decided,
                         :assessed_text,
                         :reads_as?,
                         :moderator?,
                         :guarded
  end
end

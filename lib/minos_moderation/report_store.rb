# frozen_string_literal: true

require "digest"

module MinosModeration
  # The durable queues of the shared plugin rules R1-R7, in `PluginStore` beside the posts'
  # entries (`Store`), one row per key, string keys:
  #
  # - `decision:<reviewable id>`: the label a moderator's last decision gave the post
  #   (`label`), how many reports its decisions made (`count`) and when (`at`). The same
  #   label again makes no report; a reversal is a new decision (R5). Nothing about who
  #   decided.
  # - `report:<reviewable id>:<n>`: the n-th report of the post's decisions, waiting to be
  #   sent: `report` (`Reports.report_for`), `profile`, `text` and `text_digest` (only when
  #   the consent was on at the decision, and dropped as soon as it is off), `created_at`,
  #   `retry_at`, `attempts`, `started_at` (when a request for it left; 0 when none is under
  #   way), `text_out` (whether that request carries the text), `code` (the last refusal).
  #   Removed at the gateway's final answer, and 30 days after the decision whatever its
  #   state (A8).
  # - `withdrawal:<key fingerprint>`: the withdrawal of everything relayed under a key
  #   (`wszystkie: true`, R6): `key_fp`, `open`, `created_at`, `retry_at`, `attempts`,
  #   `started_at`, `http`, `code`, `answered_at` (the last failure: its status, its code and
  #   when), `refused_at` (the FIRST `401 brak_klucza`, never reset while the withdrawal is
  #   open) and `unknown_at` (the LAST one), `blocked` (why it cannot be sent at all, one of
  #   `ReportSender::BLOCKS`), `replaced_at` (since when its key is not the forum's; 0 while
  #   it is), `closed_at`. Open until the gateway confirms it.
  # - `relayed:<key fingerprint>`: that a text left under a key (`key_fp`, `at`), recorded
  #   before it leaves and forgotten once a withdrawal of everything that started after it
  #   is confirmed. While it is there the key must not be replaced (R7).
  # - `consent_seen`: the consent as the sender last read it (`on`), so a consent switched
  #   off without Discourse's event (straight in the database) is still taken back.
  # - `report_problem` (the last report the gateway refused as a wrong request: `http`,
  #   `kod`, `at`), `text_lost` (when the review last refused a consented text: `at`) and
  #   `withdrawal_ended` (when a withdrawal last ended without a confirmation: `at`), for
  #   the administrator's dashboard.
  #
  # A key is stored as its fingerprint only (`Reports.fingerprint`), never itself. Every
  # read-modify-write happens under {lock}, and {update} writes by one conditional `UPDATE`
  # besides, so a row changed or deleted since it was read is never written over or back.
  module ReportStore
    DECISION = "decision:"
    REPORT = "report:"
    WITHDRAWAL = "withdrawal:"
    RELAYED = "relayed:"
    CONSENT_SEEN = "consent_seen"
    REPORT_PROBLEM = "report_problem"
    TEXT_LOST = "text_lost"
    WITHDRAWAL_ENDED = "withdrawal_ended"

    # Seconds after which a request that never came back is taken as over: a report or a
    # withdrawal left `started_at` by a process that died is sent again, and a withdrawal
    # no longer waits for it. Each phase of a request (connect, write, every read) is
    # `GatewayClient::TIMEOUT_S`, so a request whose answer trickles in may outlive this
    # window: a text report records its key again when its answer comes
    # (`ReportSender.send_report`), so a withdrawal that overtook it is queued again.
    STALE_S = 120

    # Seconds the plugin keeps its own report data (A8), and a withdrawal no key can send.
    KEEP_S = 30 * 24 * 3600

    # Runs a block while no other process changes the queues.
    #
    # @yield the work. Never call {lock} inside it, and never make a request inside it.
    # @return [Object] the block's value.
    def self.lock(&block)
      ::DistributedMutex.synchronize("#{PLUGIN_NAME}:reports", &block)
    end

    # @param key [String] a row's key.
    # @return [Hash{String => Object}, nil] the row.
    def self.get(key)
      value = ::PluginStore.get(PLUGIN_NAME, key)
      value.is_a?(Hash) ? value.to_h : nil
    end

    # Writes a row, or raises: `PluginStore.set` reports a row it did not save with `false`.
    #
    # @return [void]
    # @raise [RuntimeError] when the row was not saved.
    def self.set(key, row)
      return if ::PluginStore.set(PLUGIN_NAME, key, row)

      raise "#{PLUGIN_NAME}: a row of the report queues was not saved"
    end

    # @return [void]
    def self.remove(key)
      ::PluginStore.remove(PLUGIN_NAME, key)
    end

    # How often {update} reads a row again that changed between its read and its write. Under
    # the lock that happens only when the lock was lost (Redis restarted, the lock expired).
    UPDATE_TRIES = 3

    # Changes a row, only while it exists and is still the row that was read: under the
    # lock, and by one conditional write that must change exactly one row (shared plugin rule
    # R5). A row changed meanwhile is read again and asked about again; one deleted
    # meanwhile stays deleted.
    #
    # @param key [String] the row's key.
    # @yieldparam row [Hash{String => Object}] a copy of the row.
    # @yieldreturn [Hash, nil] the row to store, or nil to leave it.
    # @return [Hash, nil] the stored row, or nil.
    # @raise [RuntimeError] when the row kept changing.
    def self.update(key)
      lock do
        UPDATE_TRIES.times do
          stored = ::PluginStoreRow.find_by(plugin_name: PLUGIN_NAME, key: key)
          row = stored && ::PluginStore.cast_value(stored.type_name, stored.value)
          return nil unless row.is_a?(Hash)

          changed = yield(row.to_h)
          return nil unless changed

          same = ::PluginStoreRow.where(id: stored.id, value: stored.value)
          return changed if same.update_all(value: changed.to_json) == 1
        end
        raise "#{PLUGIN_NAME}: a row of the report queues kept changing"
      end
    end

    # Every row whose key starts with a prefix, oldest first (unlocked reads).
    #
    # @param prefix [String] {REPORT}, {WITHDRAWAL}, {RELAYED} or {DECISION}.
    # @return [Array<Array(String, Hash)>] key and row.
    def self.rows(prefix)
      ::PluginStoreRow
        .where(plugin_name: PLUGIN_NAME)
        .where("key LIKE ?", "#{prefix}%")
        .order(:id)
        .filter_map do |row|
          value = ::PluginStore.cast_value(row.type_name, row.value)
          [row.key, value.to_h] if value.is_a?(Hash)
        end
    end

    # Records a moderator's decision about a post, and queues its report, once (R5): the
    # same label as the last decision does nothing, so an event heard twice or two ways to
    # the same decision make one report. The report row is written before the decision's
    # mark; both are numbered by the decision, so a mark that was not saved makes the same
    # row again, never a second one.
    #
    # @param reviewable_id [Integer] the post's review item.
    # @param label [String] what the decision means (`Reports::SAFE` or `::BLOCKED`).
    # @param report [Hash, nil] the report to queue (`Reports.report_for`), or nil when the
    #   decision is no report (it agrees with the verdict): only the mark is written.
    # @param profile [String] the profile the post was assessed on.
    # @param text [String, nil] the assessed text, only with the consent on.
    # @param now [Integer] the clock, in seconds.
    # @return [Boolean] whether a report was queued.
    def self.record_decision(reviewable_id, label:, report:, profile:, text:, now:)
      id = Integer(reviewable_id)
      lock do
        decision = get("#{DECISION}#{id}") || {}
        next false if decision["label"] == label

        count = decision["count"].to_i
        if report
          count += 1
          set(
            "#{REPORT}#{id}:#{count}",
            {
              "reviewable_id" => id,
              "report" => report,
              "profile" => profile.to_s,
              "text" => text.to_s,
              "text_digest" => text.to_s.empty? ? "" : ::Digest::SHA256.hexdigest(text),
              "created_at" => now,
              "retry_at" => now,
              "attempts" => 0,
              "started_at" => 0,
              "text_out" => false,
              "code" => nil,
            },
          )
        end
        set("#{DECISION}#{id}", { "label" => label, "count" => count, "at" => now })
        !report.nil?
      end
    end

    # Queues the withdrawal of everything relayed under a key (R6), and deletes the text
    # every waiting report holds. One already open for the key is asked for again from now
    # (its first `brak_klucza` kept); a confirmed one is opened again.
    #
    # @param key_fp [String] the key's fingerprint.
    # @param now [Integer] the clock, in seconds.
    # @param keep_texts [Boolean] whether waiting reports keep their texts: only for a key
    #   the forum replaced while its consent stands (R7); they go under the new key.
    # @return [void]
    # @raise [RuntimeError] when it is not stored; then no text was deleted.
    def self.withdraw(key_fp, now, keep_texts: false)
      return if key_fp.to_s.empty?

      lock do
        key = "#{WITHDRAWAL}#{key_fp}"
        before = get(key)
        open = before && before["open"] == true
        set(
          key,
          {
            "key_fp" => key_fp,
            "open" => true,
            "created_at" => now,
            "retry_at" => now,
            "attempts" => 0,
            "started_at" => open ? before["started_at"].to_i : 0,
            "http" => open ? before["http"] : nil,
            "code" => open ? before["code"] : nil,
            "answered_at" => open ? before["answered_at"].to_i : 0,
            "refused_at" => open ? before["refused_at"].to_i : 0,
            "unknown_at" => open ? before["unknown_at"].to_i : 0,
            "blocked" => open ? before["blocked"] : nil,
            "replaced_at" => open ? before["replaced_at"].to_i : 0,
            "closed_at" => 0,
          },
        )
        drop_texts_locked unless keep_texts
      end
    end

    # Deletes the text of every waiting report: the reports stay, with labels only.
    #
    # @return [void]
    def self.drop_texts
      lock { drop_texts_locked }
    end

    # @return [Boolean] whether a report carrying its text may be on its way to the
    #   gateway: a withdrawal waits for it (R6).
    def self.text_in_flight?(now)
      rows(REPORT).any? { |_key, row| row["text_out"] == true && in_flight?(row, now) }
    end

    # @param row [Hash{String => Object}] a report or a withdrawal.
    # @param now [Integer] the clock, in seconds.
    # @return [Boolean] whether a request for it may still be under way.
    def self.in_flight?(row, now)
      started = row["started_at"].to_i
      started.positive? && started > now - STALE_S
    end

    # Records that a text leaves under a key, before it does.
    #
    # @return [void]
    def self.mark_relayed(key_fp, now)
      set("#{RELAYED}#{key_fp}", { "key_fp" => key_fp, "at" => now })
    end

    # @return [Hash{String => Integer}] every key fingerprint a text left under, with no
    #   confirmed withdrawal since, and when a text last left.
    def self.relayed
      rows(RELAYED).to_h { |_key, row| [row["key_fp"].to_s, row["at"].to_i] }
    end

    # @param key_fp [String] a key's fingerprint.
    # @return [Boolean] whether a text left under the key with no confirmed withdrawal since.
    def self.relayed?(key_fp)
      !key_fp.to_s.empty? && !get("#{RELAYED}#{key_fp}").nil?
    end

    # Whether a withdrawal of a key was sent after a moment, or is being sent: a report whose
    # request began then and ends now may have brought its text after it (R6).
    #
    # @param key_fp [String] the key's fingerprint.
    # @param since [Integer] epoch seconds.
    # @return [Boolean]
    def self.withdrawn_since?(key_fp, since)
      row = get("#{WITHDRAWAL}#{key_fp}")
      return false unless row

      (row["open"] == true ? row["started_at"] : row["closed_at"]).to_i >= since
    end

    # Forgets that texts left under a key, unless one left at or after a moment: they were
    # withdrawn by a withdrawal that started then, or can never be. The clock counts whole
    # seconds, so a text of the same second is kept: one withdrawal more, never one less.
    #
    # @param key_fp [String] the key's fingerprint.
    # @param up_to [Integer] epoch seconds.
    # @return [void]
    def self.forget_relayed(key_fp, up_to)
      key = "#{RELAYED}#{key_fp}"
      row = get(key)
      remove(key) if row && row["at"].to_i < up_to
    end

    # Whether a key must not be replaced (R7): texts left under it, no withdrawal of them
    # was confirmed, and only this key can withdraw them. A key the gateway itself said it
    # does not know is not locked from the first `401 brak_klucza` to that withdrawal on,
    # whatever other answer came after it (a forum whose key was revoked enters a new one at
    # once, and the withdrawal goes on to its end), unless a text left under it since the LAST
    # such answer: the next one frees it again. Nothing relayed, nothing locked: a revoked key never
    # locks the field by itself.
    #
    # @param key_fp [String] the current key's fingerprint.
    # @return [Boolean]
    def self.key_locked?(key_fp)
      return false if key_fp.to_s.empty?

      marker = get("#{RELAYED}#{key_fp}")
      return false unless marker

      withdrawal = get("#{WITHDRAWAL}#{key_fp}")
      return true unless withdrawal && withdrawal["open"] == true

      marker["at"].to_i > withdrawal["unknown_at"].to_i
    end

    # @param withdrawal [Hash{String => Object}, nil] a withdrawal row.
    # @return [Boolean] whether it is open and can never be confirmed: the gateway said it
    #   does not know its key.
    def self.hopeless?(withdrawal)
      withdrawal.is_a?(Hash) && withdrawal["open"] == true && withdrawal["http"] == 401 &&
        withdrawal["code"] == Reports::UNKNOWN_KEY && withdrawal["refused_at"].to_i.positive?
    end

    # @return [Hash{String => Object}, nil] the consent as last read (`on`, `at`).
    def self.consent_seen
      get(CONSENT_SEEN)
    end

    # @return [void]
    def self.record_consent_seen(on, now)
      set(CONSENT_SEEN, { "on" => on == true, "at" => now })
    end

    # @return [void]
    def self.record_report_problem(http:, code:, now:)
      set(REPORT_PROBLEM, { "http" => http, "kod" => code, "at" => now })
    end

    # @return [void]
    def self.record_text_lost(now)
      set(TEXT_LOST, { "at" => now })
    end

    # @return [void]
    def self.record_withdrawal_ended(now)
      set(WITHDRAWAL_ENDED, { "at" => now })
    end

    # @return [void]
    def self.drop_texts_locked
      rows(REPORT).each do |key, row|
        next if row["text"].to_s.empty?

        set(key, row.merge("text" => "", "text_digest" => ""))
      end
    end

    private_class_method :drop_texts_locked
  end
end

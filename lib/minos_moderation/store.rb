# frozen_string_literal: true

module MinosModeration
  # The plugin's state, in `PluginStore` under the plugin's name.
  #
  # One entry per held post, `pending:<reviewable id>`, with string keys:
  #
  # - `status`: `queued` (waiting to be sent, or for a retry), `sending`, `submitted` (the
  #   gateway answered `202`), `received` (a verdict arrived and waits for its job),
  #   `auto_published` (the failure mode published the post; a late verdict is still
  #   taken) or `done`;
  # - times in epoch seconds: `queued_at`, `retry_at`, `sending_at`, `submitted_at`,
  #   `received_at`, `handled_at`;
  # - `attempts` and `attempt` (the current attempt, the suffix of the item id);
  #   `core_hold` (the reason Discourse itself held the post, if it did); `text_digest` and
  #   `truncated` (what the current attempt sent, without the text); `profile` (the profile
  #   it was sent with, for a report of a wrong verdict); `digests` (every
  #   attempt's text digest, by attempt number as a String); `verdict` (the parsed payload,
  #   minus `ocenzurowany` once applied); `support_due` (when a verdict with `wsparcie`
  #   was taken for a finished entry, until its signal is raised: `support_raised_at`,
  #   or given up after a day: `support_given_up_at`; `Decision.late_support?`);
  #   `original_digest` (never the unmasked text; an entry written before S8b may also
  #   have `original_title_digest`); `post_id` (of a post the failure mode published);
  #   `outcome` and `reason` (what was done, and why); `resumed_at` (when the plugin was
  #   switched on again and the entry's clock started anew: `Resume`) and `resumed_for` (the
  #   `id` of the switch-off it waited since).
  #
  # Plus, for the admin dashboard, `problem` (the gateway's last refusal of the forum's
  # configuration) and `limit` (the gateway's last "not before T": a daily limit or an
  # overload). Kept apart, so that neither hides the other; the gateway's next `202`
  # clears both. And `pause`, the shared "send nothing before T" after any refusal to be
  # retried (`Decision.pause_until`), which the next `202` clears too. And
  # `switched_off` (`at`, `id`), while entries wait for the plugin to be switched on again
  # (`Resume`). Every read-modify-write of an entry happens under {lock}.
  module Store
    # The prefix of an entry's key.
    PREFIX = "pending:"

    # The key of the last configuration problem.
    PROBLEM = "problem"

    # The key of the last refusal for a while (`Scores::LIMITS`).
    LIMIT = "limit"

    # The key of the shared pause: no post is sent before its `until`.
    PAUSE = "pause"

    # The key of the mark that the plugin was switched off (`Resume`).
    SWITCHED_OFF = "switched_off"

    # @param id [Integer] a reviewable's id.
    # @return [Hash{String => Object}, nil] its entry.
    def self.get(id)
      value = ::PluginStore.get(PLUGIN_NAME, key(id))
      value.is_a?(Hash) ? value.to_h : nil
    end

    # Writes an entry, or raises. `PluginStore.set` reports a row it did not save with
    # `false` (`ActiveRecord#save`) rather than an exception; a caller that went on would
    # answer the gateway `2xx` for a verdict it never stored (shared plugin rule F10).
    #
    # @param id [Integer] a reviewable's id.
    # @param entry [Hash{String => Object}] its new entry.
    # @return [void]
    # @raise [RuntimeError] when the row was not saved.
    def self.set(id, entry)
      return if ::PluginStore.set(PLUGIN_NAME, key(id), entry)

      raise "#{PLUGIN_NAME}: the entry of reviewable #{Integer(id)} was not saved"
    end

    # @param id [Integer] a reviewable's id.
    # @return [void]
    def self.remove(id)
      ::PluginStore.remove(PLUGIN_NAME, key(id))
    end

    # Runs a block while no other process works on the same post.
    #
    # @param id [Integer] a reviewable's id.
    # @yield the work on its entry. Never call {lock} for the same id inside it.
    # @return [Object] the block's value.
    def self.lock(id, &block)
      ::DistributedMutex.synchronize("#{PLUGIN_NAME}:#{Integer(id)}", &block)
    end

    # Changes an entry under the lock.
    #
    # @param id [Integer] a reviewable's id.
    # @yieldparam entry [Hash{String => Object}] a copy of the entry.
    # @yieldreturn [Hash, nil] the entry to store, or nil to leave it as it was.
    # @return [Hash{String => Object}, nil] the stored entry, or nil when there was none
    #   or the block kept it.
    def self.update(id)
      lock(id) do
        entry = get(id)
        next nil unless entry

        changed = yield(entry.dup)
        set(id, changed) if changed
        changed
      end
    end

    # Every entry, for the sweeper.
    #
    # @yieldparam id [Integer] the reviewable's id.
    # @yieldparam entry [Hash{String => Object}] its entry, as read (unlocked).
    # @return [void]
    def self.each_entry
      ::PluginStoreRow
        .where(plugin_name: PLUGIN_NAME)
        .where("key LIKE ?", "#{PREFIX}%")
        .find_each do |row|
          id = Integer(row.key.delete_prefix(PREFIX), 10, exception: false)
          value = ::PluginStore.cast_value(row.type_name, row.value)
          yield(id, value.to_h) if id && value.is_a?(Hash)
        end
    end

    # @return [Boolean] whether there is any entry.
    def self.entries?
      ::PluginStoreRow
        .where(plugin_name: PLUGIN_NAME)
        .where("key LIKE ?", "#{PREFIX}%")
        .exists?
    end

    # @return [Hash{String => Object}, nil] since when entries wait for the plugin to be
    #   switched on again (`at`, epoch seconds; `id`, its own for every switch-off, as two may
    #   fall in one second), or nil when none does.
    def self.switched_off
      value = ::PluginStore.get(PLUGIN_NAME, SWITCHED_OFF)
      value.is_a?(Hash) ? value.to_h : nil
    end

    # @param now [Integer] when the plugin was switched off.
    # @return [void]
    def self.record_switched_off(now)
      switch_lock { ::PluginStore.set(PLUGIN_NAME, SWITCHED_OFF, { "at" => Integer(now), "id" => ::SecureRandom.hex(8) }) }
    end

    # Forgets the mark, unless the plugin was switched off again since it was read.
    #
    # @param mark [Hash{String => Object}] {switched_off}, as the pass that is over read it.
    # @return [void]
    def self.forget_switched_off(mark)
      switch_lock { ::PluginStore.remove(PLUGIN_NAME, SWITCHED_OFF) if switched_off == mark }
    end

    # @return [Hash{String => Object}, nil] the last configuration problem: `reason`,
    #   `http`, `kod`, `at`.
    def self.problem
      value = ::PluginStore.get(PLUGIN_NAME, PROBLEM)
      value.is_a?(Hash) ? value.to_h : nil
    end

    # @param reason [String] `refused`, `unexpected` or `disallowed_address`.
    # @param http [Integer, nil] the gateway's status.
    # @param code [String, nil] the gateway's `blad.kod`, already checked for its shape.
    # @return [void]
    def self.record_problem(reason:, http:, code:)
      ::PluginStore.set(
        PLUGIN_NAME,
        PROBLEM,
        { "reason" => reason, "http" => http, "kod" => code, "at" => Time.now.to_i },
      )
    end

    # @return [Hash{String => Object}, nil] the gateway's last refusal for a while:
    #   `reason` (`daily_limit` or `overloaded`), `until` (epoch seconds), `http`, `kod`,
    #   `at`.
    def self.limit
      value = ::PluginStore.get(PLUGIN_NAME, LIMIT)
      value.is_a?(Hash) ? value.to_h : nil
    end

    # @param reason [String] `daily_limit` or `overloaded` (`Scores::LIMITS`).
    # @param until_at [Integer] epoch seconds before which the gateway accepts nothing: now
    #   plus `ponow_za_s` as the gateway gave it, never the plugin's capped pause.
    # @param http [Integer] the gateway's status.
    # @param code [String] the gateway's `blad.kod`, already checked for its shape.
    # @return [void]
    def self.record_limit(reason:, until_at:, http:, code:)
      ::PluginStore.set(
        PLUGIN_NAME,
        LIMIT,
        {
          "reason" => reason,
          "until" => Integer(until_at),
          "http" => http,
          "kod" => code,
          "at" => Time.now.to_i,
        },
      )
    end

    # @return [Hash{String => Object}, nil] the shared pause: `until` (epoch seconds before
    #   which no post is sent), `gateway` (whether `until` is the gateway's own
    #   `ponow_za_s`), `http`, `kod`, `at`.
    def self.pause
      value = ::PluginStore.get(PLUGIN_NAME, PAUSE)
      value.is_a?(Hash) ? value.to_h : nil
    end

    # Records the shared pause. A pause still in force is never shortened: a short refusal
    # of a request that was already on its way does not lift a daily limit.
    #
    # @param until_at [Integer] epoch seconds (`Decision.pause_until`).
    # @param gateway [Boolean] whether `until_at` comes from the gateway's `ponow_za_s`.
    # @param http [Integer, nil] the gateway's status (nil without an answer).
    # @param code [String, nil] the gateway's `blad.kod`, already checked for its shape.
    # @return [void]
    def self.record_pause(until_at:, gateway:, http:, code:)
      current = pause
      return if current && current["until"].is_a?(Integer) && current["until"] > until_at

      ::PluginStore.set(
        PLUGIN_NAME,
        PAUSE,
        {
          "until" => Integer(until_at),
          "gateway" => gateway == true,
          "http" => http,
          "kod" => code,
          "at" => Time.now.to_i,
        },
      )
    end

    # Forgets the shared pause and the last refusal for a while: they came for a key or a
    # gateway address the administrator has just changed (`plugin.rb`).
    #
    # @return [void]
    def self.forget_refusals
      ::PluginStore.remove(PLUGIN_NAME, PAUSE) if pause
      ::PluginStore.remove(PLUGIN_NAME, LIMIT) if limit
    end

    # Forgets the last configuration problem, the last refusal for a while and the shared
    # pause: the gateway accepted a request.
    #
    # @return [void]
    def self.clear_problem
      ::PluginStore.remove(PLUGIN_NAME, PROBLEM) if problem
      ::PluginStore.remove(PLUGIN_NAME, LIMIT) if limit
      ::PluginStore.remove(PLUGIN_NAME, PAUSE) if pause
    end

    # @param id [Integer] a reviewable's id.
    # @return [String] its entry's key.
    def self.key(id)
      "#{PREFIX}#{Integer(id)}"
    end

    def self.switch_lock(&block)
      ::DistributedMutex.synchronize("#{PLUGIN_NAME}:switch", &block)
    end

    private_class_method :key, :switch_lock
  end
end

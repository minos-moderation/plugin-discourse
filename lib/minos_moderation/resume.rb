# frozen_string_literal: true

module MinosModeration
  # Switching the plugin on again (shared plugin rule F9): what waited when it was switched
  # off is sent again as a next attempt, with a fresh time-out, instead of getting the
  # failure mode for the time the plugin was off. A verdict that was received and not
  # applied, or a support signal not raised, gets a fresh day to be.
  #
  # The mark `Store.switched_off` says since when entries wait for this. The switch writes it
  # (`setting_changed`), and so does the sweeper while the plugin is off, for a switch
  # Discourse told nobody about (a plugin upgraded while off, a value written straight into
  # the database). While the mark stands and the plugin is on, whoever comes first restarts
  # an entry before touching it: `Jobs::MinosResume`, enqueued by the switch; the sweeper,
  # before it looks for posts past their time-out; a submission, for its own post. An entry is
  # restarted once per switch, however they overlap: `resumed_for` then names the mark.
  # The mark goes once a whole pass restarted every entry; one that failed keeps it, and
  # `run` names it, so the sweeper leaves it alone until the next pass.
  #
  # A long break must not become a burst on the gateway: a pass sends {BATCH} posts at once
  # and as many every {EVERY_S} seconds after, each with its time-out counted from its own
  # turn. The shared pause (`Store.pause`) holds as ever, and a refusal that outlasts a
  # post's time-out still gives it the failure mode at once (F5c): a queue long enough to use
  # up a limit does that to its own later turns.
  module Resume
    # The name of the plugin's switch.
    SWITCH = "minos_enabled"

    # Posts of one turn, and the seconds between two turns: a full turn is well under
    # Discourse's own limit of 200 requests a minute from one address, which the verdicts'
    # deliveries count against (README, "Limit żądań").
    BATCH = 30
    EVERY_S = 60

    # @param name [Symbol, String] the setting that changed.
    # @param old_value [Object] its value before.
    # @param new_value [Object] its value now.
    # @return [void]
    def self.setting_changed(name, old_value, new_value)
      return if name.to_s != SWITCH || old_value == new_value

      if new_value == true
        # Without a mark (the switch-off was not heard) everything stored until now waited.
        Store.record_switched_off(Time.now.to_i) if Store.switched_off.nil? && Store.entries?
        ::Jobs.enqueue(:minos_resume) if Store.switched_off
      else
        Store.record_switched_off(Time.now.to_i)
      end
    rescue StandardError => e
      ::Rails.logger.warn(
        "[#{PLUGIN_NAME}] noting the plugin's switch failed (#{e.class.name}); " \
          "the sweeper does it",
      )
    end

    # Notes that the plugin is off, when the switch did not (`Jobs::MinosSweeper`).
    #
    # @param now [Integer] the clock, in seconds.
    # @return [void]
    def self.note_off(now)
      Store.record_switched_off(now) if Store.switched_off.nil?
    end

    # Restarts every entry that waited, if the plugin was switched on again. Stops as soon as
    # it is switched off once more: the mark is then a new one, for the next time.
    #
    # @param now [Integer] the clock, in seconds.
    # @return [Array<Integer>] the review items whose restart failed.
    def self.run(now = Time.now.to_i)
      mark = Store.switched_off
      return [] unless mark && Settings.enabled_now?

      failed = []
      sent = 0
      stopped = false
      Store.each_entry do |id, _entry|
        next if stopped

        done = restart(id, mark, now + ((sent / BATCH) * EVERY_S))
        stopped = true if done == :stop
        next unless done.is_a?(Hash)

        sent += 1 if done["status"] == "queued"
        enqueue(id, done, now)
      rescue StandardError => e
        failed << id
        ::Rails.logger.warn("[#{PLUGIN_NAME}] resuming reviewable #{id} failed (#{e.class.name})")
      end
      Store.forget_switched_off(mark) if failed.empty? && !stopped
      failed
    end

    # Restarts one post before its own submission looks at it (`Submission#run`).
    #
    # @param id [Integer] a reviewable's id.
    # @return [void]
    def self.entry(id)
      mark = Store.switched_off
      restart(id, mark, Time.now.to_i) if mark
    end

    # @param mark [Hash{String => Object}] `Store.switched_off`, as read by the caller.
    # @param turn [Integer] when the post is to be sent.
    # @return [Hash, Symbol, nil] the restarted entry, `:stop` when the plugin was switched
    #   off again, or nil when the entry did not wait.
    def self.restart(id, mark, turn)
      pending = ::ReviewableQueuedPost.find_by(id: id)&.pending? == true
      stop = false
      changed =
        Store.update(id) do |entry|
          # The clock before the mark is read again: a switch-off from here on is not before
          # `resumed_at`, so the next pass takes this entry again.
          now = Time.now.to_i
          stop = Store.switched_off != mark || !Settings.enabled_now?
          next nil if stop

          Decision.resumed(entry, since: mark["at"].to_i, switch: mark["id"], pending: pending, now: now, turn: turn)
        end
      stop ? :stop : changed
    end

    # @param entry [Hash{String => Object}] the restarted entry.
    # @return [void]
    def self.enqueue(id, entry, now)
      if entry["status"] != "queued"
        ::Jobs.enqueue(:minos_apply_verdict, reviewable_id: id)
      elsif entry["retry_at"] > now
        ::Jobs.enqueue_in(entry["retry_at"] - now, :minos_submit, reviewable_id: id)
      else
        ::Jobs.enqueue(:minos_submit, reviewable_id: id)
      end
    end

    private_class_method :restart, :enqueue
  end
end

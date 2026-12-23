# frozen_string_literal: true

module ::Jobs
  # Every five minutes: timeouts, lost retries, lost verdict jobs and old entries
  # (`MinosModeration::Sweep`). While the plugin is disabled only the plugin's own
  # retention runs (`Sweep.retain`: the 30-day deletion and the masked text of a verdict
  # that waited over a day); the posts it held stay in the review queue for the
  # moderators, and nothing is sent, applied or timed out. What waits then starts again once
  # the plugin is switched on (`Resume`), so the sweeper notes that it is off.
  class MinosSweeper < ::Jobs::Scheduled
    every 5.minutes

    # @param _args [Hash] unused.
    # @return [void]
    def execute(_args)
      now = Time.now.to_i
      return ::MinosModeration::Sweep.run(now) if ::MinosModeration::Settings.enabled_now?

      ::MinosModeration::Resume.note_off(now)
      ::MinosModeration::Sweep.retain(now)
    end
  end
end

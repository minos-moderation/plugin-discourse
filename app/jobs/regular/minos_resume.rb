# frozen_string_literal: true

module ::Jobs
  # Sends again what waited when the plugin was switched off (`MinosModeration::Resume`,
  # shared plugin rule F9), once it is switched on. Sidekiq never retries it: the sweeper
  # does the same before every pass, for as long as something is left.
  class MinosResume < ::Jobs::Base
    sidekiq_options retry: false

    # @param _args [Hash] unused.
    # @return [void]
    def execute(_args)
      ::MinosModeration::Resume.run
    end
  end
end

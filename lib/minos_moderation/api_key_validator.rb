# frozen_string_literal: true

module MinosModeration
  # The site setting validator of `minos_api_key` (`config/settings.yml`): another key is
  # refused while texts relayed to human review under the current key are not withdrawn
  # (shared plugin rule R7). A key withdraws only what it relayed, and a revoked or
  # replaced key can withdraw nothing: the texts would stay with the review until its
  # retention ends.
  #
  # Not locked: a forum that never relayed a text under the key, one whose withdrawal of
  # everything was confirmed since the last text left, and one whose withdrawal the gateway
  # once refused as an unknown key (`401 brak_klucza`) with no text after the last such
  # answer
  # (`ReportStore.key_locked?`). The same key again is always taken.
  #
  # Discourse resolves a setting's validator by name when it loads the settings, before
  # the plugin's code is autoloaded, so `plugin.rb` requires this file first (as core's
  # discourse-github plugin does with its validator). It reads the queues only when a value
  # is written, through constants autoloaded by then.
  class ApiKeyValidator
    # @param opts [Hash] Discourse's validator options (the setting's name).
    def initialize(opts = {})
      @opts = opts
    end

    # @param value [String] the key the administrator wants to store.
    # @return [Boolean] whether it may be stored. A queue that cannot be read refuses the
    #   change: the administrator tries again, and no withdrawal is lost meanwhile.
    def valid_value?(value)
      current = Settings.api_key
      return true if current.empty? || value.to_s.strip == current

      !ReportStore.key_locked?(Reports.fingerprint(current))
    rescue StandardError => e
      ::Rails.logger.warn("[#{PLUGIN_NAME}] checking the key's relayed texts failed (#{e.class.name})")
      false
    end

    # @return [String] the administrator's message, in Polish.
    def error_message
      ::I18n.t("minos_moderation.errors.key_relayed")
    end
  end
end

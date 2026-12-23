# frozen_string_literal: true

module MinosModeration
  # Takes the forum's consent to hand a post's text to human review back (shared plugin
  # rule R6) when the administrator switches `minos_report_consent` off: a withdrawal of
  # everything (`wszystkie: true`) is queued under the forum's key and under every other key
  # a text left under, and every waiting report loses its text. `ReportSender` sends it,
  # whatever the plugin's switch, until the gateway confirms it.
  #
  # Heard through `DiscourseEvent.on(:site_setting_changed)` directly (`plugin.rb`), not
  # through the plugin's `on`, which runs only while the plugin is enabled: a consent
  # taken back while the plugin is off is taken back too. A failure here is logged and
  # caught again by the sender's next run (`ReportSender.watch_consent`), which also
  # catches a consent switched off without the event.
  module Consent
    # @param name [Symbol, String] the setting that changed.
    # @param old_value [Object] its value before.
    # @param new_value [Object] its value now.
    # @return [void]
    def self.setting_changed(name, old_value, new_value)
      return unless name.to_s == Settings::CONSENT && on?(old_value) && !on?(new_value)

      withdraw_everything(Time.now.to_i)
    rescue StandardError => e
      ::Rails.logger.warn(
        "[#{PLUGIN_NAME}] queuing the withdrawal of consent failed (#{e.class.name}); " \
          "the next run of the report job queues it",
      )
    end

    # Queues the withdrawal of everything under the forum's key and under every key a text
    # left under, and drops the text of every waiting report. The forum's key is asked for
    # even when no text is recorded under it: a database restored from a backup may have lost
    # the record while the review kept the text (shared plugin rule R7). Such a withdrawal,
    # which covers nothing the plugin knows of, ends with its key (`ReportSender.retain`). A
    # text that leaves after this (its request claimed before) records its key as it leaves,
    # and the sender's next run queues the withdrawal then.
    #
    # @param now [Integer] the clock, in seconds.
    # @return [void]
    def self.withdraw_everything(now)
      keys = [Reports.fingerprint(Settings.api_key_now), *ReportStore.relayed.keys]
      keys.uniq.reject(&:empty?).each { |key_fp| ReportStore.withdraw(key_fp, now) }
      ReportStore.drop_texts
    end

    # @return [Boolean] whether a setting's value means "on".
    def self.on?(value)
      [true, "t", "true"].include?(value)
    end

    private_class_method :on?
  end
end

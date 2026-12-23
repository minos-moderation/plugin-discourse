# frozen_string_literal: true

module MinosModeration
  # The notice at the top of every page of the admin panel while the plugin is switched on and
  # cannot work: no usable gateway address, no key or no webhook secret (shared plugin rule
  # F8), so every new post gets the failure mode. The dashboard's checks say the same and
  # more, but only to an administrator who opens the dashboard; that is also why a withdrawal
  # of consent the gateway has not confirmed is told here (R6: loud).
  #
  # The text goes with the current user of each page to administrators only (`plugin.rb`,
  # `minos_setup_notice`), and over MessageBus when a setting of the plugin changes, so the
  # notice goes as soon as the last missing setting is there. The client part
  # (`assets/javascripts/discourse/connectors/top-notices/minos-setup-notice.gjs`) only shows
  # it. Never the key, the secret or any content.
  module SetupNotice
    # The MessageBus channel, for the `admins` group only.
    CHANNEL = "/minos-moderation/setup-notice"

    # @return [Array<Symbol>] what is missing, as keys of `minos_moderation.problems`.
    def self.missing
      found = []
      found << :invalid_url if Scores.endpoint(Settings.gateway_url).nil?
      found << :missing_key if Settings.api_key.empty?
      found << :missing_secret if Settings.webhook_secret.empty?
      found
    end

    # @return [String, nil] the notice in Polish, plain text; nil when there is none.
    def self.text
      return nil unless Settings.enabled?

      parts = []
      gaps = missing.map { |key| ::I18n.t("minos_moderation.problems.#{key}") }
      parts << ::I18n.t("minos_moderation.notice.not_ready", szczegoly: gaps.join("; ")) if gaps.any?
      withdrawals = MinosConsentProblem.withdrawals
      parts << ::I18n.t("minos_moderation.notice.withdrawal", szczegoly: withdrawals.join("; ")) if withdrawals.any?
      parts.empty? ? nil : parts.join(" ")
    rescue StandardError => e
      # A page of the admin panel never fails for the plugin's notice.
      ::Rails.logger.warn("[#{PLUGIN_NAME}] the admin panel's notice failed (#{e.class.name})")
      nil
    end

    # What a page starts with: the text, and the channel's last message id read BEFORE it. The
    # client subscribes from that id, so a change made while the page was loading, before its
    # first poll, still reaches it; from "now" on it would be lost until the next load.
    #
    # @return [Hash{Symbol => Object}] `last_id` and `text` (nil: no notice).
    def self.for_page
      last_id = ::MessageBus.last_id(CHANNEL)
      { last_id: last_id, text: text }
    end

    # Tells the open pages of the admin panel after a setting of the plugin changed.
    #
    # @param name [Symbol, String] the setting that changed.
    # @return [void]
    def self.setting_changed(name)
      return unless name.to_s.start_with?("minos_")

      ::MessageBus.publish(CHANNEL, { text: text }, group_ids: [::Group::AUTO_GROUPS[:admins]])
    end
  end
end

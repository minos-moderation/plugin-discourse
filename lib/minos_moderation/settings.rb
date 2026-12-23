# frozen_string_literal: true

module MinosModeration
  # The plugin's site settings (`config/settings.yml`), read in one place.
  #
  # The key and the webhook secret leave this module only to go where they are used: the
  # `X-Gateway-Key` header and the signature check. Nothing here logs, renders or raises
  # them.
  module Settings
    # @return [Boolean] whether the plugin moderates new posts.
    def self.enabled?
      SiteSetting.minos_enabled
    end

    # The plugin's switch as the settings' store holds it now, past this process's cache (as
    # {consent_now?}): the jobs read it, so none sends for a plugin just switched off in
    # another process, or skips its work for one just switched on.
    #
    # @return [Boolean]
    def self.enabled_now?
      stored_on?("minos_enabled")
    end

    # @return [String] the gateway's base URL as the administrator typed it.
    def self.gateway_url
      SiteSetting.minos_gateway_url.to_s.strip
    end

    # @return [String] the forum's B2B key, or an empty string when it is not set.
    def self.api_key
      SiteSetting.minos_api_key.to_s.strip
    end

    # @return [String] the key's webhook secret, or an empty string when it is not set.
    def self.webhook_secret
      SiteSetting.minos_webhook_secret.to_s.strip
    end

    # @return [String] the profile every post is assessed with (`forum_adult`, `forum_teen`).
    def self.profile
      SiteSetting.minos_profile.to_s
    end

    # @return [Integer] seconds without a verdict after which a post is treated as
    #   `nieocenione`; never under `Decision::MIN_TIMEOUT_MINUTES`, also for a value stored
    #   before that minimum (Discourse checks `min` only when a setting is written).
    def self.timeout_s
      Decision.timeout_s(SiteSetting.minos_timeout_minutes)
    end

    # The name of the consent setting (shared plugin rule R3).
    CONSENT = "minos_report_consent"

    # The key as the settings' store holds it now, past this process's cache: the report
    # sender reads it once per request, after the claim, and uses that one value for the
    # header and for the record of a relayed text (shared plugin rule R7). A key at its
    # default (none) has no row.
    #
    # @return [String] the key, or "".
    def self.api_key_now
      row = ::SiteSetting.provider.find(:minos_api_key)
      row.nil? ? "" : row.value.to_s.strip
    end

    # The consent as the settings' store holds it now, past the setting's cache in this
    # process: a consent switched off in another process a moment ago is seen here (shared
    # plugin rule R3: the consent is read when a report is sent). `SiteSetting.provider`
    # is the database in production (`SiteSettings::DbProvider#find`, a fresh query) and
    # the in-memory store in specs. A boolean is stored as "t" or "f"; a setting at its
    # default (off) has no row. The name goes as a Symbol, as `SiteSetting` itself saves it
    # (the in-memory store keys by it; the database's query takes it as text).
    #
    # @return [Boolean]
    def self.consent_now?
      stored_on?(CONSENT)
    end

    # @param name [String] a boolean setting whose default is off.
    # @return [Boolean] its value in the settings' store.
    def self.stored_on?(name)
      row = ::SiteSetting.provider.find(name.to_sym)
      !row.nil? && %w[t true].include?(row.value.to_s)
    end
    private_class_method :stored_on?

    # @return [Boolean] whether posts by moderators and administrators skip the gateway.
    def self.skip_staff?
      SiteSetting.minos_skip_staff
    end

    # The administrator's scope: which new posts the plugin holds and sends.
    #
    # @return [Hash{String => Object}] `Decision.scope_settings` of `minos_categories`,
    #   `minos_exempt_groups` and `minos_max_trust_level`.
    def self.scope
      Decision.scope_settings(
        categories: SiteSetting.minos_categories,
        exempt_groups: SiteSetting.minos_exempt_groups,
        max_trust_level: SiteSetting.minos_max_trust_level,
      )
    end

    # The settings that decide what happens to a post, in the shape `Decision` reads.
    #
    # @return [Hash{String => String}] `failure_mode`, `censored_action`, `blocked_action`.
    def self.decision
      {
        "failure_mode" => SiteSetting.minos_failure_mode.to_s,
        "censored_action" => SiteSetting.minos_censored_action.to_s,
        "blocked_action" => SiteSetting.minos_blocked_action.to_s,
      }
    end
  end
end

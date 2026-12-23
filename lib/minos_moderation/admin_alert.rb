# frozen_string_literal: true

module MinosModeration
  # Tells the forum's administrators, by a private message to the `admins` group (which
  # Discourse also e-mails by each one's preferences), that a withdrawal of consent is not
  # getting through, cannot be sent at all, or ended without a confirmation (shared plugin
  # rule R6: a failed withdrawal is loud). Core's `GroupMessage`, the idiom of its own system
  # notices, at most once a day for each of the three: the dashboard
  # (`MinosConsentProblem`) keeps the state.
  #
  # A message names the gateway's last status and code, or the setting that stands in the way:
  # never the key, its fingerprint, a text or a body. A message that cannot be sent is logged
  # by its error's class and never stops the withdrawal.
  module AdminAlert
    # The system messages' types: `system_messages.<type>` in the locales.
    WITHDRAWAL_FAILED = :minos_withdrawal_failed
    WITHDRAWAL_BLOCKED = :minos_withdrawal_blocked
    WITHDRAWAL_ENDED = :minos_withdrawal_ended

    # Seconds between two messages of the same kind.
    ONCE_PER_S = 86_400

    # @param http [Integer, nil] the gateway's last status.
    # @param code [String, nil] the gateway's last code.
    # @return [void]
    def self.withdrawal_failed(http:, code:)
      message(WITHDRAWAL_FAILED, http: (http || "-").to_s, kod: (code || "-").to_s)
    end

    # @param block [String] one of `ReportSender::BLOCKS`.
    # @return [void]
    def self.withdrawal_blocked(block)
      message(WITHDRAWAL_BLOCKED, powod: ::I18n.t("minos_moderation.withdrawal_blocks.#{block}"))
    end

    # @param code [String, nil] the gateway's last code.
    # @return [void]
    def self.withdrawal_ended(code:)
      message(WITHDRAWAL_ENDED, kod: (code || "-").to_s)
    end

    # @param type [Symbol] the system message's type.
    # @param params [Hash{Symbol => String}] what its text interpolates.
    # @return [void]
    def self.message(type, **params)
      ::GroupMessage.create(
        ::Group[:admins].name,
        type,
        limit_once_per: ONCE_PER_S,
        message_params: params,
      )
    rescue StandardError => e
      ::Rails.logger.warn(
        "[#{PLUGIN_NAME}] the administrators' message about a withdrawal failed (#{e.class.name})",
      )
    end

    private_class_method :message
  end
end

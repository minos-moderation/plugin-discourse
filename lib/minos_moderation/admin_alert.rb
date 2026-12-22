# frozen_string_literal: true

module MinosModeration
  # Tells the forum's administrators, by a private message to the `admins` group (which
  # Discourse also e-mails by each one's preferences), that a withdrawal of consent is not
  # getting through (shared plugin rule R6; the shared brief asks for a loud failure: the
  # log, the dashboard, and a message). Core's `GroupMessage`, the idiom of its own system
  # notices, at most once a day: the dashboard (`MinosConsentProblem`) keeps the state.
  #
  # The message names the gateway's last status and code only: never the key, its
  # fingerprint, a text or a body. A message that cannot be sent is logged by its error's
  # class and never stops the withdrawal.
  module AdminAlert
    # The system message's type: `system_messages.minos_withdrawal_failed` in the locales.
    WITHDRAWAL_FAILED = :minos_withdrawal_failed

    # Seconds between two messages of the same kind.
    ONCE_PER_S = 86_400

    # @param http [Integer, nil] the gateway's last status.
    # @param code [String, nil] the gateway's last code.
    # @return [void]
    def self.withdrawal_failed(http:, code:)
      ::GroupMessage.create(
        ::Group[:admins].name,
        WITHDRAWAL_FAILED,
        limit_once_per: ONCE_PER_S,
        message_params: {
          http: (http || "-").to_s,
          kod: (code || "-").to_s,
        },
      )
    rescue StandardError => e
      ::Rails.logger.warn(
        "[#{PLUGIN_NAME}] the administrators' message about a withdrawal failed (#{e.class.name})",
      )
    end
  end
end

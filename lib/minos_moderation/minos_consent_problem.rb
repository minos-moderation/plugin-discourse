# frozen_string_literal: true

module MinosModeration
  # The admin dashboard's notice about the reports of wrong verdicts and the consent (shared
  # plugin rules R4, R6, R7), whatever the plugin's switch, because a withdrawal of consent
  # is sent while it is off too:
  #
  # - a withdrawal the gateway has not confirmed yet, under the current key (with the last
  #   status and code), or one waiting for another key (the key was replaced outside the
  #   settings page), or one the gateway refused as an unknown key, which nothing can send;
  # - the last report the gateway refused as a wrong request (never sent again);
  # - a report whose consented text the review refused for good (`odrzucone`).
  #
  # So the administrator sees what is left before the key is revoked or the plugin removed.
  # Never the key, a fingerprint, a text or a body. A realtime check: it runs when the
  # dashboard loads.
  class MinosConsentProblem < ::ProblemCheck
    self.priority = "high"

    # @return [ProblemCheck::Problem, nil] the problem, or nil when there is none.
    def call
      @details = details
      @details.empty? ? no_problem : problem
    end

    private

    # @return [Array<String>] one Polish sentence fragment per thing to tell.
    def details
      found = []
      current = Reports.fingerprint(Settings.api_key)
      withdrawals = ReportStore.rows(ReportStore::WITHDRAWAL).map(&:last)
      # Only one with something to withdraw: a key no text was relayed under is no alarm.
      open = withdrawals.select { |row| row["open"] == true && ReportStore.relayed?(row["key_fp"]) }
      hopeless, sendable = open.partition { |row| ReportStore.hopeless?(row) }
      mine, others = sendable.partition { |row| row["key_fp"] == current }
      unless mine.empty?
        last = mine.max_by { |row| row["attempts"].to_i }
        found << text("withdrawal_waiting", http: last["http"] || "-", kod: last["code"] || "-")
      end
      found << text("withdrawal_other_key") unless others.empty?
      found << text("withdrawal_unknown_key") unless hopeless.empty?
      refused = ReportStore.get(ReportStore::REPORT_PROBLEM)
      if refused
        found << text("report_refused", http: refused["http"] || "-", kod: refused["kod"] || "-")
      end
      lost = ReportStore.get(ReportStore::TEXT_LOST)
      found << text("text_lost", data: day(lost["at"])) if lost
      found
    end

    # @return [String] a day, as the administrator reads it.
    def day(epoch)
      Time.at(epoch.to_i).utc.strftime("%Y-%m-%d")
    end

    def translation_data(_target = nil)
      { szczegoly: @details.join("; ") }
    end

    def text(key, **args)
      ::I18n.t("minos_moderation.consent_problems.#{key}", **args)
    end
  end
end

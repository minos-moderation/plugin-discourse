# frozen_string_literal: true

module MinosModeration
  # The admin dashboard's notice about the reports of wrong verdicts and the consent (shared
  # plugin rules R4, R6, R7), whatever the plugin's switch, because a withdrawal of consent
  # is sent while it is off too:
  #
  # - a withdrawal the gateway has not confirmed yet, under the current key (with the last
  #   status and code, or the unusable address that keeps it from going), or one waiting for
  #   another key (the key was replaced or cleared outside the settings page), or one the
  #   gateway refused as an unknown key; and the last one that ended without a confirmation;
  # - the last report the gateway refused as a wrong request (never sent again);
  # - a report whose consented text the review refused for good (`odrzucone`).
  #
  # So the administrator sees what is left before the key is revoked or the plugin removed.
  # Never the key, a fingerprint, a text or a body. A realtime check: it runs when the
  # dashboard loads.
  class MinosConsentProblem < ::ProblemCheck
    self.priority = "high"

    # What there is to tell about the withdrawals of consent.
    #
    # @return [Array<String>] one Polish sentence fragment per thing.
    def self.withdrawals
      found = []
      current = Reports.fingerprint(Settings.api_key_now)
      # Under another key, only one with something to withdraw: the rest is about to go.
      open =
        ReportStore.rows(ReportStore::WITHDRAWAL).map(&:last).select do |row|
          row["open"] == true && (row["key_fp"] == current || ReportStore.relayed?(row["key_fp"]))
        end
      mine, others = open.partition { |row| row["key_fp"] == current }
      mine.each do |row|
        found <<
          if ReportStore.hopeless?(row)
            text("withdrawal_unknown_key")
          elsif Scores.endpoint(Settings.gateway_url).nil?
            text("withdrawal_no_address")
          else
            text("withdrawal_waiting", http: row["http"] || "-", kod: row["code"] || "-")
          end
      end
      found << text("withdrawal_other_key") unless others.empty?
      ended = ReportStore.get(ReportStore::WITHDRAWAL_ENDED)
      found << text("withdrawal_ended", data: day(ended["at"])) if ended
      found
    end

    # @return [String] a day, as the administrator reads it.
    def self.day(epoch)
      Time.at(epoch.to_i).utc.strftime("%Y-%m-%d")
    end

    # @return [String] a sentence of `minos_moderation.consent_problems`.
    def self.text(key, **args)
      ::I18n.t("minos_moderation.consent_problems.#{key}", **args)
    end

    private_class_method :day, :text

    # @return [ProblemCheck::Problem, nil] the problem, or nil when there is none.
    def call
      @details = details
      @details.empty? ? no_problem : problem
    end

    private

    # @return [Array<String>] one Polish sentence fragment per thing to tell.
    def details
      found = self.class.withdrawals
      refused = ReportStore.get(ReportStore::REPORT_PROBLEM)
      if refused
        found << text("report_refused", http: refused["http"] || "-", kod: refused["kod"] || "-")
      end
      lost = ReportStore.get(ReportStore::TEXT_LOST)
      found << text("text_lost", data: day(lost["at"])) if lost
      found
    end

    def day(epoch)
      self.class.send(:day, epoch)
    end

    def translation_data(_target = nil)
      { szczegoly: @details.join("; ") }
    end

    def text(key, **args)
      self.class.send(:text, key, **args)
    end
  end
end

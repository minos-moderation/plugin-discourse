# frozen_string_literal: true

module ::Jobs
  # Every five minutes, on every site of the forum (a scheduled job runs for each database
  # of a multisite install): the reports of wrong verdicts and the withdrawals of consent
  # (`MinosModeration::ReportSender`). While the plugin is disabled the retention, the
  # consent's watch and the withdrawals still run (shared plugin rules A8, F3, R6); the
  # reports wait.
  class MinosReports < ::Jobs::Scheduled
    every 5.minutes

    # @param _args [Hash] unused.
    # @return [void]
    def execute(_args)
      ::MinosModeration::ReportSender.run(Time.now.to_i)
    end
  end
end

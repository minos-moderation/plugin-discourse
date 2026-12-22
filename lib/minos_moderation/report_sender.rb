# frozen_string_literal: true

require "digest"

module MinosModeration
  # Sends what waits in `ReportStore` (`Jobs::MinosReports`, every five minutes, on every
  # site of a multisite forum): first the plugin's own retention and the consent's watch,
  # then the withdrawals of consent whatever the switch (shared plugin rules F3, R6), then
  # the reports of wrong verdicts while the plugin is enabled (R4).
  #
  # Every request is claimed first: under `ReportStore.lock` the row is read again and
  # marked as on its way (`started_at`), so two runs that overlap never send it twice, and a
  # run that died leaves it to be sent again after `ReportStore::STALE_S`. A row found gone
  # when an answer comes back is never written again. The key is read from the settings'
  # store once per request, after its claim, and that one value goes into the header and
  # into the record of a relayed text; a key other than the one the run started with
  # releases the claim and stops the run (R7: a text is never recorded under one key and
  # sent under another).
  #
  # A report (R3, R4): marked as on its way with its text first, so a withdrawal queued from
  # then on waits for it; only then is the consent read, from the database; the text goes
  # only with the consent on NOW and while it is still the text that was assessed (its
  # digest), and the key is recorded as having relayed a text before it leaves (R7).
  # `200` is final whatever `przekazanie` says (`odrzucone` is told to the administrator);
  # `429`, `408`, any `5xx` and no answer keep the SAME report, sent again after
  # `ponow_za_s`, else after a minute doubling to an hour, and end the run; anything else
  # is a configuration error: logged by its code, told to the administrator, never resent.
  #
  # A withdrawal (R6) goes only under the key it is for, never while a report carrying a
  # text may be on its way, and ends only with a `200` that says `"wycofano": true`. The
  # same retries; a refusal that sending again cannot cure is told to the administrator
  # and tried again hourly. The log gets the status and the code, never the body, the text
  # or the key.
  module ReportSender
    # Requests of each kind one run sends at most.
    BATCH = 20

    # What ends a run's sending of a kind: an answer that asks to wait, a key replaced.
    STOPS = %i[retry stop].freeze

    # Seconds a withdrawal may wait for its confirmation before the administrators get a
    # message (`AdminAlert`); a refusal sending again cannot cure tells them at once.
    ALERT_AFTER_S = 3600

    # @param now [Integer] the clock, in seconds.
    # @return [void]
    def self.run(now = Time.now.to_i)
      step("retention") { retain(now) }
      step("consent") { watch_consent(now) }
      step("withdrawals") { send_withdrawals(now) }
      step("reports") { send_reports(now) } if Settings.enabled?
    end

    # The plugin's own retention for its report data (shared plugin rule A8), whatever the
    # switch: a report is forgotten 30 days after its decision whatever its state, a
    # confirmed withdrawal 30 days after it was confirmed, a decision's mark 30 days after
    # it was made. One open withdrawal goes without a `200`: one the gateway refused as an
    # unknown key (`401 brak_klucza`) 30 days after that FIRST refusal, because no key can
    # ever send it (the WordPress and phpBB plugins narrow R6 the same way). An open
    # withdrawal for a key with no relayed text left (and no request on its way) goes at
    # once: there is nothing to withdraw, and it would only keep a false alarm on the
    # dashboard, or wait for good for a key no longer in the settings. Every other open
    # withdrawal stays.
    #
    # @return [void]
    def self.retain(now)
      cutoff = now - ReportStore::KEEP_S
      each_row(ReportStore::REPORT) do |key, _row|
        ReportStore.lock do
          row = ReportStore.get(key)
          ReportStore.remove(key) if row && row["created_at"].to_i < cutoff
        end
      end
      each_row(ReportStore::DECISION) do |key, _row|
        ReportStore.lock do
          row = ReportStore.get(key)
          ReportStore.remove(key) if row && row["at"].to_i < cutoff
        end
      end
      each_row(ReportStore::WITHDRAWAL) { |key, _row| retain_withdrawal(key, cutoff) }
      [ReportStore::TEXT_LOST, ReportStore::REPORT_PROBLEM].each do |key|
        row = ReportStore.get(key)
        ReportStore.remove(key) if row && row["at"].to_i < cutoff
      end
    end

    # @return [void]
    def self.retain_withdrawal(key, cutoff)
      dropped = false
      ReportStore.lock do
        row = ReportStore.get(key)
        next unless row

        if row["open"] != true
          ReportStore.remove(key) if row["closed_at"].to_i < cutoff
        elsif !ReportStore.relayed?(row["key_fp"].to_s) && !ReportStore.in_flight?(row, Time.now.to_i)
          # Nothing is left to withdraw under its key: the record of relayed texts was
          # forgotten by a confirmed withdrawal, or never written.
          ReportStore.remove(key)
        elsif ReportStore.hopeless?(row) && row["refused_at"].to_i < cutoff
          ReportStore.remove(key)
          # As `ReportStore.key_locked?` reads it: a text up to that refusal is past help.
          ReportStore.forget_relayed(row["key_fp"].to_s, row["refused_at"].to_i + 1)
          dropped = true
        end
      end
      return unless dropped

      ::Rails.logger.warn(
        "[#{PLUGIN_NAME}] a withdrawal of consent the gateway refused as an unknown key " \
          "(HTTP 401, kod #{Reports::UNKNOWN_KEY}) for 30 days was dropped",
      )
    end

    # The consent's watch (R6): when the consent is off, no waiting report keeps a text;
    # a consent seen on before and off now is taken back even when Discourse's event did
    # not run (a value written straight into the database, a failed handler); and a key a
    # text left under gets a withdrawal of everything when none is open for it.
    #
    # @return [void]
    def self.watch_consent(now)
      on = Settings.consent_now?
      seen = ReportStore.consent_seen
      unless on
        ReportStore.drop_texts
        Consent.withdraw_everything(now) if seen && seen["on"] == true
        ReportStore.relayed.each_key do |key_fp|
          withdrawal = ReportStore.get("#{ReportStore::WITHDRAWAL}#{key_fp}")
          ReportStore.withdraw(key_fp, now) unless withdrawal && withdrawal["open"] == true
        end
      end
      ReportStore.record_consent_seen(on, now) if seen.nil? || seen["on"] != on
    end

    # Sends the due withdrawals under the current key, unless a report carrying a text may
    # be on its way.
    #
    # @return [void]
    def self.send_withdrawals(now)
      key_fp = Reports.fingerprint(Settings.api_key_now)
      endpoint = Scores.endpoint(Settings.gateway_url, path: Reports::WITHDRAWAL_PATH)
      return if key_fp.empty? || endpoint.nil? || ReportStore.text_in_flight?(now)

      sent = 0
      each_row(ReportStore::WITHDRAWAL) do |key, row|
        next if sent >= BATCH || row["open"] != true || row["key_fp"] != key_fp

        # Checked again under the lock a report takes to go out with a text: either that
        # report is seen on its way here, or it starts after this withdrawal did, and the
        # mark of its text outlives the withdrawal's confirmation (`forget_relayed`).
        claimed =
          claim(key, now) do |current|
            current["open"] == true && current["key_fp"] == key_fp &&
              !ReportStore.text_in_flight?(Time.now.to_i)
          end
        next unless claimed

        sent += 1
        break if STOPS.include?(send_withdrawal(key, claimed, endpoint, key_fp, now))
      end
    end

    # Sends the due reports, until an answer asks to wait.
    #
    # @return [void]
    def self.send_reports(now)
      key_fp = Reports.fingerprint(Settings.api_key_now)
      endpoint = Scores.endpoint(Settings.gateway_url, path: Reports::REPORT_PATH)
      return if key_fp.empty? || endpoint.nil?

      sent = 0
      each_row(ReportStore::REPORT) do |key, _row|
        next if sent >= BATCH

        claimed = claim(key, now, text_out: true) { true }
        next unless claimed

        sent += 1
        break if STOPS.include?(send_report(key, claimed, endpoint, key_fp, now))
      end
    end

    # The key for one request, read after its claim: the one value its header and the
    # record of its text use (R7). A key other than the run's means the administrator
    # replaced it meanwhile: the claim is released and the run stops; the next run starts
    # with the new key.
    #
    # @param key [String] the claimed row's key.
    # @param claimed [Hash] the claimed row.
    # @param run_fp [String] the fingerprint of the key the run started with.
    # @return [String, nil] the key, or nil when it changed.
    def self.request_key(key, claimed, run_fp)
      api_key = Settings.api_key_now
      return api_key if Reports.fingerprint(api_key) == run_fp

      release(key, claimed)
      log("the API key changed during the run: #{key.split(":").first} sending stopped until the next run")
      nil
    end

    # Gives a claimed row back untouched: not on its way, the attempt not counted.
    #
    # @return [void]
    def self.release(key, claimed)
      ReportStore.update(key) do |row|
        next nil unless row["started_at"].to_i == claimed["started_at"].to_i

        row.merge(
          "started_at" => 0,
          "text_out" => false,
          "attempts" => [row["attempts"].to_i - 1, 0].max,
        )
      end
    end

    # Claims a row for one request: under the lock, read again, due, not on its way in
    # another run, and then marked as on its way.
    #
    # The moment recorded is the clock at the claim, not the run's start: a run that sends
    # many requests takes a while, and the order of a text and a withdrawal is read from it.
    #
    # @param key [String] the row's key.
    # @param now [Integer] the run's clock, in seconds: what is due.
    # @param text_out [Boolean] whether to record that the request may carry the row's text.
    # @yieldparam row [Hash] the row as it is now.
    # @yieldreturn [Boolean] whether it is still one to send.
    # @return [Hash, nil] the claimed row, or nil.
    def self.claim(key, now, text_out: false)
      ReportStore.update(key) do |row|
        at = [Time.now.to_i, now].max
        next nil unless yield(row)
        next nil if row["retry_at"].to_i > now || ReportStore.in_flight?(row, at)

        claimed = row.merge("started_at" => at, "attempts" => row["attempts"].to_i + 1)
        claimed["text_out"] = !row["text"].to_s.empty? if text_out
        claimed
      end
    end

    # One report: the consent read now, the request, and what its answer means.
    #
    # @return [Symbol] `:done`, `:retry`, `:refused` or `:stop` (the key changed).
    def self.send_report(key, claimed, endpoint, key_fp, now)
      api_key = request_key(key, claimed, key_fp)
      return :stop unless api_key

      consent = Settings.consent_now?
      ready =
        ReportStore.update(key) do |row|
          text = row["text"].to_s
          usable =
            !text.empty? && consent && row["text_digest"] == ::Digest::SHA256.hexdigest(text)
          if usable
            ReportStore.mark_relayed(key_fp, [Time.now.to_i, now].max)
            row
          else
            row.merge("text" => "", "text_digest" => "", "text_out" => false)
          end
        end
      return :done unless ready

      text = ready["text"].to_s
      body =
        begin
          Reports.report_body(ready["report"], profile: ready["profile"], text: text.empty? ? nil : text)
        rescue ArgumentError
          ReportStore.lock { ReportStore.remove(key) }
          log("report #{key} is malformed and was dropped")
          return :refused
        end
      outcome = request(endpoint, api_key, body, :classify_report)
      # R6: a text counts as relayed until its request is over. A request may outlive
      # `ReportStore::STALE_S` (Net::HTTP's timeouts count per phase and per read, not for
      # the whole request), so a withdrawal may have been sent and confirmed meanwhile;
      # recorded again at the answer, the text outlives that confirmation
      # (`forget_relayed` keeps a text that left after the withdrawal started), and the
      # next run's consent watch queues the withdrawal again.
      ReportStore.lock { ReportStore.mark_relayed(key_fp, [Time.now.to_i, now].max) } unless text.empty?
      case outcome.kind
      when :counted
        report_counted(key, outcome, now)
        :done
      when :retry
        wait(key, claimed, outcome, now)
        log("report #{key} not counted, sent again later", outcome)
        :retry
      else
        ReportStore.lock { ReportStore.remove(key) }
        ReportStore.record_report_problem(http: outcome.http, code: outcome.code, now: now)
        log("report #{key} refused as a wrong request, not sent again", outcome)
        :refused
      end
    end

    # A report the gateway counted: final. The text it held goes with it.
    #
    # @return [void]
    def self.report_counted(key, outcome, now)
      ReportStore.lock { ReportStore.remove(key) }
      ReportStore.remove(ReportStore::REPORT_PROBLEM)
      return unless outcome.passage == Reports::TEXT_LOST

      ReportStore.record_text_lost(now)
      log("report #{key} counted, but the review refused its text for good")
    end

    # One withdrawal, and what its answer means.
    #
    # @return [Symbol] `:done`, `:retry`, `:refused` or `:stop` (the key changed).
    def self.send_withdrawal(key, claimed, endpoint, key_fp, now)
      api_key = request_key(key, claimed, key_fp)
      return :stop unless api_key

      outcome = request(endpoint, api_key, Reports.withdrawal_body, :classify_withdrawal)
      started = claimed["started_at"].to_i
      ReportStore.update(key) do |row|
        if row["created_at"] != claimed["created_at"]
          # Asked for again while this request was on its way: it is sent again.
          next row.merge("started_at" => 0)
        end

        case outcome.kind
        when :withdrawn
          ReportStore.forget_relayed(row["key_fp"].to_s, started)
          row.merge("open" => false, "closed_at" => now, "started_at" => 0, "http" => 200, "code" => nil)
        when :retry
          pause = Reports.backoff(claimed["attempts"].to_i, outcome.retry_in)
          row.merge(failed(row, outcome, now).merge("retry_at" => now + pause))
        else
          row.merge(failed(row, outcome, now).merge("retry_at" => now + Reports::MAX_BACKOFF_S))
        end
      end
      if outcome.kind != :withdrawn && claimed["code"] != outcome.code
        log("withdrawal of consent not confirmed, kept and sent again", outcome)
      end
      if outcome.kind == :refused ||
           (outcome.kind == :retry && now - claimed["created_at"].to_i >= ALERT_AFTER_S)
        AdminAlert.withdrawal_failed(http: outcome.http, code: outcome.code)
      end
      outcome.kind == :withdrawn ? :done : outcome.kind
    end

    # @return [Hash] the fields of a withdrawal the gateway did not confirm.
    def self.failed(row, outcome, now)
      refused_at = row["refused_at"].to_i
      if refused_at.zero? && outcome.http == 401 && outcome.code == Reports::UNKNOWN_KEY
        refused_at = now
      end
      { "started_at" => 0, "http" => outcome.http, "code" => outcome.code, "refused_at" => refused_at }
    end

    # Keeps a report the gateway did not count: the same report, later.
    #
    # @return [void]
    def self.wait(key, claimed, outcome, now)
      pause = Reports.backoff(claimed["attempts"].to_i, outcome.retry_in)
      ReportStore.update(key) do |row|
        row.merge(
          "started_at" => 0,
          "text_out" => false,
          "retry_at" => now + pause,
          "code" => outcome.code,
        )
      end
    end

    # @return [Reports::Outcome] the gateway's answer, read.
    def self.request(endpoint, api_key, body, classify)
      response = GatewayClient.new(http_class: http_class).post(endpoint, api_key, body)
      Reports.public_send(classify, response.status, response.body)
    rescue GatewayClient::TransportError => e
      Reports.classify_transport(e.kind)
    end

    # Every row of a queue, each on its own: one that fails is logged and the others go on
    # (shared plugin rule F6). The log names the queue, never the row's key: a withdrawal's
    # key carries the fingerprint of the forum's API key.
    #
    # @return [void]
    def self.each_row(prefix)
      ReportStore.rows(prefix).each do |key, row|
        yield(key, row)
      rescue StandardError => e
        ::Rails.logger.warn("[#{PLUGIN_NAME}] a row of the #{prefix.delete_suffix(":")} queue failed (#{e.class.name})")
      end
    end

    # @return [void]
    def self.step(name)
      yield
    rescue StandardError => e
      ::Rails.logger.warn("[#{PLUGIN_NAME}] the report step #{name} failed (#{e.class.name})")
    end

    # @return [Class] Discourse's SSRF-safe Net::HTTP.
    def self.http_class
      defined?(::FinalDestination::HTTP) ? ::FinalDestination::HTTP : ::Net::HTTP
    end

    def self.log(what, outcome = nil)
      suffix = outcome ? ": HTTP #{outcome.http || "-"}, kod #{outcome.code || "-"}" : ""
      ::Rails.logger.warn("[#{PLUGIN_NAME}] #{what}#{suffix}")
    end

    private_class_method :retain_withdrawal,
                         :claim,
                         :request_key,
                         :release,
                         :send_report,
                         :report_counted,
                         :send_withdrawal,
                         :failed,
                         :wait,
                         :request,
                         :each_row,
                         :step,
                         :http_class,
                         :log
  end
end

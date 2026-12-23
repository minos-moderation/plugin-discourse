# frozen_string_literal: true

require "digest"

module MinosModeration
  # Sends what waits in `ReportStore` (`Jobs::MinosReports`, every five minutes, on every
  # site of a multisite forum): first the plugin's own retention and the consent's watch,
  # then the withdrawals of consent whatever the switch (shared plugin rules F3, R6), and
  # what keeps one from being sent at all, then the reports of wrong verdicts while the
  # plugin is enabled (R4).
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
  # then on waits for it; only then are the plugin's switch and the consent read, from the
  # database: switched off meanwhile, nothing is sent and the run stops (R3); the text goes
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
  # and tried again hourly. One that cannot be sent at all (its key is not the forum's, the
  # gateway's address is unusable) is told as well, and so is one that ends without a
  # confirmation. The log gets the status and the code, never the body, the text or the key.
  module ReportSender
    # Requests of each kind one run sends at most.
    BATCH = 20

    # What ends a run's sending of a kind: an answer that asks to wait, a key replaced.
    STOPS = %i[retry stop].freeze

    # Seconds a withdrawal may wait for its confirmation before the administrators get a
    # message (`AdminAlert`); a refusal sending again cannot cure tells them at once.
    ALERT_AFTER_S = 3600

    # Why a withdrawal cannot be sent at all: the forum has another key, or none, or the
    # gateway's address is unusable (`minos_moderation.withdrawal_blocks` in the locales).
    BLOCKS = %w[other_key no_key address].freeze

    # @param now [Integer] the clock, in seconds.
    # @return [void]
    def self.run(now = Time.now.to_i)
      step("retention") { retain(now) }
      step("consent") { watch_consent(now) }
      step("blocked withdrawals") { note_blocked(now) }
      step("withdrawals") { send_withdrawals(now) }
      step("reports") { send_reports(now) } if Settings.enabled_now?
    end

    # The plugin's own retention for its report data (shared plugin rule A8), whatever the
    # switch: a report is forgotten 30 days after its decision whatever its state, a
    # confirmed withdrawal 30 days after it was confirmed, a decision's mark 30 days after
    # it was made. An open withdrawal ends without a `200` in three cases only (and never
    # with a request on its way), the last two of them loudly:
    #
    # - it covers nothing (no text is recorded as relayed under its key) and its key is no
    #   longer the forum's: at once, there is nothing to withdraw and no key to do it with;
    # - the gateway answered that it does not know the forum's key (`401 brak_klucza`), and
    #   answered so again once 30 days had passed since the FIRST such refusal. Another last
    #   answer means that a `200` may still come;
    # - its key was replaced 30 days ago: a key withdraws only what it relayed.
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
      current_fp = Reports.fingerprint(Settings.api_key_now)
      each_row(ReportStore::WITHDRAWAL) { |key, _row| retain_withdrawal(key, now, current_fp) }
      [
        ReportStore::TEXT_LOST,
        ReportStore::REPORT_PROBLEM,
        ReportStore::WITHDRAWAL_ENDED,
      ].each do |key|
        row = ReportStore.get(key)
        ReportStore.remove(key) if row && row["at"].to_i < cutoff
      end
    end

    # @return [void]
    def self.retain_withdrawal(key, now, current_fp)
      cutoff = now - ReportStore::KEEP_S
      ended = nil
      ReportStore.lock do
        row = ReportStore.get(key)
        next unless row

        if row["open"] != true
          ReportStore.remove(key) if row["closed_at"].to_i < cutoff
          next
        end
        next if ReportStore.in_flight?(row, Time.now.to_i)

        key_fp = row["key_fp"].to_s
        past_help = past_help_at(row, cutoff, current_fp)
        if key_fp != current_fp && !ReportStore.relayed?(key_fp)
          ReportStore.remove(key)
        elsif past_help
          ReportStore.remove(key)
          ReportStore.forget_relayed(key_fp, past_help + 1)
          ended = row
        end
      end
      return unless ended

      log("a withdrawal of consent ended without the gateway's confirmation after 30 days",
          Reports::Outcome.new(http: ended["http"], code: ended["code"]))
      ReportStore.record_withdrawal_ended([Time.now.to_i, now].max)
      AdminAlert.withdrawal_ended(code: ended["code"])
    end

    # Whether an open withdrawal is given up (the last two cases of {retain}), and the moment
    # up to which the texts under its key are past help: the LAST refusal of the key, so that
    # an earlier text starts no second 30 days; one that left later gets a withdrawal of its
    # own.
    #
    # @return [Integer, nil] epoch seconds, or nil when the withdrawal goes on.
    def self.past_help_at(row, cutoff, current_fp)
      if row["key_fp"] == current_fp
        waited = row["answered_at"].to_i - row["refused_at"].to_i
        row["unknown_at"].to_i if ReportStore.hopeless?(row) && waited >= ReportStore::KEEP_S
      elsif row["replaced_at"].to_i.positive? && row["replaced_at"].to_i < cutoff
        Time.now.to_i
      end
    end

    # What keeps the open withdrawals from being sent at all, noted on each: the forum has
    # another key, or none, or the gateway's address is unusable. Nothing cures that but the
    # administrator, so it is loud at once: the log (when it begins), the dashboard and a
    # message (`AdminAlert`, once a day while it lasts).
    #
    # @return [void]
    def self.note_blocked(now)
      current_fp = Reports.fingerprint(Settings.api_key_now)
      address = !Scores.endpoint(Settings.gateway_url, path: Reports::WITHDRAWAL_PATH).nil?
      each_row(ReportStore::WITHDRAWAL) do |key, seen|
        next unless seen["open"] == true

        mine = seen["key_fp"] == current_fp
        block =
          if !mine
            current_fp.empty? ? "no_key" : "other_key"
          elsif !address
            "address"
          end
        replaced_at = mine ? 0 : [seen["replaced_at"].to_i, 0].max
        replaced_at = now if !mine && replaced_at.zero?
        if seen["blocked"] != block || seen["replaced_at"].to_i != replaced_at
          ReportStore.update(key) do |row|
            row.merge("blocked" => block, "replaced_at" => replaced_at)
          end
        end
        next unless block

        log("a withdrawal of consent cannot be sent (#{block})") if seen["blocked"] != block
        AdminAlert.withdrawal_blocked(block)
      end
    end

    # The consent's watch (R6): when the consent is off, no waiting report keeps a text;
    # a consent seen on before and off now is taken back even when Discourse's event did
    # not run (a value written straight into the database, a failed handler); and a key a
    # text left under gets a withdrawal of everything when none is open for it. A key the
    # forum replaced gets one with the consent on too: the settings page refuses to replace
    # such a key (`ApiKeyValidator`), a value written straight into the database does not ask,
    # and only the old key can take back what left under it (R7).
    #
    # @return [void]
    def self.watch_consent(now)
      on = Settings.consent_now?
      seen = ReportStore.consent_seen
      unless on
        ReportStore.drop_texts
        Consent.withdraw_everything(now) if seen && seen["on"] == true
      end
      current_fp = Reports.fingerprint(Settings.api_key_now)
      ReportStore.relayed.each_key do |key_fp|
        next if on && key_fp == current_fp

        withdrawal = ReportStore.get("#{ReportStore::WITHDRAWAL}#{key_fp}")
        next if withdrawal && withdrawal["open"] == true

        ReportStore.withdraw(key_fp, now, keep_texts: on)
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
      # Without a key or an address nothing can go: `note_blocked` has said so.
      return if key_fp.empty? || endpoint.nil?
      return if ReportStore.text_in_flight?([Time.now.to_i, now].max)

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

      unless Settings.enabled_now?
        # Switched off since the run started: the report waits (F3, R3).
        release(key, claimed)
        return :stop
      end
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
      # recorded again at its end, whether an answer, a time-out or a failure, the text
      # outlives that confirmation (`forget_relayed` keeps a text that left after the
      # withdrawal started), and the withdrawal is queued again.
      unless text.empty?
        ended_at = [Time.now.to_i, now].max
        ReportStore.lock { ReportStore.mark_relayed(key_fp, ended_at) }
        if ReportStore.withdrawn_since?(key_fp, claimed["started_at"].to_i)
          ReportStore.withdraw(key_fp, ended_at, keep_texts: Settings.consent_now?)
        end
      end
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
          closed_at = [Time.now.to_i, now].max
          row.merge("open" => false, "closed_at" => closed_at, "started_at" => 0, "http" => 200, "code" => nil)
        when :retry
          pause = Reports.backoff(claimed["attempts"].to_i, outcome.retry_in)
          row.merge(failed(row, outcome, now).merge("retry_at" => now + pause))
        else
          row.merge(failed(row, outcome, now).merge("retry_at" => now + Reports::MAX_BACKOFF_S))
        end
      end
      # The first failure and every new one: not the same one every hour, and never none, as
      # a gateway that does not answer has no code to differ by.
      if outcome.kind != :withdrawn &&
           (claimed["attempts"] == 1 || claimed.values_at("http", "code") != [outcome.http, outcome.code])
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
      unknown_at = row["unknown_at"].to_i
      if outcome.http == 401 && outcome.code == Reports::UNKNOWN_KEY
        refused_at = now if refused_at.zero?
        # The clock at the answer, as a relayed text's own mark is: the two are compared.
        unknown_at = [Time.now.to_i, now].max
      end
      {
        "started_at" => 0,
        "http" => outcome.http,
        "code" => outcome.code,
        "answered_at" => now,
        "refused_at" => refused_at,
        "unknown_at" => unknown_at,
      }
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
                         :past_help_at,
                         :note_blocked,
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

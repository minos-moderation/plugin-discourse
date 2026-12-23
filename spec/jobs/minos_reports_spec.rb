# frozen_string_literal: true

# Discourse tier: needs the plugin harness (`bin/rspec plugins/minos-moderation/spec`).
# Sending the reports of wrong verdicts and the withdrawals of consent (shared plugin rules
# R3, R4, R6, R7, A8, F3), with every answer the contract names and the races the
# WordPress plugin's review found (wordpress#20). No real post: invented texts only, and
# the gateway is stubbed; `spec/lib/report_mock_gateway_spec.rb` runs the wire against
# client-php's mock.
RSpec.describe Jobs::MinosReports do
  let(:key) { "wgb2b_klucz_testowy_0000000000000000" }
  let(:key_fp) { MinosModeration::Reports.fingerprint(key) }
  let(:report_url) { "https://gateway.wergiliusz.app/api/v1/b2b/zgloszenia" }
  let(:withdrawal_url) { "https://gateway.wergiliusz.app/api/v1/b2b/zgloszenia/wycofanie" }
  let(:now) { Time.now.to_i }
  let(:text) { "Zupełnie zwyczajna odpowiedź, zablokowana przez pomyłkę." }

  before do
    SiteSetting.minos_enabled = true
    SiteSetting.minos_api_key = key
  end

  def store
    MinosModeration::ReportStore
  end

  def run(at = now)
    MinosModeration::ReportSender.run(at)
  end

  # Queues one report, as a moderator's decision does (`ModeratorDecision`).
  def queue_report(reviewable_id = 41, with_text: false, at: now)
    report = {
      "id" => "discourse:#{reviewable_id}.1",
      "wersja" => "3f0c9a41d2b7e8c5",
      "zwrocona" => {
        "kwalifikacja" => "zablokowane",
        "kategoria" => "nekanie",
      },
      "poprawna" => {
        "kwalifikacja" => "bezpieczne",
        "kategoria" => nil,
      },
    }
    store.record_decision(
      reviewable_id,
      label: "bezpieczne",
      report: report,
      profile: "forum_adult",
      text: with_text ? text : nil,
      now: at,
    )
    "report:#{reviewable_id}:1"
  end

  def counted(passage = "bez_tresci")
    { status: 200, body: { "zliczone" => true, "przekazanie" => passage }.to_json }
  end

  def refusal(status, code, wait = nil)
    error = { "kod" => code, "komunikat" => "x" }
    error["ponow_za_s"] = wait if wait
    { status: status, body: { "blad" => error }.to_json }
  end

  # The consent switched in another process: the database changes, this process's cache
  # and Discourse's event do not.
  def consent_elsewhere(on)
    SiteSetting.provider.save(:minos_report_consent, on ? "t" : "f", SiteSetting.types[:bool])
  end

  describe "a report (R4)" do
    it "is sent with the key, labels and profile only, and forgotten once counted" do
      key_name = queue_report
      sent = nil
      stub_request(:post, report_url)
        .with(headers: { "X-Gateway-Key" => key })
        .to_return do |request|
          sent = JSON.parse(request.body)
          counted
        end

      described_class.new.execute({})

      expect(sent.keys).to contain_exactly("id", "wersja", "zwrocona", "poprawna", "profil")
      expect(store.get(key_name)).to be_nil
    end

    it "keeps the SAME report after 502, 429 and 503, and sends it after ponow_za_s" do
      [refusal(502, "przekazanie_nieudane"), refusal(429, "limit_zgloszen_klucza", 30), refusal(503, "licznik_niedostepny", 60)].each do |answer|
        store.lock { store.rows(MinosModeration::ReportStore::REPORT).each { |k, _| store.remove(k) } }
        store.lock { store.rows(MinosModeration::ReportStore::DECISION).each { |k, _| store.remove(k) } }
        key_name = queue_report
        before = store.get(key_name)["report"]
        stub_request(:post, report_url).to_return(answer)

        run

        row = store.get(key_name)
        expect(row["report"]).to eq(before)
        expect(row["attempts"]).to eq(1)
        expect(row["started_at"]).to eq(0)
        expect(row["retry_at"]).to be > now
        WebMock.reset!
      end
    end

    it "takes the wait the gateway names, and sends nothing before it" do
      key_name = queue_report
      stub_request(:post, report_url).to_return(refusal(429, "limit_zgloszen_klucza", 30))
      run
      expect(store.get(key_name)["retry_at"]).to eq(now + 30)

      run(now + 10)
      expect(a_request(:post, report_url)).to have_been_made.once
      stub_request(:post, report_url).to_return(counted)
      run(now + 31)
      expect(store.get(key_name)).to be_nil
    end

    it "never sends a report the gateway refused as a wrong request again, and tells the dashboard" do
      key_name = queue_report
      stub_request(:post, report_url).to_return(refusal(400, "brak_roznicy"))
      run
      expect(store.get(key_name)).to be_nil
      expect(store.get(MinosModeration::ReportStore::REPORT_PROBLEM)).to include("http" => 400, "kod" => "brak_roznicy")
      run(now + 3600)
      expect(a_request(:post, report_url)).to have_been_made.once
    end

    it "records a text the review refused for good" do
      SiteSetting.minos_report_consent = true
      queue_report(with_text: true)
      stub_request(:post, report_url).to_return(counted("odrzucone"))
      run
      expect(store.get(MinosModeration::ReportStore::TEXT_LOST)).to include("at" => now)
    end

    it "waits while the plugin is disabled (F3)" do
      queue_report
      SiteSetting.minos_enabled = false
      run
      expect(a_request(:post, report_url)).not_to have_been_made
    end

    it "is forgotten 30 days after the decision, sent or not (A8)" do
      key_name = queue_report(at: now - 31 * 86_400)
      stub_request(:post, report_url).to_return(refusal(502, "przekazanie_nieudane"))
      run
      expect(store.get(key_name)).to be_nil
      expect(a_request(:post, report_url)).not_to have_been_made
    end
  end

  describe "the text, only with the consent on at the moment it is sent (R3)" do
    it "goes with zgoda true while the consent is on, and marks the key as having relayed" do
      SiteSetting.minos_report_consent = true
      queue_report(with_text: true)
      sent = nil
      stub_request(:post, report_url).to_return do |request|
        sent = JSON.parse(request.body)
        counted("przekazane")
      end

      run

      expect(sent.values_at("zgoda", "tekst")).to eq([true, text])
      expect(store.relayed).to have_key(key_fp)
    end

    it "does not go when the consent was switched off elsewhere after the decision" do
      SiteSetting.minos_report_consent = true
      key_name = queue_report(with_text: true)
      consent_elsewhere(false)
      sent = nil
      stub_request(:post, report_url).to_return do |request|
        sent = JSON.parse(request.body)
        counted
      end

      # Past the run's consent watch, which would drop the text first: the send itself reads.
      expect(store.get(key_name)["text"]).to eq(text)
      MinosModeration::ReportSender.send(:send_reports, now)

      expect(sent).not_to include("tekst", "zgoda")
      expect(store.relayed).to be_empty
    end

    it "is read again before EACH request: a consent switched off during the first goes for the second" do
      SiteSetting.minos_report_consent = true
      queue_report(41, with_text: true)
      queue_report(42, with_text: true)
      bodies = []
      stub_request(:post, report_url).to_return do |request|
        bodies << JSON.parse(request.body)
        consent_elsewhere(false)
        counted("przekazane")
      end

      MinosModeration::ReportSender.send(:send_reports, now)

      expect(bodies.size).to eq(2)
      expect(bodies.first["tekst"]).to eq(text)
      expect(bodies.last).not_to include("tekst")
    end

    it "does not go when the text is no longer the one recorded" do
      SiteSetting.minos_report_consent = true
      key_name = queue_report(with_text: true)
      store.set(key_name, store.get(key_name).merge("text" => "Inny tekst."))
      sent = nil
      stub_request(:post, report_url).to_return do |request|
        sent = JSON.parse(request.body)
        counted
      end
      run
      expect(sent).not_to include("tekst")
    end
  end

  describe "the claim of a queued row" do
    it "is atomic: a run that overlaps another sends nothing that run has on its way" do
      queue_report
      requests = 0
      stub_request(:post, report_url).to_return do
        requests += 1
        # A second run, while the first one's request is out.
        MinosModeration::ReportSender.send(:send_reports, now) if requests == 1
        counted
      end

      MinosModeration::ReportSender.send(:send_reports, now)

      expect(requests).to eq(1)
    end

    it "takes a request that never came back as over after a while, and sends it again" do
      key_name = queue_report
      store.set(key_name, store.get(key_name).merge("started_at" => now - 30))
      stub_request(:post, report_url).to_return(counted)
      run
      expect(a_request(:post, report_url)).not_to have_been_made

      run(now + MinosModeration::ReportStore::STALE_S)
      expect(store.get(key_name)).to be_nil
    end

    it "never writes onto a row deleted while its request was out" do
      key_name = queue_report
      stub_request(:post, report_url).to_return do
        store.lock { store.remove(key_name) }
        refusal(502, "przekazanie_nieudane")
      end
      run
      expect(store.get(key_name)).to be_nil
      expect(PluginStoreRow.where(plugin_name: MinosModeration::PLUGIN_NAME, key: key_name)).to be_empty
    end

    it "never writes onto a withdrawal deleted while its request was out" do
      store.withdraw(key_fp, now)
      withdrawal = "withdrawal:#{key_fp}"
      stub_request(:post, withdrawal_url).to_return do
        store.lock { store.remove(withdrawal) }
        refusal(502, "wycofanie_nieudane")
      end
      MinosModeration::ReportSender.send(:send_withdrawals, now)
      expect(store.get(withdrawal)).to be_nil
    end
  end

  describe "a row changed behind the lock (R5)" do
    # The lock lost (Redis restarted, the lock expired): another process writes right after
    # the row was read, before it is written.
    def meanwhile(key_name)
      row = PluginStoreRow.find_by(plugin_name: MinosModeration::PLUGIN_NAME, key: key_name)
      PluginStore.stubs(:cast_value).with do
        PluginStore.unstub(:cast_value)
        yield(row)
        true
      end.returns(JSON.parse(row.value))
    end

    it "is not taken twice: the conditional write must change exactly one row" do
      key_name = queue_report
      meanwhile(key_name) do |row|
        row.update_columns(value: JSON.parse(row.value).merge("started_at" => now, "attempts" => 1).to_json)
      end
      expect(MinosModeration::ReportSender.send(:claim, key_name, now) { true }).to be_nil
      expect(store.get(key_name)).to include("attempts" => 1)
    end

    it "is not written back when it was deleted meanwhile" do
      key_name = queue_report
      meanwhile(key_name) { |row| row.destroy }
      expect(store.update(key_name) { |row| row.merge("attempts" => 7) }).to be_nil
      expect(store.get(key_name)).to be_nil
    end
  end

  it "reads the plugin's switch before EACH report: switched off during the first, the second waits (R3)" do
    queue_report(41)
    waiting = queue_report(42)
    stub_request(:post, report_url).to_return do
      # In another process: this one's cache still says on.
      SiteSetting.provider.save(:minos_enabled, "f", SiteSetting.types[:bool])
      counted
    end
    run
    expect(a_request(:post, report_url)).to have_been_made.once
    expect(SiteSetting.minos_enabled).to eq(true)
    expect(store.get(waiting)).to include("attempts" => 0, "started_at" => 0)
  end

  describe "a key replaced during a run (R7)" do
    let(:other) { "wgb2b_klucz_inny_000000000000000000" }

    it "stops the run after the claim, and sends the text later under the new key it records" do
      SiteSetting.minos_report_consent = true
      queue_report(41)
      waiting = queue_report(42, with_text: true)
      headers = []
      bodies = []
      stub_request(:post, report_url).to_return do |request|
        headers << request.headers["X-Gateway-Key"]
        bodies << JSON.parse(request.body)
        # Nothing was relayed under the key yet, so the administrator may replace it.
        SiteSetting.minos_api_key = other if headers.size == 1
        counted("przekazane")
      end

      MinosModeration::ReportSender.send(:send_reports, now)

      expect(headers).to eq([key])
      expect(bodies.first).not_to include("tekst")
      row = store.get(waiting)
      expect(row).to include("started_at" => 0, "text_out" => false, "attempts" => 0)
      expect(store.relayed).to be_empty

      MinosModeration::ReportSender.send(:send_reports, now)

      expect(headers).to eq([key, other])
      expect(bodies.last["tekst"]).to eq(text)
      expect(store.relayed.keys).to eq([MinosModeration::Reports.fingerprint(other)])
    end

    it "gives a claimed withdrawal back when the key changed after its claim" do
      store.mark_relayed(key_fp, now - 60)
      store.withdraw(key_fp, now)
      MinosModeration::Settings.stubs(:api_key_now).returns(key).then.returns(other)
      stub_request(:post, withdrawal_url).to_return(status: 200, body: { "wycofano" => true }.to_json)

      MinosModeration::ReportSender.send(:send_withdrawals, now)

      expect(a_request(:post, withdrawal_url)).not_to have_been_made
      expect(store.get("withdrawal:#{key_fp}")).to include(
        "open" => true,
        "started_at" => 0,
        "attempts" => 0,
      )
      expect(store.relayed).to have_key(key_fp)
    end
  end

  describe "a withdrawal of consent (R6)" do
    it "is queued under the key when the consent is switched off, with every text dropped" do
      SiteSetting.minos_report_consent = true
      key_name = queue_report(with_text: true)
      store.mark_relayed(key_fp, now - 60)

      SiteSetting.minos_report_consent = false

      expect(store.get("withdrawal:#{key_fp}")).to include("open" => true)
      expect(store.get(key_name)["text"]).to eq("")
    end

    it "is queued when the consent is switched off while the plugin is disabled" do
      SiteSetting.minos_report_consent = true
      store.mark_relayed(key_fp, now - 60)
      SiteSetting.minos_enabled = false
      SiteSetting.minos_report_consent = false
      expect(store.get("withdrawal:#{key_fp}")).to include("open" => true, "key_fp" => key_fp)
    end

    it "is sent with wszystkie true and closed only on wycofano true" do
      store.mark_relayed(key_fp, now - 60)
      store.withdraw(key_fp, now)
      sent = nil
      stub_request(:post, withdrawal_url).to_return do |request|
        sent = JSON.parse(request.body)
        { status: 200, body: { "wycofano" => false }.to_json }
      end
      run
      expect(sent).to eq("wszystkie" => true)
      expect(store.get("withdrawal:#{key_fp}")).to include("open" => true)

      stub_request(:post, withdrawal_url).to_return(
        status: 200,
        body: { "wycofano" => true }.to_json,
      )
      run(now + 7200)
      expect(store.get("withdrawal:#{key_fp}")).to include("open" => false)
      expect(store.relayed).to be_empty
    end

    it "is kept after 429, 502 and 503, and sent while the plugin is disabled (F3)" do
      SiteSetting.minos_enabled = false
      store.mark_relayed(key_fp, now - 60)
      store.withdraw(key_fp, now)
      stub_request(:post, withdrawal_url).to_return(refusal(503, "wycofanie_niedostepne"))
      run
      row = store.get("withdrawal:#{key_fp}")
      expect(row).to include("open" => true, "http" => 503, "code" => "wycofanie_niedostepne")
      expect(row["retry_at"]).to be > now
    end

    it "waits while a report carrying a text may be on its way" do
      SiteSetting.minos_report_consent = true
      key_name = queue_report(with_text: true)
      store.set(key_name, store.get(key_name).merge("started_at" => now, "text_out" => true))
      store.mark_relayed(key_fp, now - 60)
      store.withdraw(key_fp, now)
      stub_request(:post, withdrawal_url).to_return(status: 200, body: { "wycofano" => true }.to_json)
      MinosModeration::ReportSender.send(:send_withdrawals, now)
      expect(a_request(:post, withdrawal_url)).not_to have_been_made
    end

    it "checks again inside its claim for a text report that started after the run's check" do
      store.mark_relayed(key_fp, now - 60)
      store.withdraw(key_fp, now)
      # The run's first look finds no text on its way; one is claimed before the
      # withdrawal's own claim, which must see it.
      MinosModeration::ReportStore.stubs(:text_in_flight?).returns(false).then.returns(true)
      stub_request(:post, withdrawal_url).to_return(status: 200, body: { "wycofano" => true }.to_json)

      MinosModeration::ReportSender.send(:send_withdrawals, now)

      expect(a_request(:post, withdrawal_url)).not_to have_been_made
      expect(store.get("withdrawal:#{key_fp}")).to include("open" => true, "started_at" => 0)
    end

    it "keeps the key marked when a text left after the withdrawal started" do
      store.withdraw(key_fp, now)
      stub_request(:post, withdrawal_url).to_return do
        store.mark_relayed(key_fp, now + 5)
        { status: 200, body: { "wycofano" => true }.to_json }
      end
      MinosModeration::ReportSender.send(:send_withdrawals, now)
      expect(store.relayed).to have_key(key_fp)
    end

    it "is sent again when a text report it overtook gets its answer after it (STALE_S passed)" do
      SiteSetting.minos_report_consent = true
      queue_report(with_text: true)
      withdrawal = "withdrawal:#{key_fp}"
      stub_request(:post, report_url).to_return do
        # Meanwhile, the request taken as over, the consent went off elsewhere and a
        # withdrawal was sent and confirmed: the record of the text is gone.
        consent_elsewhere(false)
        store.withdraw(key_fp, now)
        store.update(withdrawal) { |row| row.merge("open" => false, "closed_at" => now) }
        store.forget_relayed(key_fp, Time.now.to_i + 1000)
        counted("przekazane")
      end

      MinosModeration::ReportSender.send(:send_reports, now)
      expect(store.relayed).to have_key(key_fp)

      stub_request(:post, withdrawal_url).to_return(status: 200, body: { "wycofano" => true }.to_json)
      run(now + 300)
      expect(a_request(:post, withdrawal_url)).to have_been_made.once
      expect(store.get(withdrawal)).to include("open" => false)
      expect(store.relayed).to be_empty
    end

    it "is sent again after a report that ended without an answer after it, the consent on again or not" do
      SiteSetting.minos_report_consent = true
      queue_report(with_text: true)
      withdrawal = "withdrawal:#{key_fp}"
      stub_request(:post, report_url).to_return do
        # The withdrawal overtook the request; the administrator then consents again.
        store.withdraw(key_fp, now, keep_texts: true)
        store.update(withdrawal) { |row| row.merge("open" => false, "closed_at" => Time.now.to_i) }
        store.forget_relayed(key_fp, Time.now.to_i + 1000)
        raise Net::ReadTimeout
      end
      MinosModeration::ReportSender.send(:send_reports, now)
      expect(store.get(withdrawal)).to include("open" => true)
      expect(store.relayed).to have_key(key_fp)
    end

    it "covers a text whose run was killed while its request was out: marked before it leaves" do
      SiteSetting.minos_report_consent = true
      queue_report(with_text: true)
      stub_request(:post, report_url).to_return { raise Interrupt }
      expect { MinosModeration::ReportSender.send(:send_reports, now) }.to raise_error(Interrupt)
      expect(store.relayed).to have_key(key_fp)
    end

    it "follows a text that was sent and never answered (a text without an answer is relayed)" do
      SiteSetting.minos_report_consent = true
      queue_report(with_text: true)
      stub_request(:post, report_url).to_timeout
      run
      expect(store.relayed).to have_key(key_fp)

      SiteSetting.minos_report_consent = false
      stub_request(:post, report_url).to_return(counted)
      stub_request(:post, withdrawal_url).to_return(status: 200, body: { "wycofano" => true }.to_json)
      run(now + 300)
      expect(a_request(:post, withdrawal_url)).to have_been_made.once
      expect(store.relayed).to be_empty
    end

    it "is queued by the next run when the consent went off in the database without the event" do
      SiteSetting.minos_report_consent = true
      store.mark_relayed(key_fp, now - 60)
      run
      expect(store.consent_seen).to include("on" => true)

      consent_elsewhere(false)
      stub_request(:post, withdrawal_url).to_return(status: 200, body: { "wycofano" => true }.to_json)
      run(now + 300)

      expect(a_request(:post, withdrawal_url).with(body: { "wszystkie" => true }.to_json)).to have_been_made.once
      expect(store.consent_seen).to include("on" => false)
    end

    it "is queued by the next run for a key a text left under, when the event's handler failed" do
      store.mark_relayed(key_fp, now - 60)
      stub_request(:post, withdrawal_url).to_return(status: 200, body: { "wycofano" => true }.to_json)
      run
      expect(a_request(:post, withdrawal_url)).to have_been_made.once
      expect(store.relayed).to be_empty
    end

    it "for a key the gateway does not know is dropped 30 days after the FIRST refusal" do
      store.mark_relayed(key_fp, now - 60)
      store.withdraw(key_fp, now)
      withdrawal = "withdrawal:#{key_fp}"
      stub_request(:post, withdrawal_url).to_return(refusal(401, "brak_klucza"))

      run
      expect(store.get(withdrawal)["refused_at"]).to eq(now)
      # Refused again later, and asked for again: the first refusal still counts.
      run(now + 10 * 86_400)
      store.withdraw(key_fp, now + 20 * 86_400)
      run(now + 20 * 86_400)
      expect(store.get(withdrawal)["refused_at"]).to eq(now)

      run(now + 29 * 86_400)
      expect(store.get(withdrawal)).not_to be_nil
      # Asked once more after the 30 days, and refused the same way: that ends it.
      MinosModeration::AdminAlert.expects(:withdrawal_ended).with(code: "brak_klucza").once
      run(now + 31 * 86_400)
      expect(store.get(withdrawal)).not_to be_nil
      run(now + 31 * 86_400 + 300)
      expect(store.get(withdrawal)).to be_nil
      expect(store.relayed).to be_empty
      expect(MinosModeration::MinosConsentProblem.new.call.message).to include("bez potwierdzenia bramy")
    end

    it "does not end while the gateway's last answer means that a 200 may still come (R6)" do
      store.mark_relayed(key_fp, now - 60)
      store.withdraw(key_fp, now)
      stub_request(:post, withdrawal_url).to_return(refusal(401, "brak_klucza"))
      run
      stub_request(:post, withdrawal_url).to_return(refusal(503, "klucz_odtwarzany", 300))
      run(now + 31 * 86_400)
      run(now + 32 * 86_400)
      expect(store.get("withdrawal:#{key_fp}")).to include("open" => true, "refused_at" => now)

      stub_request(:post, withdrawal_url).to_return(status: 200, body: { "wycofano" => true }.to_json)
      run(now + 33 * 86_400)
      expect(store.get("withdrawal:#{key_fp}")).to include("open" => false)
    end

    it "does not end on an old brak_klucza when the job stood still for the 30 days" do
      store.mark_relayed(key_fp, now - 60)
      store.withdraw(key_fp, now)
      stub_request(:post, withdrawal_url).to_return(refusal(401, "brak_klucza"))
      run
      stub_request(:post, withdrawal_url).to_return(status: 200, body: { "wycofano" => true }.to_json)
      run(now + 40 * 86_400)
      expect(store.get("withdrawal:#{key_fp}")).to include("open" => false)
      expect(store.relayed).to be_empty
    end

    it "keeps the same withdrawal through the key store's 503s, and never touches the key (F11)" do
      store.mark_relayed(key_fp, now - 60)
      store.withdraw(key_fp, now)
      answers = [
        refusal(503, "magazyn_niedostepny", 30),
        refusal(503, "klucz_odtwarzany", 300),
        refusal(503, "magazyn_kluczy_nieuzgodniony", 300),
        { status: 200, body: { "wycofano" => true }.to_json },
      ]
      stub_request(:post, withdrawal_url).with(headers: { "X-Gateway-Key" => key }).to_return(*answers)
      4.times { |turn| run(now + turn * 600) }
      expect(store.get("withdrawal:#{key_fp}")).to include("open" => false, "refused_at" => 0)
      expect(SiteSetting.minos_api_key).to eq(key)
    end

    describe "whose key the forum replaced outside the settings page" do
      let(:other) { "wgb2b_klucz_inny_000000000000000000" }
      let(:other_fp) { MinosModeration::Reports.fingerprint(other) }

      def key_elsewhere(value)
        SiteSetting.provider.save(:minos_api_key, value, SiteSetting.types[:string])
      end

      it "is queued with the consent on, goes only under the old key, and keeps waiting texts" do
        SiteSetting.minos_report_consent = true
        store.mark_relayed(key_fp, now - 60)
        key_elsewhere(other)
        waiting = queue_report(with_text: true, at: now)
        SiteSetting.minos_enabled = false
        headers = []
        stub_request(:post, withdrawal_url).to_return do |request|
          headers << request.headers["X-Gateway-Key"]
          { status: 200, body: { "wycofano" => true }.to_json }
        end

        run
        expect(store.get("withdrawal:#{key_fp}")).to include(
          "open" => true,
          "blocked" => "other_key",
          "replaced_at" => now,
        )
        expect(store.get(waiting)["text"]).to eq(text)
        # The new key's own withdrawal is confirmed: the old one's stays.
        store.withdraw(other_fp, now, keep_texts: true)
        run(now + 300)
        expect(headers).to eq([other])
        expect(store.get("withdrawal:#{key_fp}")).to include("open" => true)

        key_elsewhere(key)
        run(now + 600)
        expect(headers).to eq([other, key])
        expect(store.get("withdrawal:#{key_fp}")).to include("open" => false)
      end

      it "counts the 30 days anew when the key was back in between" do
        store.mark_relayed(key_fp, now - 60)
        stub_request(:post, withdrawal_url).to_return(refusal(503, "klucz_odtwarzany", 300))
        key_elsewhere("")
        run
        key_elsewhere(key)
        run(now + 86_400)
        expect(store.get("withdrawal:#{key_fp}")).to include("blocked" => nil, "replaced_at" => 0)

        key_elsewhere("")
        run(now + (20 * 86_400))
        run(now + (31 * 86_400))
        expect(store.get("withdrawal:#{key_fp}")).to include("open" => true, "replaced_at" => now + (20 * 86_400))
      end

      it "ends unconfirmed, loudly, 30 days after the key was found gone" do
        store.mark_relayed(key_fp, now - 60)
        key_elsewhere("")
        run
        run(now + 30 * 86_400)
        expect(store.get("withdrawal:#{key_fp}")).to include("open" => true, "blocked" => "no_key")

        MinosModeration::AdminAlert.expects(:withdrawal_ended).once
        logged = []
        Rails.logger.stubs(:warn).with { |line| logged << line }
        run(now + 30 * 86_400 + 1)
        expect(store.get("withdrawal:#{key_fp}")).to be_nil
        expect(store.relayed).to be_empty
        expect(logged.join).to include("without the gateway's confirmation")
        expect(MinosModeration::MinosConsentProblem.new.call.message).to include("bez potwierdzenia bramy")
        run(now + 31 * 86_400)
        expect(store.get("withdrawal:#{key_fp}")).to be_nil
      end
    end

    describe "that cannot be sent at all" do
      before do
        store.mark_relayed(key_fp, now - 60)
        store.withdraw(key_fp, now)
      end

      def loud(block)
        MinosModeration::AdminAlert.expects(:withdrawal_blocked).with(block).at_least_once
        logged = []
        Rails.logger.stubs(:warn).with { |line| logged << line }
        run
        run(now + 300)
        expect(a_request(:post, withdrawal_url)).not_to have_been_made
        # Once for the state, not every five minutes; and nothing of the key.
        expect(logged.grep(/cannot be sent \(#{block}\)/).size).to eq(1)
        expect(logged.join).not_to include(key, key_fp)
      end

      it "says so when the gateway's address is unusable, and sends it once that is mended" do
        SiteSetting.minos_gateway_url = "http://gateway.wergiliusz.app"
        loud("address")
        expect(MinosModeration::MinosConsentProblem.new.call.message).to include("minos_gateway_url")

        SiteSetting.minos_gateway_url = "https://gateway.wergiliusz.app"
        stub_request(:post, withdrawal_url).to_return(status: 200, body: { "wycofano" => true }.to_json)
        run(now + 600)
        expect(store.get("withdrawal:#{key_fp}")).to include("open" => false, "blocked" => nil)
      end

      it "says so when the forum has no key, or another one" do
        SiteSetting.provider.save(:minos_api_key, "", SiteSetting.types[:string])
        loud("no_key")
        SiteSetting.provider.save(:minos_api_key, "wgb2b_inny", SiteSetting.types[:string])
        MinosModeration::AdminAlert.expects(:withdrawal_blocked).with("other_key").at_least_once
        run(now + 600)
        expect(store.get("withdrawal:#{key_fp}")).to include("blocked" => "other_key", "replaced_at" => now)
      end
    end

    describe "with nothing relayed under its key" do
      let(:old_fp) { MinosModeration::Reports.fingerprint("wgb2b_klucz_stary_00000000000000000") }

      it "still goes under the forum's key: a restored database may have lost the record (R7)" do
        SiteSetting.minos_enabled = false
        stub_request(:post, withdrawal_url).to_return(status: 200, body: { "wycofano" => true }.to_json)
        SiteSetting.minos_report_consent = true
        SiteSetting.minos_report_consent = false
        run
        expect(a_request(:post, withdrawal_url).with(body: { "wszystkie" => true }.to_json)).to have_been_made.once

        consent_elsewhere(true)
        run(now + 300)
        consent_elsewhere(false)
        run(now + 600)
        expect(a_request(:post, withdrawal_url)).to have_been_made.twice
        expect(MinosModeration::MinosConsentProblem.new.call).to be_nil
      end

      it "is not queued without a key" do
        SiteSetting.minos_api_key = ""
        SiteSetting.minos_report_consent = true
        SiteSetting.minos_report_consent = false
        expect(store.rows(MinosModeration::ReportStore::WITHDRAWAL)).to be_empty
      end

      it "is dropped, not kept for good, when it waits for a key no longer in the settings" do
        store.withdraw(old_fp, now)
        expect(MinosModeration::MinosConsentProblem.new.call).to be_nil

        run
        expect(store.get("withdrawal:#{old_fp}")).to be_nil
      end

      it "is kept and told while its key is the forum's, and ends with that key" do
        store.withdraw(key_fp, now)
        stub_request(:post, withdrawal_url).to_return(refusal(403, "nie_ta_powierzchnia"))
        run
        run(now + 3600)
        expect(store.get("withdrawal:#{key_fp}")).to include("open" => true, "http" => 403)
        expect(MinosModeration::MinosConsentProblem.new.call.message).to include("403")

        # Nothing is recorded as relayed, so the administrator may replace the key.
        SiteSetting.minos_api_key = "wgb2b_klucz_inny_000000000000000000"
        run(now + 7200)
        expect(store.get("withdrawal:#{key_fp}")).to be_nil
        expect(MinosModeration::MinosConsentProblem.new.call).to be_nil
      end

      it "is kept while a text is relayed under its key, however it is refused" do
        store.mark_relayed(key_fp, now - 60)
        store.withdraw(key_fp, now)
        stub_request(:post, withdrawal_url).to_return(refusal(403, "nie_ta_powierzchnia"))
        run
        run(now + 3600)
        expect(store.get("withdrawal:#{key_fp}")).to include("open" => true)
        expect(MinosModeration::MinosConsentProblem.new.call.message).to include("403")
      end
    end
  end

  describe "the administrators' message about a withdrawal not getting through" do
    before do
      store.mark_relayed(key_fp, now - 60)
      store.withdraw(key_fp, now)
    end

    def expect_message(http, code)
      GroupMessage
        .expects(:create)
        .with do |group, type, opts|
          group == Group[:admins].name && type == :minos_withdrawal_failed &&
            opts[:limit_once_per] == 86_400 &&
            opts[:message_params] == { http: http, kod: code }
        end
        .once
    end

    it "goes at once for a refusal sending again cannot cure, with status and code only" do
      expect_message("401", "brak_klucza")
      stub_request(:post, withdrawal_url).to_return(refusal(401, "brak_klucza"))
      run
    end

    it "is preceded by a line in the log for the first failure, also with no answer at all" do
      logged = []
      Rails.logger.stubs(:warn).with { |line| logged << line }
      stub_request(:post, withdrawal_url).to_timeout
      run
      run(now + 600)
      expect(logged.grep(/withdrawal of consent not confirmed/).size).to eq(1)
    end

    it "goes once the withdrawal has waited an hour, not before" do
      calls = []
      GroupMessage.stubs(:create).with { |*args| calls << args }
      stub_request(:post, withdrawal_url).to_return(refusal(503, "wycofanie_niedostepne"))
      run
      expect(calls).to be_empty

      run(now + 3600)
      expect(calls.size).to eq(1)
      expect(calls.first[2][:message_params]).to eq(http: "503", kod: "wycofanie_niedostepne")
    end

    it "never stops the withdrawal when it cannot be sent" do
      GroupMessage.stubs(:create).raises(StandardError)
      stub_request(:post, withdrawal_url).to_return(refusal(401, "brak_klucza"))
      run
      expect(store.get("withdrawal:#{key_fp}")).to include("open" => true, "http" => 401)
    end

    it "reads in Polish, with a link to the dashboard and nothing of the key" do
      body =
        I18n.t(
          "system_messages.minos_withdrawal_failed.text_body_template",
          base_url: Discourse.base_url,
          http: "502",
          kod: "wycofanie_nieudane",
        )
      expect(body).to include("HTTP 502", "wycofanie_nieudane", "#{Discourse.base_url}/admin")
      expect(body).not_to include(key, key_fp)
    end
  end

  it "sends each of its messages to the administrators, in Polish, without the key" do
    sent = []
    GroupMessage.stubs(:create).with { |*args| sent << args }
    MinosModeration::ReportSender::BLOCKS.each { |block| MinosModeration::AdminAlert.withdrawal_blocked(block) }
    MinosModeration::AdminAlert.withdrawal_ended(code: nil)
    expect(sent.map { |args| args[1] }.uniq).to eq(%i[minos_withdrawal_blocked minos_withdrawal_ended])
    sent.each do |group, type, opts|
      expect(group).to eq(Group[:admins].name)
      expect(opts[:limit_once_per]).to eq(86_400)
      body = I18n.t("system_messages.#{type}.text_body_template", base_url: "", **opts[:message_params])
      expect(body).to include("operatora usługi Minos")
      expect(body).not_to match(/%\{|translation missing/i)
    end
  end

  describe "the key field (R7)" do
    let(:other) { "wgb2b_klucz_inny_000000000000000000" }

    it "takes another key while nothing was relayed under this one, even a revoked one" do
      stub_request(:post, withdrawal_url).to_return(refusal(401, "brak_klucza"))
      run
      SiteSetting.minos_api_key = other
      expect(SiteSetting.minos_api_key).to eq(other)
    end

    it "refuses another key while relayed texts are not withdrawn, and takes it after" do
      store.mark_relayed(key_fp, now - 60)
      expect { SiteSetting.minos_api_key = other }.to raise_error(Discourse::InvalidParameters)
      expect { SiteSetting.minos_api_key = "" }.to raise_error(Discourse::InvalidParameters)
      SiteSetting.minos_api_key = key

      store.withdraw(key_fp, now)
      stub_request(:post, withdrawal_url).to_return(status: 200, body: { "wycofano" => true }.to_json)
      run(now + 1)
      SiteSetting.minos_api_key = other
      expect(SiteSetting.minos_api_key).to eq(other)
    end

    it "frees a key the gateway does not know, unless a text left under it after that answer" do
      store.mark_relayed(key_fp, now - 60)
      store.withdraw(key_fp, now)
      stub_request(:post, withdrawal_url).to_return(refusal(401, "brak_klucza"))
      run
      # A later answer of another kind does not lock it again: the first refusal was enough.
      stub_request(:post, withdrawal_url).to_return(refusal(503, "klucz_odtwarzany", 300))
      run(now + 3600)
      expect(store.get("withdrawal:#{key_fp}")).to include("http" => 503, "refused_at" => now)

      store.mark_relayed(key_fp, now + 1)
      expect { SiteSetting.minos_api_key = other }.to raise_error(Discourse::InvalidParameters)
      store.forget_relayed(key_fp, now + 2)
      store.mark_relayed(key_fp, now - 60)
      SiteSetting.minos_api_key = other
      expect(SiteSetting.minos_api_key).to eq(other)
      # And the old key's withdrawal goes on, to its end.
      run(now + 7200)
      expect(store.get("withdrawal:#{key_fp}")).to include("open" => true, "blocked" => "other_key")
    end
  end

  it "frees a revoked key at the next 401 brak_klucza after a consent switched on once more (R7)" do
    other = "wgb2b_klucz_inny_000000000000000000"
    stub_request(:post, withdrawal_url).to_return(refusal(401, "brak_klucza"))
    stub_request(:post, report_url).to_return(refusal(401, "brak_klucza"))
    store.mark_relayed(key_fp, now - 60)
    SiteSetting.minos_report_consent = true
    SiteSetting.minos_report_consent = false
    run
    expect(store.key_locked?(key_fp)).to eq(false)

    # Later, the consent on again and one more text, refused as well.
    freeze_time(Time.at(now + 7200))
    SiteSetting.minos_report_consent = true
    queue_report(43, with_text: true, at: now + 7200)
    MinosModeration::ReportSender.send(:send_reports, now + 7200)
    expect(store.key_locked?(key_fp)).to eq(true)

    freeze_time(Time.at(now + 7300))
    SiteSetting.minos_report_consent = false
    run(now + 7300)
    expect(store.key_locked?(key_fp)).to eq(false)

    # Another answer in between does not lock it again.
    stub_request(:post, withdrawal_url).to_return(refusal(503, "klucz_odtwarzany", 300))
    freeze_time(Time.at(now + 11_000))
    run(now + 11_000)
    expect(store.get("withdrawal:#{key_fp}")).to include("open" => true, "http" => 503, "refused_at" => now)
    expect(store.key_locked?(key_fp)).to eq(false)

    # The 30 days count from the first refusal, and their end covers the later text too.
    stub_request(:post, withdrawal_url).to_return(refusal(401, "brak_klucza"))
    [31 * 86_400, (31 * 86_400) + 300].each do |later|
      freeze_time(Time.at(now + later))
      run(now + later)
    end
    expect(store.rows(MinosModeration::ReportStore::WITHDRAWAL)).to be_empty
    expect(store.relayed).to be_empty

    SiteSetting.minos_api_key = other
    expect(SiteSetting.minos_api_key).to eq(other)
  end

  describe "a multisite forum" do
    it "runs on every site's database, so every site withdraws its own consent" do
      RailsMultisite::ConnectionManagement.stubs(:all_dbs).returns(%w[default second])
      RailsMultisite::ConnectionManagement.expects(:with_connection).with("default").yields
      RailsMultisite::ConnectionManagement.expects(:with_connection).with("second").yields
      MinosModeration::ReportSender.expects(:run).twice

      described_class.new.perform({})
    end
  end

  describe "the dashboard (R6, R7)" do
    it "names a withdrawal waiting for the gateway, without the key" do
      store.mark_relayed(key_fp, now - 60)
      store.withdraw(key_fp, now)
      stub_request(:post, withdrawal_url).to_return(refusal(502, "wycofanie_nieudane"))
      run
      message = MinosModeration::MinosConsentProblem.new.call.message
      expect(message).to include("502", "wycofanie_nieudane")
      expect(message).not_to include(key, key_fp)
    end

    it "is registered, and quiet when nothing waits, whatever the plugin's switch" do
      expect(ProblemCheck.checks.map(&:identifier)).to include(:minos_consent_problem)
      expect(MinosModeration::MinosConsentProblem.new.call).to be_nil
      SiteSetting.minos_enabled = false
      store.mark_relayed(key_fp, now - 60)
      store.withdraw(key_fp, now)
      expect(MinosModeration::MinosConsentProblem.new.call).not_to be_nil
    end
  end

  it "never logs the key's fingerprint when a withdrawal's row fails" do
    store.mark_relayed(key_fp, now - 60)
    store.withdraw(key_fp, now)
    MinosModeration::ReportSender.stubs(:retain_withdrawal).raises(StandardError)
    MinosModeration::ReportSender.stubs(:claim).raises(StandardError)
    logged = []
    Rails.logger.stubs(:warn).with { |line| logged << line }
    run
    expect(logged.join).to include("withdrawal queue failed (StandardError)")
    expect(logged.join).not_to include(key_fp)
  end

  it "never logs a text, a body or the key" do
    SiteSetting.minos_report_consent = true
    queue_report(with_text: true)
    store.withdraw("0" * 64, now)
    stub_request(:post, report_url).to_return(refusal(400, "brak_tekstu"))
    logged = []
    Rails.logger.stubs(:warn).with { |line| logged << line }
    run
    expect(logged.join).not_to include(text, key, key_fp)
  end
end

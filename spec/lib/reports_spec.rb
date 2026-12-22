# frozen_string_literal: true

require "json"
require_relative "../../lib/minos_moderation/reports" unless defined?(MinosModeration::Reports)

# The report routes' wire (shared plugin rules R1-R6 of client-php's
# `docs/plugin-behaviour.md`, the contract's `POST /api/v1/b2b/zgloszenia` and
# `…/wycofanie`): what a moderator's decision reports, the bodies, and every answer.
RSpec.describe "MinosModeration::Reports" do
  subject(:reports) { MinosModeration::Reports }

  def verdict(qualification, extra = {})
    {
      "id" => "discourse:12.2",
      "status" => "ocenione",
      "kwalifikacja" => qualification,
      "kategorie" => %w[wulgaryzmy nekanie],
      "wersja" => "3f0c9a41d2b7e8c5",
      "wsparcie" => false,
    }.merge(extra)
  end

  describe "what a moderator's decision reports (R1, R2)" do
    it "reports restoring a blocked post with the gateway's labels and the item id it used" do
      report = reports.report_for(verdict("zablokowane"), label: "bezpieczne")
      expect(report).to eq(
        "id" => "discourse:12.2",
        "wersja" => "3f0c9a41d2b7e8c5",
        "zwrocona" => {
          "kwalifikacja" => "zablokowane",
          "kategoria" => "nekanie",
        },
        "poprawna" => {
          "kwalifikacja" => "bezpieczne",
          "kategoria" => nil,
        },
      )
    end

    it "reports hiding a post the gateway let through, safe or masked" do
      %w[bezpieczne ocenzurowane].each do |given|
        report = reports.report_for(verdict(given), label: "zablokowane")
        expect(report.dig("zwrocona", "kwalifikacja")).to eq(given)
        expect(report.dig("poprawna", "kwalifikacja")).to eq("zablokowane")
      end
    end

    it "reports nothing for a decision that agrees with the verdict" do
      expect(reports.report_for(verdict("zablokowane"), label: "zablokowane")).to be_nil
      expect(reports.report_for(verdict("bezpieczne"), label: "bezpieczne")).to be_nil
      # A masked post approved is no report: R1 names only a restored block and a hide.
      expect(reports.report_for(verdict("ocenzurowane"), label: "bezpieczne")).to be_nil
    end

    it "reports nothing for a post without a verdict" do
      expect(reports.report_for(nil, label: "bezpieczne")).to be_nil
      unassessed = { "id" => "discourse:12.1", "status" => "nieocenione", "kwalifikacja" => nil }
      expect(reports.report_for(unassessed, label: "zablokowane")).to be_nil
      unknown = verdict("cos_nowego")
      expect(reports.report_for(unknown, label: "zablokowane")).to be_nil
    end

    it "does not report hiding a post whose beginning alone was assessed (S4a), but does its restore" do
      expect(reports.report_for(verdict("bezpieczne"), label: "zablokowane", truncated: true)).to be_nil
      restored = reports.report_for(verdict("zablokowane"), label: "bezpieczne", truncated: true)
      expect(restored).not_to be_nil
    end

    it "sends a null wersja and a null kategoria when the verdict had none" do
      report =
        reports.report_for(
          verdict("zablokowane", "wersja" => nil, "kategorie" => []),
          label: "bezpieczne",
        )
      expect(report["wersja"]).to be_nil
      expect(report.dig("zwrocona", "kategoria")).to be_nil
    end
  end

  describe "the report's body (R2, R3)" do
    let(:report) { reports.report_for(verdict("zablokowane"), label: "bezpieczne") }

    it "carries labels, numbers and the profile only, without a text" do
      body = JSON.parse(reports.report_body(report, profile: "forum_teen"))
      expect(body.keys).to contain_exactly("id", "wersja", "zwrocona", "poprawna", "profil")
      expect(body["profil"]).to eq("forum_teen")
    end

    it "carries the text with zgoda true only when it is handed over" do
      body = JSON.parse(reports.report_body(report, profile: "forum_adult", text: "Treść oceniona."))
      expect(body.values_at("zgoda", "tekst")).to eq([true, "Treść oceniona."])
    end

    it "never carries a blank or an over-long text" do
      ["", "   ", "x" * 3001].each do |text|
        body = JSON.parse(reports.report_body(report, profile: "forum_adult", text: text))
        expect(body).not_to include("zgoda", "tekst")
      end
    end

    it "never carries a text when only the category would change" do
      same = report.merge("poprawna" => { "kwalifikacja" => "zablokowane", "kategoria" => "spam" })
      body = JSON.parse(reports.report_body(same, profile: "forum_adult", text: "Treść."))
      expect(body).not_to include("tekst")
    end

    it "refuses a report that is not a report" do
      expect { reports.report_body({ "id" => "x y" }, profile: "forum_adult") }.to raise_error(
        ArgumentError,
      )
      same = report.merge("poprawna" => report["zwrocona"])
      expect { reports.report_body(same, profile: "forum_adult") }.to raise_error(ArgumentError)
    end
  end

  describe "the withdrawal's body (R6)" do
    it "is everything, or one item id, never both" do
      expect(JSON.parse(reports.withdrawal_body)).to eq("wszystkie" => true)
      expect(JSON.parse(reports.withdrawal_body("discourse:12.2"))).to eq("id" => "discourse:12.2")
      expect { reports.withdrawal_body("nie wolno") }.to raise_error(ArgumentError)
    end
  end

  describe "the answer to a report (R4)" do
    def read(status, body = nil)
      reports.classify_report(status, body && JSON.generate(body))
    end

    it "takes a 200 as final whatever przekazanie says, and names a lost text" do
      %w[przekazane bez_tresci wylaczone odrzucone].each do |passage|
        outcome = read(200, { "zliczone" => true, "przekazanie" => passage })
        expect([outcome.kind, outcome.passage]).to eq([:counted, passage])
      end
      expect(read(200, "nie json").kind).to eq(:counted)
    end

    it "sends the same report again after 502, 429, 503, 408, another 2xx, with ponow_za_s" do
      [
        [502, "przekazanie_nieudane", nil],
        [429, "limit_zgloszen_klucza", 30],
        [503, "licznik_niedostepny", 5],
        [503, "klucz_odtwarzany", 300],
        [500, nil, nil],
        [408, nil, nil],
        [202, nil, nil],
      ].each do |status, code, wait|
        error = { "kod" => code, "komunikat" => "x" }
        error["ponow_za_s"] = wait if wait
        outcome = read(status, { "blad" => error })
        expect([outcome.kind, outcome.code, outcome.retry_in]).to eq([:retry, code, wait])
      end
    end

    it "takes any other answer as a wrong request, never sent again" do
      [[400, "brak_roznicy"], [401, "brak_klucza"], [403, "profil_niedozwolony"], [413, "za_duze_zadanie"], [302, nil]].each do |status, code|
        outcome = read(status, { "blad" => { "kod" => code } })
        expect([outcome.kind, outcome.code]).to eq([:refused, code])
      end
    end
  end

  describe "the answer to a withdrawal (R6)" do
    def read(status, body)
      reports.classify_withdrawal(status, body.is_a?(String) ? body : JSON.generate(body))
    end

    it "is confirmed only by a 200 that says wycofano true" do
      expect(read(200, { "wycofano" => true }).kind).to eq(:withdrawn)
      [{ "wycofano" => false }, {}, "<html>ok</html>", { "wycofano" => "true" }].each do |body|
        expect(read(200, body).kind).to eq(:retry), body.inspect
      end
    end

    it "keeps the consent standing after 429, 502, 503 and 5xx, with ponow_za_s" do
      [[429, "limit_wycofan_klucza", 30], [502, "wycofanie_nieudane", nil], [503, "wycofanie_niedostepne", nil]].each do |status, code, wait|
        error = { "kod" => code }
        error["ponow_za_s"] = wait if wait
        outcome = read(status, { "blad" => error })
        expect([outcome.kind, outcome.code, outcome.retry_in]).to eq([:retry, code, wait])
      end
    end

    it "names a refusal sending again cannot cure, with its code" do
      outcome = read(401, { "blad" => { "kod" => "brak_klucza" } })
      expect([outcome.kind, outcome.http, outcome.code]).to eq([:refused, 401, "brak_klucza"])
    end
  end

  describe "the pause before the same request again (R4)" do
    it "takes ponow_za_s, at most a day, else a minute doubling to an hour" do
      expect(reports.backoff(1, 30)).to eq(30)
      expect(reports.backoff(1, 10_000_000)).to eq(86_400)
      expect((1..8).map { |attempt| reports.backoff(attempt) }).to eq(
        [60, 120, 240, 480, 960, 1920, 3600, 3600],
      )
    end
  end

  describe "a key's fingerprint" do
    it "is the key's SHA-256, never the key, and empty for no key" do
      key = "wgb2b_klucz_testowy_0000000000000000"
      expect(reports.fingerprint(key)).to match(/\A\h{64}\z/)
      expect(reports.fingerprint(key)).not_to include(key)
      expect(reports.fingerprint(" #{key} ")).to eq(reports.fingerprint(key))
      expect(reports.fingerprint("")).to eq("")
    end
  end

  describe "no transport answer" do
    it "is retried, unless Discourse refused the address as private" do
      expect(reports.classify_transport("Net::OpenTimeout").kind).to eq(:retry)
      expect(reports.classify_transport("FinalDestination::SSRFDetector::DisallowedIpError").kind).to eq(:refused)
    end
  end
end

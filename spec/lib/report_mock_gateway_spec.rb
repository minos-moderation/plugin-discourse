# frozen_string_literal: true

require "fileutils"
require "json"
require "net/http"
require "socket"
require "tmpdir"
%w[scores reports gateway_client].each do |name|
  constant = name.split("_").map(&:capitalize).join
  unless defined?(MinosModeration) && MinosModeration.const_defined?(constant, false)
    require_relative "../../lib/minos_moderation/#{name}"
  end
end

# The plugin's report wire against the mock gateway of `minos-moderation/client-php` 0.3.0,
# over real HTTP (shared plugin rules R2-R6): a report's body passes the mock's checks, a
# consented text reaches the mock's stand-in for the review and a withdrawal of everything
# takes it back from there, and the mock's refusals read as the contract says. No post:
# invented texts only.
#
# The report routes came with client-php 0.3.0. CI's checkout is pinned to v0.2.0 until the
# pin moves (`.github/workflows/tests.yml`); on such a checkout the routes are not there,
# and the one example that runs then checks that the compliance table still says R1-R7
# wait for that move. Needs MINOS_CLIENT_PHP and `php`, as `mock_gateway_spec.rb`.
RSpec.describe "The plugin's reports against the mock gateway" do
  def self.client_php
    ENV.fetch("MINOS_CLIENT_PHP", "")
  end

  def self.report_routes?
    !client_php.empty? && File.exist?(File.join(client_php, "mock-gateway/src/Relayed.php"))
  end

  if report_routes?
    before(:all) do
      @dir = ENV.fetch("MINOS_CLIENT_PHP")
      @key = "wgb2b_atrapa_minos_0000000000000000"
      @data = Dir.mktmpdir("minos-mock-reports")
      @api = start_mock({ "MINOS_MOCK_DATA_DIR" => @data })
    end

    after(:all) do
      stop_mock(@api)
      FileUtils.remove_entry(@data) if @data
    end

    def start_mock(env)
      probe = TCPServer.new("127.0.0.1", 0)
      port = probe.addr[1]
      probe.close
      pid =
        Process.spawn(
          env,
          "php",
          "-S",
          "127.0.0.1:#{port}",
          "-t",
          File.join(@dir, "mock-gateway/public"),
          out: File::NULL,
          err: File::NULL,
        )
      deadline = Time.now + 10
      begin
        TCPSocket.new("127.0.0.1", port).close
      rescue SystemCallError
        raise "the mock gateway did not start" if Time.now > deadline

        sleep(0.1)
        retry
      end
      { pid: pid, base: "http://127.0.0.1:#{port}" }
    end

    def stop_mock(api)
      return unless api

      Process.kill("TERM", api[:pid])
      Process.wait(api[:pid])
    end

    def call_mock(api, path, body, key: @key, force: nil)
      uri = MinosModeration::Scores.endpoint(api[:base], path: path)
      if force
        request = Net::HTTP::Post.new(uri.request_uri)
        request["Content-Type"] = "application/json"
        request["X-Gateway-Key"] = key
        request["X-Minos-Mock-Error"] = force
        request.body = body
        answer = Net::HTTP.start(uri.host, uri.port) { |http| http.request(request) }
        return [answer.code.to_i, answer.body]
      end
      response = MinosModeration::GatewayClient.new.post(uri, key, body)
      [response.status, response.body]
    end

    def relayed
      path = File.join(@data, "relayed.json")
      File.exist?(path) ? JSON.parse(File.read(path)) : {}
    end

    def report(item, from: "zablokowane", to: "bezpieczne")
      verdict = {
        "id" => item,
        "status" => "ocenione",
        "kwalifikacja" => from,
        "kategorie" => from == "zablokowane" ? ["nekanie"] : [],
        "wersja" => "3f0c9a41d2b7e8c5",
      }
      MinosModeration::Reports.report_for(verdict, label: to)
    end

    it "counts a report without a text, and relays a consented text to the review (R2, R3, R4)" do
      body = MinosModeration::Reports.report_body(report("discourse:501.1"), profile: "forum_adult")
      status, answer = call_mock(@api, MinosModeration::Reports::REPORT_PATH, body)
      outcome = MinosModeration::Reports.classify_report(status, answer)
      expect([outcome.kind, outcome.passage]).to eq([:counted, "bez_tresci"])
      expect(relayed).not_to have_key("discourse:501.1")

      text = "Zupełnie zwyczajna odpowiedź, zablokowana przez pomyłkę."
      body =
        MinosModeration::Reports.report_body(
          report("discourse:502.1"),
          profile: "forum_adult",
          text: text,
        )
      outcome =
        MinosModeration::Reports.classify_report(
          *call_mock(@api, MinosModeration::Reports::REPORT_PATH, body),
        )
      expect([outcome.kind, outcome.passage]).to eq([:counted, "przekazane"])
      expect(relayed["discourse:502.1"]).to eq(text)
    end

    it "takes every relayed text back with a withdrawal of everything, confirmed (R6)" do
      body =
        MinosModeration::Reports.report_body(
          report("discourse:503.1", from: "bezpieczne", to: "zablokowane"),
          profile: "forum_adult",
          text: "Tekst do wycofania.",
        )
      call_mock(@api, MinosModeration::Reports::REPORT_PATH, body)
      expect(relayed).to have_key("discourse:503.1")

      status, answer =
        call_mock(@api, MinosModeration::Reports::WITHDRAWAL_PATH, MinosModeration::Reports.withdrawal_body)
      expect(MinosModeration::Reports.classify_withdrawal(status, answer).kind).to eq(:withdrawn)
      expect(relayed).to be_empty
    end

    it "reads the mock's refusals of a report as the contract says (R4)" do
      {
        "przekazanie_nieudane" => :retry,
        "limit_zgloszen_klucza" => :retry,
        "licznik_niedostepny" => :retry,
        "brak_roznicy" => :refused,
        "tekst_bez_zmiany_kwalifikacji" => :refused,
      }.each do |code, kind|
        status, answer = call_mock(@api, MinosModeration::Reports::REPORT_PATH, "{}", force: code)
        outcome = MinosModeration::Reports.classify_report(status, answer)
        expect([outcome.kind, outcome.code]).to eq([kind, code])
      end
    end

    it "keeps a withdrawal the mock does not confirm, and names an unknown key (R6, R7)" do
      %w[wycofanie_nieudane limit_wycofan_klucza wycofanie_niedostepne licznik_niedostepny].each do |code|
        status, answer =
          call_mock(
            @api,
            MinosModeration::Reports::WITHDRAWAL_PATH,
            MinosModeration::Reports.withdrawal_body,
            force: code,
          )
        outcome = MinosModeration::Reports.classify_withdrawal(status, answer)
        expect([outcome.kind, outcome.code]).to eq([:retry, code])
      end
      status, answer =
        call_mock(
          @api,
          MinosModeration::Reports::WITHDRAWAL_PATH,
          MinosModeration::Reports.withdrawal_body,
          key: "wgb2b_zly_klucz",
        )
      outcome = MinosModeration::Reports.classify_withdrawal(status, answer)
      expect([outcome.kind, outcome.http, outcome.code]).to eq([:refused, 401, "brak_klucza"])
    end

    it "tells a text the review refused for good from one it took (R4)" do
      data = Dir.mktmpdir("minos-mock-refused")
      api = start_mock({ "MINOS_MOCK_DATA_DIR" => data, "MINOS_MOCK_RELAY" => "odrzucone" })
      body =
        MinosModeration::Reports.report_body(
          report("discourse:504.1"),
          profile: "forum_adult",
          text: "Tekst, którego recenzja nie przyjmie.",
        )
      outcome =
        MinosModeration::Reports.classify_report(*call_mock(api, MinosModeration::Reports::REPORT_PATH, body))
      expect([outcome.kind, outcome.passage]).to eq([:counted, "odrzucone"])
    ensure
      stop_mock(api)
      FileUtils.remove_entry(data) if data
    end
  else
    it "waits for a client-php checkout with the report routes, and the compliance table says so" do
      if client_php_required?
        docs = File.read(File.expand_path("../../docs/development.md", __dir__), encoding: "UTF-8")
        waiting = docs[/^## Shared plugin rules after the pinned version\n(.*?)(?=^## )/m, 1].to_s
        %w[R1 R2 R3 R4 R5 R6 R7].each do |rule|
          expect(waiting).to match(/^\| `#{rule}` \|/), "#{rule} has no waiting row"
        end
      else
        skip "MINOS_CLIENT_PHP is not set: no mock gateway to run"
      end
    end

    def client_php_required?
      !ENV.fetch("MINOS_CLIENT_PHP", "").empty? || ENV["MINOS_REQUIRE_MOCK_GATEWAY"] == "1"
    end
  end
end

# frozen_string_literal: true

require "digest"
require "json"

module MinosModeration
  # The client side of the gateway's report routes: `POST /api/v1/b2b/zgloszenia` (a
  # moderator says a verdict was wrong) and `POST /api/v1/b2b/zgloszenia/wycofanie` (the
  # forum takes its consent back), by the shared plugin rules R1-R6 of client-php's
  # `docs/plugin-behaviour.md`.
  #
  # What a moderator's decision means for a verdict ({report_for}), the request bodies, and
  # the reading of every answer ({classify_report}, {classify_withdrawal}). A report carries
  # the item id the verdict was for, the verdict's `wersja`, the two labels and the profile;
  # the post's text only when the caller hands it over, which it does only behind the
  # forum's consent, and only when the two labels differ in `kwalifikacja`. Never an author,
  # a moderator, an e-mail, an IP address or a user id: {report_body} takes none.
  #
  # Plain Ruby: no Rails, so the standalone tier runs it without Discourse.
  module Reports
    # The routes, relative to the gateway's base URL.
    REPORT_PATH = "/api/v1/b2b/zgloszenia"
    WITHDRAWAL_PATH = "/api/v1/b2b/zgloszenia/wycofanie"

    # The labels a report may name.
    SAFE = "bezpieczne"
    CENSORED = "ocenzurowane"
    BLOCKED = "zablokowane"
    LABELS = [SAFE, CENSORED, BLOCKED].freeze

    # What `przekazanie` may say in a `200`; `odrzucone` is the one the administrator is
    # told about (the consented text is lost, and never sent again).
    PASSAGES = %w[przekazane bez_tresci wylaczone odrzucone].freeze
    TEXT_LOST = "odrzucone"

    # The gateway's code for a key it does not know: such a key can withdraw nothing.
    UNKNOWN_KEY = "brak_klucza"

    # An item id and a verdict's `wersja`, as the contract allows them.
    ITEM_ID = /\A[A-Za-z0-9._:-]{1,64}\z/
    VERSION = /\A[0-9a-f]{16}\z/

    # The contract's limit for `tekst`, in characters.
    MAX_CHARS = 3000

    # The first pause without `ponow_za_s`, doubling per attempt up to {MAX_BACKOFF_S}
    # (shared plugin rule R4: a minute, doubling, at most an hour).
    FIRST_BACKOFF_S = 60
    MAX_BACKOFF_S = 3600

    # The longest `ponow_za_s` taken as it is: a malformed answer never stops a queue for
    # longer than a day.
    MAX_RETRY_IN_S = 86_400

    # A gateway error code, as the contract spells them. Anything else is not kept.
    CODE = /\A[a-z0-9_]{1,64}\z/

    # What an answer means: `kind` is `:counted` (a report's `200`, final), `:withdrawn` (a
    # withdrawal's `200` with `wycofano: true`, final), `:retry` (the same request again,
    # after `retry_in` seconds or a backoff) or `:refused` (a wrong request: a report is
    # never sent again; a withdrawal stays queued and is tried hourly). `passage` is the
    # report's `przekazanie`, when it is one of {PASSAGES}.
    Outcome = Struct.new(:kind, :http, :code, :retry_in, :passage, keyword_init: true)

    # The report a moderator's decision makes about a verdict (shared plugin rules R1, R2):
    # restoring a post the gateway blocked (`zablokowane` → `bezpieczne`), or hiding one it
    # let through (`bezpieczne` or `ocenzurowane` → `zablokowane`). Nothing for a post
    # without a verdict, for a decision that agrees with it, or for hiding a post longer
    # than 3000 characters (S4a: the gateway assessed its beginning only, which is no
    # verdict on the post); restoring such a post the gateway blocked is a report.
    #
    # @param verdict [Hash{String => Object}, nil] the verdict as the plugin keeps it
    #   (`WebhookPayload.parse` without `ocenzurowany`): `id`, `status`, `kwalifikacja`,
    #   `kategorie`, `wersja`.
    # @param label [String] what the moderator's decision means: {SAFE} or {BLOCKED}.
    # @param truncated [Boolean] whether the post was longer than the text sent for it.
    # @return [Hash{String => Object}, nil] `id`, `wersja` (nil when the verdict had none),
    #   `zwrocona` and `poprawna` (`kwalifikacja`, `kategoria`), or nil for no report.
    def self.report_for(verdict, label:, truncated: false)
      return nil unless verdict.is_a?(Hash) && verdict["status"] == "ocenione"

      given = verdict["kwalifikacja"]
      return nil unless LABELS.include?(given) && ITEM_ID.match?(verdict["id"].to_s)

      reportable =
        case label
        when SAFE
          given == BLOCKED
        when BLOCKED
          given != BLOCKED && truncated != true
        else
          false
        end
      return nil unless reportable

      version = verdict["wersja"]
      {
        "id" => verdict["id"],
        "wersja" => version.is_a?(String) && VERSION.match?(version) ? version : nil,
        "zwrocona" => {
          "kwalifikacja" => given,
          "kategoria" => first_category(verdict["kategorie"]),
        },
        "poprawna" => {
          "kwalifikacja" => label,
          "kategoria" => nil,
        },
      }
    end

    # @param categories [Array<String>, nil] a verdict's `kategorie`.
    # @return [String, nil] the first one in the sorted list (R2), or nil.
    def self.first_category(categories)
      Array(categories).select { |category| category.is_a?(String) && !category.empty? }.min
    end

    # The JSON body of one report.
    #
    # @param report [Hash{String => Object}] {report_for}'s result, as stored.
    # @param profile [String] the profile the post was assessed on.
    # @param text [String, nil] the text that was assessed, only when the forum's consent
    #   is on NOW (R3); nil or empty for none.
    # @return [String] the body: with `zgoda: true` and `tekst` only for a text of 1 to
    #   {MAX_CHARS} characters and a report that changes `kwalifikacja`.
    # @raise [ArgumentError] on a report that is not {report_for}'s shape.
    def self.report_body(report, profile:, text: nil)
      raise ArgumentError, "malformed report" unless report_shape?(report)

      body = {
        "id" => report["id"],
        "wersja" => report["wersja"],
        "zwrocona" => label_of(report["zwrocona"]),
        "poprawna" => label_of(report["poprawna"]),
        "profil" => profile.to_s,
      }
      if text_allowed?(report, text)
        body["zgoda"] = true
        body["tekst"] = text
      end
      JSON.generate(body)
    end

    # Whether a report may carry a text: a non-blank one within {MAX_CHARS} characters, for
    # a report whose two labels differ in `kwalifikacja` (the contract refuses it otherwise).
    #
    # @return [Boolean]
    def self.text_allowed?(report, text)
      return false unless text.is_a?(String) && !text.strip.empty? && text.length <= MAX_CHARS

      report["zwrocona"]["kwalifikacja"] != report["poprawna"]["kwalifikacja"]
    end

    # The JSON body of one withdrawal (R6): everything, or one report's item id.
    #
    # @param item_id [String, nil] nil for `wszystkie: true`.
    # @return [String] the body, with exactly one of the two fields.
    # @raise [ArgumentError] on a malformed item id.
    def self.withdrawal_body(item_id = nil)
      return JSON.generate("wszystkie" => true) if item_id.nil?
      raise ArgumentError, "malformed item id" unless ITEM_ID.match?(item_id.to_s)

      JSON.generate("id" => item_id)
    end

    # Reads the answer to a report (R4). `200` is final, whatever `przekazanie` says. `429`,
    # `408`, any `5xx` (the key store's `503`s included: the key stays, F11) and another
    # `2xx` mean the report was not counted, or nothing is known: the same report again.
    # Anything else (another `4xx`, a redirect) is a wrong request: never sent again.
    #
    # @param status [Integer] the HTTP status.
    # @param body [String, nil] the answer's body.
    # @return [Outcome]
    def self.classify_report(status, body)
      status = status.to_i
      data = parse(body)
      error = error_of(data)
      if status == 200
        passage = data.is_a?(Hash) && PASSAGES.include?(data["przekazanie"]) ? data["przekazanie"] : nil
        return Outcome.new(kind: :counted, http: status, passage: passage)
      end

      outcome(status, error)
    end

    # Reads the answer to a withdrawal (R6). Only a `200` with `"wycofano": true` confirms
    # it, so a page some proxy serves in the gateway's place does not. A `429`, `408`, any
    # `5xx` and any other `2xx` leave the consent standing: the same withdrawal again. Any
    # other status cannot be cured by sending again (`:refused`): the caller keeps the
    # withdrawal and tells the administrator.
    #
    # @param status [Integer] the HTTP status.
    # @param body [String, nil] the answer's body.
    # @return [Outcome]
    def self.classify_withdrawal(status, body)
      status = status.to_i
      data = parse(body)
      if status == 200 && data.is_a?(Hash) && data["wycofano"] == true
        return Outcome.new(kind: :withdrawn, http: status)
      end
      return Outcome.new(kind: :retry, http: status) if status == 200

      outcome(status, error_of(data))
    end

    # Reads a failure to get any answer at all: `:refused` when Discourse refused the
    # gateway's address as private, `:retry` for everything else.
    #
    # @param error_class [String] the class name of the transport error.
    # @return [Outcome]
    def self.classify_transport(error_class)
      if error_class.to_s.end_with?("DisallowedIpError")
        return Outcome.new(kind: :refused, http: nil, code: nil)
      end

      Outcome.new(kind: :retry, http: nil, code: nil, retry_in: nil)
    end

    # @param attempts [Integer] how many attempts have failed so far (at least 1).
    # @param retry_in [Integer, nil] the gateway's `ponow_za_s`.
    # @return [Integer] seconds to wait: `retry_in` when given (at most a day), else
    #   {FIRST_BACKOFF_S} doubled per earlier attempt, never over {MAX_BACKOFF_S}.
    def self.backoff(attempts, retry_in = nil)
      return retry_in.clamp(1, MAX_RETRY_IN_S) if retry_in.is_a?(Integer) && retry_in.positive?

      exponent = [attempts.to_i - 1, 0].max.clamp(0, 10)
      [FIRST_BACKOFF_S * (2**exponent), MAX_BACKOFF_S].min
    end

    # A key's fingerprint, kept in place of the key: a key withdraws only what it relayed,
    # so every withdrawal and every record of a relayed text names its key this way.
    #
    # @param key [String] the forum's B2B key.
    # @return [String] SHA-256 in hex, or "" for no key.
    def self.fingerprint(key)
      key = key.to_s.strip
      key.empty? ? "" : Digest::SHA256.hexdigest(key)
    end

    # @return [Outcome] `:retry` or `:refused` for a status that is not a `200`.
    def self.outcome(status, error)
      code = error["kod"].is_a?(String) && CODE.match?(error["kod"]) ? error["kod"] : nil
      retryable = [429, 408].include?(status) || (500..599).cover?(status) ||
        (200..299).cover?(status)
      if retryable
        return Outcome.new(kind: :retry, http: status, code: code, retry_in: retry_in(error))
      end

      Outcome.new(kind: :refused, http: status, code: code)
    end

    # @return [Object, nil] the decoded body, or nil.
    def self.parse(body)
      JSON.parse(body.to_s)
    rescue JSON::ParserError, EncodingError
      nil
    end

    # @return [Hash] the `blad` object of a decoded body, or an empty Hash.
    def self.error_of(data)
      data.is_a?(Hash) && data["blad"].is_a?(Hash) ? data["blad"] : {}
    end

    # @return [Integer, nil] `ponow_za_s` when it is a positive integer.
    def self.retry_in(error)
      value = error["ponow_za_s"]
      value.is_a?(Integer) && value.positive? ? value : nil
    end

    # @return [Hash{String => Object}] a label with exactly the contract's two keys.
    def self.label_of(label)
      { "kwalifikacja" => label["kwalifikacja"], "kategoria" => label["kategoria"] }
    end

    # @return [Boolean] whether a stored report has {report_for}'s shape.
    def self.report_shape?(report)
      return false unless report.is_a?(Hash) && ITEM_ID.match?(report["id"].to_s)
      return false unless report["wersja"].nil? || VERSION.match?(report["wersja"].to_s)

      %w[zwrocona poprawna].all? do |field|
        label = report[field]
        label.is_a?(Hash) && LABELS.include?(label["kwalifikacja"]) &&
          (label["kategoria"].nil? || label["kategoria"].is_a?(String))
      end && label_of(report["zwrocona"]) != label_of(report["poprawna"])
    end

    private_class_method :outcome, :parse, :error_of, :retry_in, :label_of, :report_shape?
  end
end

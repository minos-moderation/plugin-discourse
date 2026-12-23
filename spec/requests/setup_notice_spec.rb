# frozen_string_literal: true

# Discourse tier. The notice every page of the admin panel carries (shared plugin rule F8):
# who gets it, for what, and what never goes with it. Its display: `spec/system`.
RSpec.describe "The admin panel's notice", type: :request do
  fab!(:admin)
  fab!(:moderator)
  fab!(:user)

  let(:key) { "wgb2b_klucz_testowy_0000000000000000" }
  let(:secret) { "sekret-testowy" }

  before do
    SiteSetting.minos_api_key = key
    SiteSetting.minos_webhook_secret = secret
    SiteSetting.minos_enabled = true
  end

  def current_user_as(person)
    sign_in(person)
    get "/session/current.json"
    expect(response.status).to eq(200)
    expect(response.body).not_to include(key)
    expect(response.body).not_to include(secret)
    response.parsed_body.fetch("current_user")
  end

  {
    "minos_api_key" => "",
    "minos_webhook_secret" => "",
    "minos_gateway_url" => "http://gateway.wergiliusz.app",
  }.each do |setting, value|
    it "names #{setting} when it is missing or unusable, and nothing else" do
      SiteSetting.set(setting, value)
      notice = current_user_as(admin).dig("minos_setup_notice", "text")
      expect(notice).to include(setting, "tryb awarii")
      (%w[minos_api_key minos_webhook_secret minos_gateway_url] - [setting]).each do |other|
        expect(notice).not_to include(other)
      end
    end
  end

  it "is empty once everything is there, and absent while the plugin is disabled" do
    expect(current_user_as(admin).dig("minos_setup_notice", "text")).to be_nil
    SiteSetting.minos_api_key = ""
    SiteSetting.minos_enabled = false
    expect(current_user_as(admin)).not_to have_key("minos_setup_notice")
  end

  it "is for administrators only" do
    SiteSetting.minos_api_key = ""
    [moderator, user].each do |person|
      expect(current_user_as(person)).not_to have_key("minos_setup_notice")
    end
  end

  it "tells of a withdrawal of consent the gateway has not confirmed (R6)" do
    SiteSetting.minos_report_consent = true
    SiteSetting.minos_report_consent = false
    expect(current_user_as(admin).dig("minos_setup_notice", "text")).to include("wycofanie zgody")
  end

  it "goes to the open pages of administrators only, when a setting of the plugin changes" do
    messages =
      MessageBus.track_publish(MinosModeration::SetupNotice::CHANNEL) do
        SiteSetting.minos_webhook_secret = ""
        SiteSetting.minos_webhook_secret = secret
        SiteSetting.title = "Forum testowe"
      end
    expect(messages.map { |message| message.data[:text].to_s.include?("minos_webhook_secret") }).to eq([true, false])
    expect(messages.map(&:group_ids).uniq).to eq([[Group::AUTO_GROUPS[:admins]]])
  end

  it "starts a page at the channel's position read before its text, so no change is lost" do
    SiteSetting.minos_api_key = ""
    position = MessageBus.last_id(MinosModeration::SetupNotice::CHANNEL)
    MinosModeration::SetupNotice.stubs(:text).with do
      # A change while the page is being built.
      MessageBus.publish(MinosModeration::SetupNotice::CHANNEL, { text: nil })
      true
    end.returns("stary komunikat")
    expect(current_user_as(admin)["minos_setup_notice"]).to eq("last_id" => position, "text" => "stary komunikat")
  end

  it "never breaks a page when it cannot be built" do
    MinosModeration::MinosConsentProblem.stubs(:withdrawals).raises("baza nie odpowiada")
    expect(current_user_as(admin).dig("minos_setup_notice", "text")).to be_nil
  end
end

# frozen_string_literal: true

# Discourse tier, with a browser: the notice about a missing configuration is on every page of
# the admin panel, not only on the dashboard, and nowhere else (shared plugin rule F8).
describe "The notice of the Minos plugin in the admin panel" do
  fab!(:admin)

  before do
    SiteSetting.minos_webhook_secret = "sekret-testowy"
    SiteSetting.minos_enabled = true
    sign_in(admin)
  end

  it "is on every page of the panel while the key is missing, and goes once it is there" do
    %w[/admin /admin/plugins /admin/logs/staff_action_logs /admin/email/templates].each do |path|
      visit(path)
      expect(page).to have_css(".minos-setup-notice", text: "minos_api_key"), path
    end
    link = find(".minos-setup-notice a")
    expect(link["href"]).to end_with("/admin/site_settings/category/plugins?filter=minos")

    SiteSetting.minos_api_key = "wgb2b_klucz_testowy_0000000000000000"
    expect(page).to have_no_css(".minos-setup-notice")
  end

  it "is not on the forum's own pages" do
    visit("/admin/plugins")
    expect(page).to have_css(".minos-setup-notice")
    visit("/latest")
    expect(page).to have_css("#main-outlet")
    expect(page).to have_no_css(".minos-setup-notice")
  end
end

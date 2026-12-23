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

  # The page's data is older than the change, and the change older than the page's first poll:
  # the order a fast change after a page load takes by chance, here every time.
  it "goes without a reload when the key was set while the page was loading" do
    before_the_key = MinosModeration::SetupNotice.for_page
    expect(before_the_key[:text]).to include("minos_api_key")
    SiteSetting.minos_api_key = "wgb2b_klucz_testowy_0000000000000000"
    MinosModeration::SetupNotice.stubs(:for_page).returns(before_the_key)

    visit("/admin/logs/staff_action_logs")
    expect(page).to have_css(".admin-contents")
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

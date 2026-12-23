# frozen_string_literal: true

# name: minos-moderation
# about: Minos — moderacja postów: nowe posty czekają na werdykt bramy Wergiliusz, który wraca podpisanym webhookiem.
# version: 0.1.0
# authors: INPERITIA
# url: https://github.com/minos-moderation/plugin-discourse

enabled_site_setting :minos_enabled

module ::MinosModeration
  PLUGIN_NAME = "minos-moderation"
end

require_relative "lib/minos_moderation/engine"

# Site setting validators must be loaded before the settings are: Discourse resolves
# `minos_api_key`'s validator by name when it reads `config/settings.yml`.
require_relative "lib/minos_moderation/api_key_validator"

after_initialize do
  NewPostManager.add_handler(MinosModeration::NewPostHandler::PRIORITY) do |manager|
    MinosModeration::NewPostHandler.call(manager)
  end

  # The gateway's pause and limit belong to the key and the address they came for: a new
  # key or gateway address may send at once. Heard while the plugin is disabled too (not
  # through `on`): a key is often replaced then, and what waited must not meet the old
  # key's limit when the plugin is switched on again (shared plugin rule F9).
  DiscourseEvent.on(:site_setting_changed) do |name, _old_value, _new_value|
    if %w[minos_api_key minos_gateway_url].include?(name.to_s)
      MinosModeration::Store.forget_refusals
    end
  end

  # The plugin's own switch (shared plugin rule F9): off is noted, on sends again what waited.
  DiscourseEvent.on(:site_setting_changed) do |name, old_value, new_value|
    MinosModeration::Resume.setting_changed(name, old_value, new_value)
  end

  # The consent taken back (shared plugin rule R6): heard while the plugin is disabled too,
  # so not through `on`, whose block runs only while it is enabled.
  DiscourseEvent.on(:site_setting_changed) do |name, old_value, new_value|
    MinosModeration::Consent.setting_changed(name, old_value, new_value)
  end

  # What keeps the plugin from working, on every page of the admin panel (shared plugin rule
  # F8): administrators only, and only while the plugin is enabled.
  add_to_serializer(
    :current_user,
    :minos_setup_notice,
    include_condition: -> { object.admin? },
  ) { MinosModeration::SetupNotice.for_page }
  DiscourseEvent.on(:site_setting_changed) do |name, _old_value, _new_value|
    MinosModeration::SetupNotice.setting_changed(name)
  end

  # A moderator's decision against a verdict (shared plugin rule R1), while enabled (F3).
  on(:reviewable_transitioned_to) do |status, reviewable, acting_user: nil, **|
    MinosModeration::ModeratorDecision.transitioned(status, reviewable, acting_user)
  end
  on(:post_destroyed) do |post, _opts, user|
    MinosModeration::ModeratorDecision.post_destroyed(post, user)
  end
  on(:post_recovered) do |post, _opts, user|
    MinosModeration::ModeratorDecision.post_recovered(post, user)
  end
  # Discourse names no event for a post shown again ("unhide", a disagreed flag); the
  # model callback sees it, with the person in `Post#acting_user`.
  add_model_callback(:post, :after_save) do
    if saved_change_to_hidden?(from: true, to: false)
      MinosModeration::ModeratorDecision.post_unhidden(self)
    end
  end

  if respond_to?(:register_problem_check)
    register_problem_check(MinosModeration::MinosGatewayProblem)
    register_problem_check(MinosModeration::MinosConsentProblem)
  end

  # Admin → Reports: the time from submission to verdict and the verdict counts.
  if respond_to?(:add_report)
    add_report(MinosModeration::VerdictReport::NAME) do |report|
      MinosModeration::VerdictReport.fill(report)
    end
  end
end

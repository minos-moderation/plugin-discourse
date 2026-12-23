import Component from "@glimmer/component";
import { tracked } from "@glimmer/tracking";
import { service } from "@ember/service";
import { bind } from "discourse/lib/decorators";
import getURL from "discourse/lib/get-url";
import { i18n } from "discourse-i18n";

const CHANNEL = "/minos-moderation/setup-notice";

// The plugin's notice at the top of every page of the admin panel (shared plugin rule F8).
// Its text is the server's (lib/minos_moderation/setup_notice.rb), sent to administrators
// only; this shows it as plain text and hears when it changes.
export default class MinosSetupNotice extends Component {
  @service currentUser;
  @service messageBus;
  @service router;

  @tracked text = this.currentUser?.minos_setup_notice?.text;

  constructor() {
    super(...arguments);
    if (this.currentUser?.admin) {
      // From the id the page's text was read at: what changed before this page's first poll
      // is delivered too.
      this.messageBus.subscribe(
        CHANNEL,
        this.changed,
        this.currentUser.minos_setup_notice?.last_id
      );
    }
  }

  willDestroy() {
    super.willDestroy(...arguments);
    if (this.currentUser?.admin) {
      this.messageBus.unsubscribe(CHANNEL, this.changed);
    }
  }

  @bind
  changed({ text }, _globalId, messageId) {
    this.text = text;
    // The outlet may render this again without a page load: it starts from here then.
    this.currentUser.set("minos_setup_notice", { text, last_id: messageId });
  }

  get visible() {
    return this.text && this.router.currentRouteName?.startsWith("admin");
  }

  get settingsUrl() {
    return getURL("/admin/site_settings/category/plugins?filter=minos");
  }

  <template>
    {{#if this.visible}}
      <div class="alert alert-error minos-setup-notice" role="alert">
        {{this.text}}
        <a href={{this.settingsUrl}}>{{i18n "minos_moderation.open_settings"}}</a>
      </div>
    {{/if}}
  </template>
}

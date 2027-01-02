import { browserHosts } from "./browser.ts";
import { contribute, defineFacet } from "@earendil-works/pi-roam/v1";
import { Http, PageHeadScripts, PublicAddresses } from "@earendil-works/pi-roam/v1/server";
import { hermes } from "./plugin.ts";
import { pocketID, accountRoutes } from "./pocket-id.ts";
import { SignInProviders } from "@earendil-works/pi-roam/v1/server/sign-in";

export default defineFacet((host) => {
  contribute(host, hermes.id("address"), (self) => {
    const hostname = "hermes.gatica.one";
    self.contribute(SignInProviders, pocketID);
    // After an explicit sign-out the next page must wait for a click before starting another session.
    self.contribute(PageHeadScripts, {
      when: "signedOut",
      source: `if (${JSON.stringify([hostname, ...browserHosts].map(name => "https://" + name))}.includes(location.origin) && location.pathname === "/") location.replace("/_pi-roam/sign-in/pocketid/?prompt");`,
    });
    self.contribute(Http, { hosts: [hostname, ...browserHosts], routes: accountRoutes });
    self.contribute(PublicAddresses, { kind: "host", origin: "https://" + hostname });
  });
});

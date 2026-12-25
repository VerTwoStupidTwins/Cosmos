import { contribute, defineFacet } from "@earendil-works/pi-roam/v1";
import { Http, PublicAddresses } from "@earendil-works/pi-roam/v1/server";
import { hermes } from "./plugin.ts";

export default defineFacet((host) => {
  contribute(host, hermes.id("address"), (self) => {
    const hostname = "hermes.gatica.one";
    self.contribute(Http, { hosts: [hostname] });
    self.contribute(PublicAddresses, { kind: "host", origin: "https://" + hostname });
  });
});

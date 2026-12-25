import { SIGN_IN_STORAGE } from "@earendil-works/pi-roam/v1";

// Never redirect a write, or accept a return URL from outside the two account pages.
export function resumeScript(page: "profile" | "whoami") {
  return `const storageKey = ${JSON.stringify(SIGN_IN_STORAGE)};
  function signIn(expired) {
    if (location.search === "?resumed") throw new Error();
    if (expired && localStorage.getItem(storageKey) === expired) localStorage.removeItem(storageKey);
    location.replace("/_pi-roam/sign-in/pocketid/?prompt&next=${page}");
  }
  function verifiedSession() {
    if (location.search === "?resumed") history.replaceState(null, "", location.pathname);
  }`;
}

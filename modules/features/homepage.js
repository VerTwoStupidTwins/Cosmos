// modules/features/homepage.js
// The Cosmos Gazette's latest headline (gazette.nix) as a banner above the tabs. Homepage is a React page that
// redraws itself, so the banner is put back whenever it goes missing, and refreshed every ten minutes.
(() => {
  const source = "https://gazette.gatica.one/latest.json";
  let latest = null;

  const banner = () => {
    const link = document.createElement("a");
    link.id = "gazette-banner";
    link.href = latest.url;
    link.target = "_blank";
    link.rel = "noopener";
    if (latest.breaking) link.classList.add("breaking");
    const part = (cls, text) => {
      const span = document.createElement("span");
      span.className = cls;
      span.textContent = text;
      link.append(span);
    };
    part("kicker", `${latest.breaking ? "Breaking" : "The Cosmos Gazette"} · ${latest.kind}`);
    part("headline", latest.headline);
    if (latest.subhead) part("subhead", latest.subhead);
    return link;
  };

  const place = () => {
    const tabs = document.getElementById("myTab");
    if (!latest || !tabs) return;
    const current = document.getElementById("gazette-banner");
    if (current && current.href === latest.url && current.nextElementSibling === tabs) return;
    current?.remove();
    tabs.parentElement.insertBefore(banner(), tabs);
  };

  const fetchLatest = async () => {
    try {
      const response = await fetch(source, { cache: "no-store" });
      if (response.ok) latest = await response.json();
    } catch {
      // Off the mesh or the Gazette is down: no banner, nothing else changes.
    }
    place();
  };

  new MutationObserver(place).observe(document.documentElement, { childList: true, subtree: true });
  fetchLatest();
  setInterval(fetchLatest, 10 * 60 * 1000);
})();

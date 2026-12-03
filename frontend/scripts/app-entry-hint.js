// Parser-blocking, CSP-compatible entry choice. No credentials or API requests.
(() => {
  if (!["/", "/zh", "/zh/"].includes(location.pathname)) return;
  try {
    const name = location.protocol === "https:" ? "__Host-nyx_app_hint" : "nyxid_app_hint";
    if (!document.cookie.split(/;\s*/).includes(name + "=1")) return;
    if (location.pathname !== "/zh/" && !location.search && !location.hash) {
      try {
        const setup = JSON.parse(sessionStorage.getItem("nyxid:skill-template-setup") ?? "null");
        // Let the public session verify a possible template return on its original landing document.
        if (setup?.ssoStarted === true && !setup.owner && setup.expiresAt > Date.now()) return;
      } catch {
        // The ordinary signed-in entry still works when tab storage is unavailable.
      }
    }
    // Navigation can wait on the app document. Never paint the old public body.
    document.documentElement.style.display = "none";
    location.replace("/assistant" + location.search + location.hash);
  } catch {
    document.documentElement.style.display = "";
  }
})();

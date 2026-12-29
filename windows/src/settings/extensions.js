const stores = { chrome: "Chrome Web Store", edge: "Edge Add-ons", firefox: "Firefox Add-ons", unpacked: "Local file or folder" };
const wait = (ms) => new Promise((resolve) => setTimeout(resolve, ms));

// The host holds the package and only installs the reviewed version.
// Reopening this page resumes a review that was interrupted by navigation.
async function reviewExtension(version) {
  while (generation === version) {
    const state = await call("extensions.status");
    if (generation !== version) return;
    if (state.error) {
      notice(state.error);
      return;
    }
    if (state.review) {
      const { name, version: release, source, permissions, token } = state.review;
      const details = [
        (stores[source] || source) + " · Version " + release,
        source === "unpacked" ? "This copy comes from your PC. Only install code you trust." : "",
        permissions?.length
          ? "Requested access\n" + permissions.map((p) => "• " + p).join("\n")
          : "No additional permissions requested.",
      ]
        .filter(Boolean)
        .join("\n\n");
      const allow = await ask("Install “" + name + "”?", details, "Install", [], true);
      await call("extensions.confirm", { token, allow: !!allow && generation === version });
      if (generation === version) return refresh();
      return;
    }
    if (!state.busy) return;
    const status = $("extension-status");
    if (status) status.textContent = "Preparing the extension…";
    await wait(500);
  }
}

async function extensionPage() {
  const version = generation;
  const entries = await call("extensions.list");
  const detail = entries.find((e) => section === "extensions/" + e.id);
  const status = node("small");
  status.id = "extension-status";
  async function act(method, params) {
    await call(method, params);
    await watch();
  }
  let watching = false;
  async function watch() {
    if (watching) return;
    watching = true;
    try {
      await reviewExtension(version);
    } catch (e) {
      if (generation === version) notice(e.message);
    } finally {
      watching = false;
      status.textContent = "";
    }
  }
  // Defer until the status label has been attached to the page.
  setTimeout(watch, 0);
  const setAccess = async (id, key, value) => {
    await call("extensions.set", { id, key, value });
    if (generation === version) await refresh();
  };
  const enable = (e) => toggle("Enable " + e.name, e.enabled, (on) => setAccess(e.id, "enabled", on));
  const describe = (e) =>
    ["Version " + (e.versionName || e.version), stores[e.source] || e.source, e.description]
      .filter(Boolean)
      .join(" · ");
  if (!detail) {
    const wanted = await call("extensions.restoreList");
    const pending = wanted.filter(e => !entries.some(item =>
      item.id === e.id || (e.storeId && item.storeId === e.storeId)));
    const url = field("Store address or Chrome ID");
    const add = button("Add…", () => act("extensions.add", { url: url.value.trim() }));
    url.onkeydown = (e) => {
      if (e.key === "Enter") add.click();
    };
    const store = (title, url) => button(title, () => send({ cmd: "open", url }));
    const rows = entries.map((e) =>
      row(
        e.name,
        describe(e),
        button("Details ›", () => go("extensions/" + e.id)),
        enable(e),
      ),
    );
    return [
      group(
        "Add extensions",
        row(
          "Get extensions",
          "Open a store in a browser tab.",
          store("Chrome", "https://chromewebstore.google.com/category/extensions"),
          store("Edge", "https://microsoftedge.microsoft.com/addons"),
          store("Firefox", "https://addons.mozilla.org/firefox/extensions/"),
        ),
        row("Add by address", "Paste the extension’s store page.", url, add),
        row(
          "Add your own",
          "Choose an unpacked extension or an archive.",
          button("Folder…", () => act("extensions.add", { pick: "folder" })),
          button("File…", () => act("extensions.add", { pick: "file" })),
        ),
      ),
      status,
      ...(wanted.length ? [group("From your backup",
        ...pending.map(e => row(e.name || e.id, e.url,
          button("Review…", () => act("extensions.add", {url:e.url})))),
        row(pending.length ? "Finished restoring extensions?" : "All restored", "Installed extensions will stay in place.",
          button("Dismiss list", async () => { await call("extensions.dismissRestore"); await refresh(); })))
      ] : []),
      group(
        "Installed",
        ...(rows.length ? rows : [row("No extensions yet", "Add an extension above to manage it here.")]),
      ),
    ];
  }
  const { id, name, permissions = [], source } = detail;
  const change = (key, value) => setAccess(id, key, value);
  const flags = [
    ["pinned", "Show beside the address", "Keep its button in the toolbar."],
    ["allowIncognito", "Allow in Incognito", "This extension will be able to see private pages."],
    ["fileAccess", "Allow access to file URLs", "Let it read and change local pages on your PC."],
  ];
  const sites = detail.allowedSites || [],
    denied = detail.deniedPermissions || [];
  const site = field("https://example.com/*");
  const specific = detail.siteAccess === "specific";
  return [
    wrap(
      "actions",
      button("‹ All extensions", () => go("extensions")),
    ),
    status,
    detail.error && group("", row("Extension error", detail.error)),
    group(
      name,
      row("Enabled", describe(detail), enable(detail)),
      ...flags.map(([key, title, help]) =>
        row(
          title,
          help,
          toggle(title, detail[key] ?? key === "fileAccess", (on) => change(key, on)),
        ),
      ),
    ),
    group(
      "Site access",
      row(
        "Read and change pages",
        "Limited to the sites this extension requests.",
        choice(
          "Site access",
          [
            ["all", "All requested sites"],
            ["specific", "Specific sites"],
            ["none", "No sites"],
          ],
          detail.siteAccess || "all",
          (v) => change("siteAccess", v),
        ),
      ),
      ...(specific
        ? sites.map((s) =>
            row(
              s,
              "",
              button("Remove", () =>
                change(
                  "allowedSites",
                  sites.filter((v) => v !== s),
                ),
              ),
            ),
          )
        : []),
      specific &&
        row(
          "Allow a site",
          "Use a match pattern.",
          site,
          button("Add", () => change("allowedSites", [...new Set([...sites, site.value.trim()])])),
        ),
    ),
    permissions.length &&
      group(
        "Permissions",
        ...permissions.map((p) =>
          row(
            p,
            "",
            toggle(p, !denied.includes(p), (on) =>
              change("deniedPermissions", on ? denied.filter((k) => k !== p) : denied.concat(p)),
            ),
          ),
        ),
      ),
    group(
      "Manage",
      detail.optionsPage &&
        detail.enabled &&
        row(
          "Options",
          "",
          button("Open", () => call("extensions.options", { id })),
        ),
      row(
        source === "unpacked" ? "Reload" : "Update",
        "Review changes before installing.",
        button(source === "unpacked" ? "Reload…" : "Check for Update", () =>
          act(source === "unpacked" ? "extensions.reload" : "extensions.update", { id }),
        ),
      ),
      row("ID", id),
      row(
        "Remove",
        "Delete this extension and its settings.",
        button(
          "Remove…",
          async () => {
            if (
              await confirmAction("Remove “" + name + "”?", "The extension and its settings will be deleted.")
            ) {
              await call("extensions.remove", { id });
              go("extensions");
            }
          },
          "danger",
        ),
      ),
    ),
  ];
}

function blocking() {
  const regions = {
    de: "German",
    fr: "French",
    es: "Spanish",
    "es-pt": "Spanish and Portuguese",
    it: "Italian",
    nl: "Dutch",
    pl: "Polish",
    cs: "Czech and Slovak",
    nordic: "Norwegian, Danish and Icelandic",
    sv: "Swedish",
    ru: "Russian",
    uk: "Ukrainian",
    tr: "Turkish",
    zh: "Chinese",
    ja: "Japanese",
    ko: "Korean",
  };
  const { adBlockAllowlist: allowed, regionalFilterLists: lists } = current.privacy;
  const result = [];
  if (allowed.length)
    result.push(
      group(
        "",
        row(
          "Allowed sites",
          allowed.join(", "),
          button("Clear", () => {
            set("privacy.adBlockAllowlist", []);
            load("blocking", blocking);
          }),
        ),
      ),
    );
  if (!omitted.includes("regionalFilterLists"))
    result.push(
      disclosure(
        "Lists for other languages",
        ...Object.entries(regions).map(([id, title]) =>
          row(
            title,
            "",
            toggle(title, lists.includes(id), (on) => {
              const others = current.privacy.regionalFilterLists.filter((key) => key !== id);
              set("privacy.regionalFilterLists", on ? [...others, id] : others);
            }),
          ),
        ),
      ),
    );
  return result;
}
async function filters() {
  const area = node("textarea"),
    status = node("small");
  area.setAttribute("aria-label", "My filter rules");
  area.spellcheck = false;
  area.rows = 6;
  area.placeholder = "One rule per line";
  const [saved, extensionStatus] = await Promise.all([
    call("filters.get"),
    call("extensions.status").catch(() => null),
  ]);
  area.value = saved;
  const save = button("Save Rules", async () => {
    const text = area.value;
    const errors = await call("filters.problems", { text });
    if (errors.length) {
      status.textContent = errors.map((e) => "Line " + e.line + " · " + e.reason).join("\n");
      return;
    }
    if (area.value !== text) return;
    await call("filters.save", { text });
    status.textContent = "Rules saved.";
  });
  area.oninput = () => (status.textContent = "Unsaved changes");
  return [
    extensionStatus?.blockerError && group("", row("Content blocker", extensionStatus.blockerError)),
    disclosure("My filter rules", wrap("pad", area, status, wrap("actions", save))),
  ];
}

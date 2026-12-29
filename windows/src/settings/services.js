// The host injects the active profile for profile-scoped services.
const optionsOf = (items) => items.map((item) => [item.id, item.name]);
async function change(method, params) {
  const version = generation;
  await call(method, params);
  if (version === generation) await refresh();
}

async function spacePage() {
  const [data, shared] = await Promise.all([profilesList(), call("bookmarks.isShared").catch(() => null)]);
  const { profiles, spaces, currentProfile } = data;
  rememberSpaces(data);
  const icons = [
    "bookmark.fill",
    "flask.fill",
    "book.fill",
    "house.fill",
    "briefcase.fill",
    "gamecontroller.fill",
    "music.note",
    "star.fill",
    "heart.fill",
    "graduationcap.fill",
    "cart.fill",
    "paintbrush.fill",
    "hammer.fill",
    "globe",
    "leaf.fill",
    "moon.fill",
    "bolt.fill",
    "film.fill",
    "terminal.fill",
    "airplane",
    "camera.fill",
    "cup.and.saucer.fill",
    "dumbbell.fill",
    "sparkles",
  ];
  async function editSpace(s) {
    const fields = [
      ["Name", nameField("Space name", s?.name)],
      ["Colour", field("Colour", s?.color || "#0E1A1C", "color")],
      [
        "Icon",
        choice(
          "Icon",
          icons.map((i) => [i, i.replace(".fill", "").replaceAll(".", " ")]),
          s?.icon || icons[0],
        ),
      ],
      ["Profile", choice("Profile", optionsOf(profiles), s?.profileId || currentProfile)],
    ];
    const result = await ask(
      s ? "Edit space" : "New space",
      "Spaces on the same profile share sign-ins, bookmarks and favourites.",
      s ? "Save" : "Create",
      fields,
    );
    if (!result) return;
    const [name, color, icon, profileId] = result;
    if (
      s &&
      s.profileId !== profileId &&
      !(await confirmAction(
        "Change profile?",
        "Open tabs will reload with the new profile’s sign-ins.",
        "Change",
      ))
    )
      return;
    await change(s ? "spaces.update" : "spaces.add", { id: s?.id, name, color, icon, profileId });
  }
  async function editProfile(p) {
    const fields = [["Name", nameField("Profile name", p?.name)]];
    const result = await ask(
      p ? "Rename profile" : "New profile",
      "Profiles keep separate sign-ins, history and favourites.",
      p ? "Rename" : "Create",
      fields,
    );
    if (result) await change(p ? "profiles.rename" : "profiles.add", { id: p?.id, name: result[0] });
  }
  const list = spaces.map((s, i) => {
    const profile = profiles.find((p) => p.id === s.profileId);
    const move = (text, index) => button(text, () => change("spaces.update", { id: s.id, index }));
    const count = Array.isArray(s.tabs) ? s.tabs.length : s.tabs;
    const line = row(
      s.name,
      [
        profile?.name,
        s.id === currentSpace ? "Showing" : null,
        count != null ? count + (count === 1 ? " tab" : " tabs") : null,
      ]
        .filter(Boolean)
        .join(" · "),
      s.id !== currentSpace && button("Switch", () => change("spaces.switch", { id: s.id })),
      button("Edit…", () => editSpace(s)),
      i > 0 && move("↑", i - 1),
      i + 1 < spaces.length && move("↓", i + 1),
      spaces.length > 1 &&
        button(
          "Delete…",
          async () => {
            if (
              await confirmAction(
                "Delete “" + s.name + "”?",
                "This deletes the space and its tabs.",
                "Delete",
              )
            )
              await change("spaces.remove", { id: s.id });
          },
          "danger",
        ),
    );
    const swatch = node("span", "swatch");
    if (/^#[\da-f]{6}$/i.test(s.color)) swatch.style.backgroundColor = s.color;
    line.prepend(swatch);
    return line;
  });
  return [
    group("Spaces", ...list),
    wrap(
      "actions",
      button("New Space…", () => editSpace(), "primary"),
    ),
    group(
      "Profiles",
      ...profiles.map((p, i) =>
        row(
          p.name,
          i === 0 ? "The first profile can’t be removed." : "Separate history, sign-ins and favourites.",
          button("Rename…", () => editProfile(p)),
          i > 0 &&
            button(
              "Remove…",
              async () => {
                if (
                  await confirmAction(
                    "Remove “" + p.name + "” from this window?",
                    "Its spaces move to the first profile. Saved history and site data stay on this PC.",
                    "Remove",
                  )
                )
                  await change("profiles.remove", { id: p.id });
              },
              "danger",
            ),
        ),
      ),
      shared !== null &&
        row(
          "Same bookmarks in every profile",
          "Turn this off to give each profile its own copy.",
          toggle("Share bookmarks", shared, async (on) => {
            if (
              on &&
              !(await confirmAction(
                "Merge bookmarks?",
                "Turning this off later gives each profile a copy of the merged list.",
                "Merge",
              ))
            )
              return false;
            await call("bookmarks.setShared", {
              on,
              profiles: profiles
                .map((p) => p.id)
                .sort((a, b) => (b === currentProfile) - (a === currentProfile)),
            });
          }),
        ),
    ),
    wrap(
      "actions",
      button("New Profile…", () => editProfile()),
    ),
  ];
}

async function syncPage() {
  const version = generation;
  const state = await call("sync.status");
  const update = () => {
    if (generation !== version) return;
    setTimeout(async () => {
      if (generation !== version) return;
      const next = await call("sync.status").catch(() => null);
      if (!next || generation !== version) return;
      if (JSON.stringify(next) !== JSON.stringify(state)) refresh();
      else update();
    }, 1800);
  };
  update();
  if (!state.signedIn)
    return [
      group(
        "Mozilla account",
        row(
          state.finishing ? "Setting up your account…" : "Sync with Firefox, Zen and Tuff",
          state.error ||
            "Use a Mozilla account to sync with your other devices. Sign in on Mozilla’s page in a new tab.",
          !state.finishing && button("Sign In…", () => call("sync.signIn"), "primary"),
        ),
      ),
      group(
        "Tuff on Apple devices",
        row(
          "Sync with your Mac",
          "Sign in to the same Mozilla account in Tuff on your Mac. Your Mac can also sync with iCloud.",
        ),
      ),
      group(
        "Google account",
        row(
          "Bring over what’s in Chrome",
          "Import Chrome’s bookmarks, history and passwords.",
          button("Import ›", () => go("import")),
        ),
      ),
    ];
  const data = await profilesList().catch(() => null);
  return [
    group(
      "Mozilla account",
      row(
        state.email || "Signed in",
        "",
        button("Sign Out…", async () => {
          if (
            await confirmAction(
              "Sign out of sync?",
              "Your data stays on this PC and stops syncing with other devices.",
              "Sign Out",
            )
          )
            await change("sync.signOut");
        }),
      ),
      row(
        state.syncing ? "Syncing…" : state.error ? "Couldn’t sync" : "Up to date",
        state.error ||
          (state.lastSynced
            ? "Last synced " + new Date(state.lastSynced * 1000).toLocaleString()
            : "Not synced yet"),
        button(state.needsSignIn ? "Sign In Again…" : "Sync Now", () =>
          change(state.needsSignIn ? "sync.signIn" : "sync.now"),
        ),
      ),
    ),
    group(
      "What to sync",
      ...state.kinds.map((k) =>
        row(
          k.title,
          "",
          toggle(k.title, k.on, (on) => change("sync.setKind", { kind: k.id, on })),
        ),
      ),
      row(
        "Include open tabs",
        "Sync open tabs alongside pinned tabs and favourites.",
        toggle("Include open tabs", state.includesOpenTabs, (on) => change("sync.setOpenTabs", { on })),
      ),
      data &&
        (state.needsProfile || data.profiles.length > 1) &&
        row(
          "Profile",
          "Changing the profile merges its bookmarks and history with the synced data.",
          choice("Sync profile", optionsOf(data.profiles), state.profile, (profile) =>
            change("sync.setProfile", { profile }),
          ),
        ),
    ),
    state.devices?.length &&
      group("Your other devices", ...state.devices.map((d) => row(d.name, d.tabs.length + " open tabs"))),
  ];
}

async function passwordPage() {
  const [data, health] = await Promise.all([
    call("passwords.list"),
    call("passwords.health").catch(() => null),
  ]);
  if (data.unavailable)
    return group("", row("Your passwords can’t be opened", "The key that protects them couldn’t be read."));
  const list = wrap("card"),
    search = field("Search saved passwords", "", "search");
  const logins = data.logins.sort((a, b) => a.host.localeCompare(b.host));
  const issues = health?.issues || {};
  let atRisk = false;
  const filter = toggle("Only show at-risk logins", false, (value) => {
    atRisk = value;
    fill();
  });
  const edit = capabilities.has("passwords.edit"),
    copy = capabilities.has("passwords.copy");
  function fill() {
    const q = fold(search.value.trim());
    const shown = logins
      .filter((item) => (!atRisk || issues[item.id]) && fold(item.host + " " + item.username).includes(q))
      .slice(0, 300);
    list.replaceChildren(
      ...shown.map((item) =>
        row(
          item.host,
          [item.username || "No username", ...(issues[item.id] || [])].join(" · "),
          copy && button("Copy", () => call("passwords.copy", { id: item.id })),
          edit && button("Edit…", () => change("passwords.edit", { id: item.id })),
        ),
      ),
    );
    if (!shown.length) list.append(row(logins.length ? "Nothing matches" : "No saved passwords", ""));
  }
  search.oninput = fill;
  fill();
  return [
    health &&
      group(
        "Password health",
        row(
          Object.keys(issues).length
            ? Object.keys(issues).length + " logins need attention"
            : "No issues found",
          [health.weak + " weak", health.reused + " reused", health.insecure + " on HTTP"].join(" · "),
        ),
        Object.keys(issues).length && row("Only show at-risk logins", "Checked on this PC.", filter),
      ),
    wrap(
      "actions",
      search,
      edit && button("Add…", () => change("passwords.edit")),
      button("Import…", () => go("import")),
    ),
    list,
    data.never.length &&
      group(
        "Never saved for",
        ...data.never.map((origin) =>
          row(
            origin,
            "",
            button("Remove", () => change("passwords.removeNever", { origin })),
          ),
        ),
      ),
    capabilities.has("passwords.export") &&
      group(
        "",
        row(
          "Export passwords",
          "Anyone who opens the file can read the passwords.",
          button("Export…", async () => {
            if (await confirmAction("Export all passwords?", "Delete the exported file after use.", "Export"))
              await call("passwords.export");
          }),
        ),
      ),
  ];
}
async function autofillPage() {
  const [addresses, cards] = await Promise.all([call("contacts.list"), call("cards.list")]);
  async function address(item) {
    const form = {
      name: "Full name",
      organization: "Company",
      line1: "Address",
      line2: "Apartment, suite…",
      city: "City",
      state: "Province or state",
      postalCode: "Postal code",
      country: "Country",
      phone: "Phone",
      email: "Email",
    };
    const result = await ask(
      item ? "Edit address" : "Add address",
      "",
      "Save",
      Object.entries(form).map(([key, label]) => [label, field(label, item?.[key])]),
    );
    if (result)
      await change("contacts.save", {
        id: item?.id,
        ...Object.fromEntries(Object.keys(form).map((key, i) => [key, result[i]])),
      });
  }
  const remove = (title, method, id) =>
    button(
      "Delete…",
      async () => {
        if (
          await confirmAction(
            "Delete “" + title + "”?",
            "Tuff won’t offer it when filling in forms.",
            "Delete",
          )
        )
          await change(method, { id });
      },
      "danger",
    );
  const canEdit = capabilities.has("cards.edit");
  return [
    group(
      "Addresses",
      ...addresses.map((a) =>
        row(
          a.title,
          a.detail,
          button("Edit…", () => address(a)),
          remove(a.title, "contacts.remove", a.id),
        ),
      ),
      row(
        addresses.length ? "Add another address" : "No saved addresses",
        "",
        button("Add…", () => address()),
      ),
    ),
    group(
      "Cards",
      ...cards.map((c) =>
        row(
          c.label,
          (c.isExpired ? "Expired " : "Expires ") + c.expiry + (c.name ? " · " + c.name : ""),
          canEdit && button("Edit…", () => change("cards.edit", { id: c.id })),
          canEdit && remove(c.label, "cards.remove", c.id),
        ),
      ),
      row(
        cards.length ? "Payment cards" : "No saved cards",
        "Only masked card numbers are shown here.",
        canEdit && button("Add…", () => change("cards.edit")),
      ),
    ),
  ];
}

async function bangs() {
  const [custom, status] = await Promise.all([call("bangs.custom"), call("bangs.status")]);
  const lookup = field("!imdb");
  const line = row("Look up a bang", "See where a bang goes.", lookup);
  lookup.oninput = async () => {
    const trigger = lookup.value.trim().replace(/^!/, "");
    const found = trigger && (await call("bangs.find", { trigger }).catch(() => null));
    if (trigger === lookup.value.trim().replace(/^!/, ""))
      line.querySelector("small").textContent = found
        ? found.name + " · " + found.domain
        : trigger
          ? "No matching bang."
          : "See where a bang goes.";
  };
  async function edit(b) {
    const answer = await ask(
      b ? "Edit !" + b.trigger : "Add custom bang",
      "Use %s where the search goes.",
      "Save",
      [
        ["Trigger", nameField("jira", b?.trigger)],
        ["Name", nameField("Jira", b?.name)],
        ["Search URL", field("https://example.com/?q=%s", b?.template)],
      ],
    );
    if (!answer) return;
    const [trigger, name, template] = answer;
    const result = await call("bangs.save", { trigger, name, template, replacing: b?.trigger });
    if (!result) return notice("Use a trigger without spaces and an HTTP or HTTPS address containing %s.");
    await load("bangs", bangs);
  }
  return disclosure(
    "Bangs",
    line,
    row(
      "Bang list",
      status.error || status.count.toLocaleString() + " bangs",
      button("Update Now", async () => {
        await call("bangs.update");
        notice("Updating the bang list…");
      }),
    ),
    row(
      "Your bangs",
      "Add a shortcut or override a built-in bang.",
      button("Add Bang…", () => edit()),
    ),
    ...custom.map((b) =>
      row(
        "!" + b.trigger + " · " + b.name,
        b.template,
        button("Edit…", () => edit(b)),
        button("Remove…", async () => {
          if (await confirmAction("Remove !" + b.trigger + "?", "The custom shortcut will be deleted."))
            await change("bangs.remove", { trigger: b.trigger });
        }),
      ),
    ),
  );
}

async function about() {
  const version = generation;
  const [state, runtime, crashes] = await Promise.all([
    call("updates.status"),
    call("runtime.status"),
    call("crashes.list").catch(() => null),
  ]);
  const review = async (report) => {
    const body = [report.summary, report.time, "Windows " + report.arch].join("\n");
    if (await ask("Tuff quit unexpectedly", body + "\n\nOpen a draft on GitHub with these details? You can edit it before posting.", "Open Draft")) {
      const draft = new URL("https://github.com/beckettclarke/TuffBrowser/issues/new");
      draft.searchParams.set("title", "Crash in " + report.summary);
      draft.searchParams.set("body", body);
      send({ cmd: "open", url: draft.href });
    }
  };
  if (["checking", "downloading"].includes(state.phase))
    setTimeout(() => {
      if (version === generation) load("about", about);
    }, 1000);
  const update = (method) => () => change("updates." + method);
  return [
    group(
      "",
      row(
        "Software update",
        state.status + (state.phase === "downloading" ? " · " + state.progress + "%" : ""),
        state.phase === "downloading"
          ? button("Cancel", update("cancel"))
          : state.phase === "available"
            ? button("Download", update("download"), "primary")
            : state.phase === "ready"
              ? button(state.onQuit ? "Install scheduled" : "Install on Quit", update("later"))
              : state.phase !== "checking" && button("Check Now", update("check")),
        state.phase === "ready" && button("Restart and Install", () => call("updates.restart"), "primary"),
      ),
      state.release &&
        row(
          state.release.version,
          state.release.notes,
          state.phase === "available" && button("Skip", update("skip")),
        ),
      row(
        "Channel",
        "Nightly builds include experimental changes.",
        choice(
          "Channel",
          [
            ["stable", "Stable"],
            ["nightly", "Nightly"],
          ],
          state.nightly ? "nightly" : "stable",
          (value) => change("updates.set", { nightly: value === "nightly" }),
        ),
      ),
      row(
        "Check automatically",
        "Once a day.",
        toggle("Check automatically", state.automatic, (automatic) => change("updates.set", { automatic })),
      ),
      row("Tuff for Windows", "Version " + state.version),
      row("WebView2", runtime.webview || "Unknown version"),
      row("tuff-core", runtime.core ? "Running" : "Not running. History, bookmarks and sync need the core."),
    ),
    group(
      "Crash reports",
      ...(crashes?.length
        ? crashes.map((report) => row(report.time, report.summary, button("View…", () => review(report))))
        : [row(crashes ? "No crashes recorded" : "Couldn’t read the Windows application log", "")]),
    ),
  ];
}
function websiteData() {
  if (!capabilities.has("siteData.clear")) return [];
  const clear = (kind, title, help) =>
    row(
      title,
      help,
      button(
        "Clear…",
        async () => {
          if (await confirmAction("Clear " + title.toLowerCase() + "?", help, "Clear"))
            await call("siteData.clear", { kind });
        },
        "danger",
      ),
    );
  return group(
    "Website data",
    clear("cookies", "Cookies and site data", "You’ll be signed out of most sites."),
    clear("cache", "Cache", "Sites may load more slowly the next time you visit."),
  );
}
async function webApps() {
  const apps = await call("webApps.list");
  return group(
    "Web apps",
    ...apps.map((a) =>
      row(
        a.name,
        a.startUrl,
        button("Open", () => call("webApps.open", { id: a.id })),
        button("Show", () => call("webApps.reveal", { id: a.id })),
        button(
          "Uninstall…",
          async () => {
            if (
              await confirmAction(
                "Uninstall “" + a.name + "”?",
                "This closes the app and removes its shortcuts, sign-ins and site data. You can still open the site in Tuff.",
                "Uninstall",
              )
            )
              await change("webApps.uninstall", { id: a.id });
          },
          "danger",
        ),
      ),
    ),
    !apps.length && row("No web apps installed", "Install a page as an app from the page menu."),
  );
}

async function sites() {
  const items = await call("sites.list");
  const chosen = section.startsWith("websites/") ? section.slice(9) : "";
  if (chosen) {
    const item = items.find((s) => s.origin === chosen);
    const opts = item?.permissions || {};
    const set = (key, value) => change("sites.set", { origin: chosen, key, value: value || null });
    const option = (key, label, choices) =>
      row(
        label,
        "",
        choice(label, choices, opts[key], (value) => set(key, value)),
      );
    const decisions = [
      ["allow", "Allow"],
      ["block", "Block"],
    ];
    const permissions = {
      camera: "Camera",
      microphone: "Microphone",
      geolocation: "Location",
      notifications: "Notifications",
      clipboard: "Clipboard",
      downloads: "Automatic downloads",
      files: "Files",
      fonts: "Fonts",
      midi: "MIDI",
      windows: "Window management",
      network: "Local network",
      sensors: "Sensors",
    };
    const content = {
      javascript: "JavaScript",
      popups: "Pop-ups",
      sound: "Sound",
      images: "Images",
      cookies: "Cookies",
    };
    const zoom = [
      ["", "Default"],
      ...[0.5, 0.67, 0.75, 0.8, 0.9, 1, 1.1, 1.25, 1.5, 1.75, 2].map((v) => [v, Math.round(v * 100) + "%"]),
    ];
    return [
      wrap(
        "actions",
        button("‹ All sites", () => go("websites")),
      ),
      group(
        chosen,
        ...Object.entries(permissions).map(([k, name]) => option(k, name, [["", "Ask"], ...decisions])),
        ...Object.entries(content).map(([k, name]) => option(k, name, [["", "Default"], ...decisions])),
        option("autoplay", "Autoplay", [
          ["", "Default"],
          ["allow", "Allow"],
          ["muted", "Muted only"],
          ["never", "Never"],
        ]),
        option("neverSleep", "Unloading", [
          ["", "Default"],
          ["allow", "Never"],
        ]),
        option("userAgent", "User agent", [
          ["", "Default"],
          ["safari", "Tuff"],
          ["chrome", "Chrome"],
          ["firefox", "Firefox"],
          ["macSafari", "Safari on a Mac"],
          ["custom", "Custom"],
        ]),
        opts.userAgent === "custom" &&
          row(
            "Custom string",
            opts.customUserAgent,
            button("Edit…", async () => {
              const result = await ask("Custom string", chosen, "Save", [
                ["User agent", field("User agent", opts.customUserAgent)],
              ]);
              if (result) await set("customUserAgent", result[0]);
            }),
          ),
        row(
          "Page zoom",
          "",
          choice("Page zoom", zoom, item?.zoom, (value) => set("zoom", value ? Number(value) : null)),
        ),
        row(
          "Reset permissions",
          "Use the defaults for this site.",
          button(
            "Reset…",
            async () => {
              if (await confirmAction("Reset this site?", chosen, "Reset")) {
                await call("sites.remove", { origin: chosen });
                go("websites");
              }
            },
            "danger",
          ),
        ),
      ),
    ];
  }
  const query = field("Search sites", "", "search"),
    list = wrap("card");
  function fill() {
    const matching = items
      .filter((item) => item.origin.includes(query.value.trim().toLowerCase()))
      .slice(0, 200);
    list.replaceChildren(
      ...matching.map((item) =>
        row(
          item.origin,
          Object.entries(item.permissions)
            .map(([k, v]) => k + " · " + v)
            .join(", "),
          button("Edit…", () => go("websites/" + item.origin)),
        ),
      ),
    );
    if (!matching.length)
      list.append(
        row(
          items.length ? "No sites match" : "No saved permissions",
          "Add a site to set its permissions and zoom.",
        ),
      );
  }
  query.oninput = fill;
  fill();
  const add = button("Add Site…", async () => {
    const result = await ask("Settings for a website", "Enter a website address.", "Open", [
      ["Website", nameField("example.com")],
    ]);
    if (!result) return;
    const url = new URL(result[0].includes("://") ? result[0] : "https://" + result[0]);
    if (!["http:", "https:"].includes(url.protocol) || url.username || url.password)
      return notice("Enter an HTTP or HTTPS website.");
    go("websites/" + url.origin);
  });
  return group("Sites", wrap("actions pad", query, add), list);
}

async function siteMods() {
  const mods = await call("sites.mods.list");
  async function edit(mod) {
    const css = node("textarea"),
      js = node("textarea");
    css.rows = js.rows = 6;
    css.spellcheck = js.spellcheck = false;
    css.value = mod?.css || "";
    js.value = mod?.js || "";
    const result = await ask(
      mod ? "Edit site mod" : "Add site mod",
      "Only add code you trust. Scripts can read and change pages on this site.",
      "Save",
      [
        ["Website", nameField("example.com", mod?.host)],
        ["Custom CSS", css],
        ["Custom JavaScript", js],
      ],
    );
    if (result)
      await change("sites.mods.set", { id: mod?.id, host: result[0], css: result[1], js: result[2] });
  }
  return group(
    "Per-Site Mods",
    row(
      "Site mods",
      "Customise a site with CSS or JavaScript.",
      button("Add Site Mod…", () => edit()),
    ),
    ...mods.map((m) =>
      row(
        m.host,
        [m.css && "CSS", m.js && "JavaScript", m.zappedSelectors.length + " hidden elements"]
          .filter(Boolean)
          .join(" · "),
        toggle("Enable " + m.host, m.enabled, (enabled) => change("sites.mods.set", { id: m.id, enabled })),
        m.zappedSelectors.length &&
          button("Unhide", () => change("sites.mods.set", { id: m.id, zappedSelectors: [] })),
        button("Edit…", () => edit(m)),
        button(
          "Remove…",
          async () => {
            if (await confirmAction("Remove this site mod?", m.host))
              await change("sites.mods.remove", { id: m.id });
          },
          "danger",
        ),
      ),
    ),
  );
}

async function links() {
  const [rules, data] = await Promise.all([call("links.list"), profilesList()]);
  const name = (id) => data.spaces.find((s) => s.id === id)?.name || "Current space";
  async function edit(rule) {
    const fields = [
      ["From app", field("Any app", rule?.sourceApp)],
      ["Link matches", field("example.com or example.com/path/*", rule?.hostPattern)],
      ["Open in space", choice("Space", optionsOf(data.spaces), rule?.spaceID || data.currentSpace)],
    ];
    const result = await ask(
      rule ? "Edit rule" : "New rule",
      "Match an app, a website, or both. The first matching rule wins.",
      "Save",
      fields,
    );
    if (!result) return;
    const [sourceApp, hostPattern, spaceID] = result;
    if (!sourceApp && !hostPattern) return notice("Enter an app or a website.");
    await change("links.save", {
      id: rule?.id,
      sourceApp,
      hostPattern,
      spaceID,
      enabled: rule?.enabled ?? true,
    });
  }
  const test = button("Test…", async () => {
    const result = await ask("Test a link", "This checks your rules without opening the page.", "Test", [
      ["App", field("Any app")],
      ["Website", nameField("https://example.com/")],
    ]);
    if (result) {
      const id = await call("links.match", { url: result[1], sender: result[0] });
      notice(id ? "Opens in " + name(id) : "No matching rule. This link opens in the current space.");
    }
  });
  return group(
    "Link Routing",
    row(
      "From app",
      "Open matching links in a space.",
      test,
      button("Add Rule…", () => edit()),
    ),
    ...rules.map((r, i) =>
      row(
        [r.sourceApp, r.hostPattern].filter(Boolean).join(" · "),
        name(r.spaceID),
        toggle("Enable rule", r.enabled, (enabled) => change("links.save", { ...r, enabled })),
        i > 0 && button("↑", () => change("links.move", { id: r.id, by: -1 })),
        i + 1 < rules.length && button("↓", () => change("links.move", { id: r.id, by: 1 })),
        button("Edit…", () => edit(r)),
        button(
          "Remove…",
          async () => {
            if (await confirmAction("Remove this rule?", r.hostPattern || r.sourceApp))
              await change("links.remove", { id: r.id });
          },
          "danger",
        ),
      ),
    ),
  );
}

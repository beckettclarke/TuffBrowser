async function importPage() {
  const [sources, data] = await Promise.all([call("import.sources"), profilesList()]);
  const message = node("small");
  const into = choice("Destination profile", optionsOf(data.profiles), data.currentProfile);
  const fields = wrap("card");
  async function run(method, params) {
    const version = generation;
    message.textContent = "Importing…";
    const args = { ...params, profile: into.value };
    try {
      const result = await call(method, args);
      if (!result || generation !== version) return;
      const problems = result.problems || [];
      if (result.locked && method === "import.run") {
        const key = await ask(
          "Unlock passwords",
          "Enter the primary password for the selected browser profile.",
          "Import",
          [["Primary password", field("Primary password", "", "password")]],
        );
        if (key) {
          const next = await call(method, { ...args, kinds: ["passwords"], primaryPassword: key[0] });
          if (next.locked) problems.push("The passwords stayed locked.");
          Object.assign(result.counts, next.counts);
          problems.push(...next.problems);
        }
      }
      const summary = await call("import.summary", result.counts);
      message.textContent = [summary.text, ...problems].join("\n");
    } finally {
      if (message.textContent === "Importing…") message.textContent = "";
    }
  }
  function selectSource(id) {
    const source = sources.find((s) => s.id === id);
    const from = choice("Source profile", optionsOf(source.profiles), source.profiles[0]?.id);
    const choices = source.kinds.map((k) => [k, toggle(k.title, true, () => {})]);
    const importNow = button(
      "Import",
      async () => {
        const kinds = choices.filter(([, el]) => el.checked).map(([k]) => k.id);
        if (!kinds.length) return notice("Choose at least one item to import.");
        await run("import.run", { source: id, from: from.value, kinds });
      },
      "primary",
    );
    fields.replaceChildren(
      row("Browser", "", choice("Browser", optionsOf(sources), id, selectSource)),
      ...(source.profiles.length > 1 ? [row("Its profile", "", from)] : []),
      ...choices.map(([k, control]) => row(k.title, "", control)),
      row("Import selected data", "The original browser keeps its data.", importNow),
    );
  }
  if (sources.length) selectSource(sources[0].id);
  else fields.append(row("No other browsers found", "You can import a file another browser exported."));
  return [
    group("From another browser", row("Into", "Choose the receiving profile.", into), fields),
    group(
      "From a file",
      row(
        "Choose an exported file",
        "Passwords as CSV, bookmarks as HTML, cookies.txt or an exported ZIP.",
        button("Choose a File…", () => run("import.pick", {})),
      ),
    ),
    message,
    group(
      "To a file",
      row(
        "Export bookmarks",
        "An HTML file that other browsers can import.",
        button("Export…", () => send({ cmd: "exportBookmarks" })),
      ),
    ),
  ];
}

const backupLabels = {
  settings: "Settings",
  spaces: "Spaces and profiles",
  tabs: "Open tabs",
  bookmarks: "Bookmarks",
  history: "History",
  passwords: "Passwords and autofill",
  cookies: "Cookies",
  extensions: "Extensions",
  sites: "Site settings and mods",
  downloads: "Downloads list",
};
function checklist(items, summaries = {}) {
  const toggles = new Map();
  const update = () => {
    if (toggles.has("tabs")) {
      const tabs = toggles.get("tabs");
      tabs.disabled = !toggles.get("spaces")?.checked;
      if (tabs.disabled) tabs.checked = false;
    }
  };
  const rows = items.map((key) => {
    const toggleBox = toggle(backupLabels[key], true, update);
    toggleBox.onchange = update;
    toggles.set(key, toggleBox);
    return row(backupLabels[key], summaries[key] || "", toggleBox);
  });
  update();
  const selected = () => items.filter((key) => toggles.get(key).checked);
  const all = (value) => {
    for (const el of toggles.values()) el.checked = value;
    update();
  };
  rows.unshift(
    row(
      "Include",
      "",
      button("All", () => all(true)),
      button("None", () => all(false)),
    ),
  );
  return { rows, selected };
}
async function backupPage() {
  const state = await call("backup.status");
  const frequency = choice(
    "Schedule",
    ["Off", "Daily", "Weekly"].map((s) => [s, s]),
    state.frequency,
    (value) => call("backup.schedule", { frequency: value }),
  );
  const auto = group(
    "Automatic backups",
    row(
      "Schedule",
      "Keep seven unencrypted copies of settings, spaces, tabs and bookmarks on this PC.",
      frequency,
    ),
    state.last && row("Last automatic backup", new Date(state.last).toLocaleString()),
  );
  const { rows, selected } = checklist(
    Object.keys(backupLabels).filter((k) => k !== "cookies" || capabilities.has("backup.cookies")),
  );
  const secure = toggle("Protect with a password", true, () => {});
  const status = node("small");
  const save = button(
    "Back Up…",
    async () => {
      const items = selected();
      if (!items.length) return notice("Choose what to back up.");
      let password;
      if (secure.checked) {
        const fields = [
          ["Password", field("Password", "", "password")],
          ["Confirm password", field("Repeat password", "", "password")],
        ];
        const result = await ask(
          "Protect your backup",
          "Keep the password somewhere safe. You’ll need it to restore this backup.",
          "Back Up",
          fields,
        );
        if (!result) return;
        if (!result[0] || result[0] !== result[1])
          return notice("Enter the same non-empty password in both fields.");
        password = result[0];
      } else if (
        !(await confirmAction(
          "Back up without a password?",
          "Anyone with the file can read the selected data and may be able to sign in to your accounts.",
          "Back Up",
        ))
      )
        return;
      const result = await call("backup.create", { items, password });
      status.textContent = result ? "Saved " + result.name + "\n" + result.path : "";
    },
    "primary",
  );
  const restore = wrap("");
  function startRestore() {
    restore.replaceChildren(
      group(
        "Restore",
        row(
          "Restore from a backup",
          "Choose a .tuffbackup file from Tuff on Windows or macOS.",
          button("Choose File…", async () => {
            const version = generation;
            let backup = await call("backup.open"),
              password;
            if (!backup || version !== generation) return;
            if (backup.locked) {
              const key = await ask("Unlock backup", backup.name, "Open", [
                ["Password", field("Backup password", "", "password")],
              ]);
              if (!key) return;
              password = key[0];
              backup = await call("backup.open", { path: backup.path, password });
            }
            if (!backup || version !== generation) return;
            const choices = checklist(
              backup.items.filter((key) => Object.hasOwn(backupLabels, key)),
              backup.summaries,
            );
            const stage = button(
              "Restore…",
              async () => {
                const items = choices.selected();
                if (!items.length) return notice("Choose what to restore.");
                if (
                  !(await confirmAction(
                    "Restore selected data?",
                    "Restoring replaces the selected data on this PC the next time Tuff starts.",
                    "Restore",
                  ))
                )
                  return;
                const params = { path: backup.path, password, items };
                let result = await call("backup.restore", params);
                if (result?.mapping && generation === version) {
                  const { sources, destinations, map } = result.mapping;
                  const fields = sources.map((p) => [
                    p.name,
                    choice(p.name, optionsOf(destinations), map?.[p.id]),
                  ]);
                  const answer = await ask(
                    "Match profiles",
                    "Choose a destination for each profile’s data.",
                    "Restore",
                    fields,
                    true,
                  );
                  if (!answer) return;
                  if (answer.some((v) => !v)) return notice("Choose a profile for each entry.");
                  params.map = Object.fromEntries(sources.map((p, i) => [p.id, answer[i]]));
                  result = await call("backup.restore", params);
                }
                if (!result?.staged) return notice("The backup could not be scheduled for restore.");
                restore.replaceChildren(
                  group(
                    "Restore",
                    row(
                      "Ready to restore",
                      "Restart Tuff to finish restoring your data.",
                      button("Restart Now", () => call("backup.restart"), "primary"),
                    ),
                  ),
                );
              },
              "danger",
            );
            restore.replaceChildren(
              group(
                "Restore",
                row(backup.name, backup.appVersion || "", button("Close", startRestore)),
                ...choices.rows,
                row("Replace selected data", "Takes effect on restart.", stage),
              ),
            );
          }),
        ),
      ),
    );
  }
  startRestore();
  return [
    auto,
    group(
      "Back up",
      ...rows,
      row("Protect with a password", "Encrypt the backup. You need this password to restore it.", secure),
      row("Create backup", "Downloaded files and your sync sign-in are excluded.", save),
    ),
    status,
    restore,
  ];
}

const { current, defaults, page, omitted } = JSON.parse(document.getElementById("initial").textContent);
const $ = (id) => document.getElementById(id);
const all = (selector, root = document) => Array.from(root.querySelectorAll(selector));
const main = document.querySelector("main"),
  nav = document.querySelector("nav"),
  query = $("query");
const bridge = window.chrome?.webview;
const pending = new Map(),
  capabilities = new Set();
let sequence = 0,
  generation = 0,
  section = "",
  recording = null,
  noticeTimer,
  spaceColour,
  currentSpace;
function send(message) {
  if (!bridge) throw Error("This action needs the Tuff window.");
  bridge.postMessage(message);
}
function call(method, params = {}) {
  return new Promise((resolve, reject) => {
    const id = ++sequence;
    const timer = setTimeout(() => {
      if (pending.delete(id)) reject(Error("Tuff didn’t answer. Try again."));
    }, 120000);
    pending.set(id, { resolve, reject, timer });
    try {
      send({ cmd: "service", method, params, id });
    } catch (error) {
      pending.delete(id);
      clearTimeout(timer);
      reject(error);
    }
  });
}
bridge?.addEventListener("message", (event) => {
  const data = event.data,
    task = pending.get(data?.id);
  if (data?.cmd === "show") return go(data.page);
  if (!task) return;
  pending.delete(data.id);
  clearTimeout(task.timer);
  if (data.error) task.reject(Error(String(data.error)));
  else task.resolve(data.result);
});

function notice(text) {
  const el = $("notice");
  clearTimeout(noticeTimer);
  el.textContent = text;
  el.hidden = false;
  noticeTimer = setTimeout(() => (el.hidden = true), 5000);
}
const node = (tag, cls = "", text = "") => {
  const e = document.createElement(tag);
  if (cls) e.className = cls;
  if (text) e.textContent = text;
  return e;
};
function wrap(cls, ...children) {
  const el = node("div", cls);
  el.append(...children.flat().filter(Boolean));
  return el;
}
function busy(el, fn) {
  return async () => {
    if (el.disabled) return;
    el.disabled = true;
    try {
      await fn();
    } catch (e) {
      notice(e.message);
    } finally {
      el.disabled = false;
    }
  };
}
function button(label, fn, cls = "") {
  const el = node("button", cls, label);
  el.onclick = busy(el, fn);
  return el;
}
function field(label, value = "", type = "text") {
  const el = node("input");
  el.type = type;
  el.placeholder = label;
  el.setAttribute("aria-label", label);
  el.autocomplete = "off";
  el.value = value ?? "";
  return el;
}
function toggle(label, checked, change) {
  const el = field(label, "", "checkbox");
  el.setAttribute("role", "switch");
  el.checked = !!checked;
  el.onchange = busy(el, async () => {
    try {
      if ((await change(el.checked)) === false) el.checked = !el.checked;
    } catch (e) {
      el.checked = !el.checked;
      throw e;
    }
  });
  return el;
}
function choice(label, options, value, change) {
  const el = node("select");
  el.setAttribute("aria-label", label);
  for (const [id, title] of options) el.add(new Option(title, id));
  el.value = value ?? "";
  if (change)
    el.onchange = busy(el, async () => {
      try {
        await change(el.value);
        value = el.value;
      } catch (e) {
        el.value = value ?? "";
        throw e;
      }
    });
  return el;
}
function row(title, detail, ...controls) {
  const el = wrap(
    "row",
    wrap("words", node("b", "", title), node("small", "", detail)),
    wrap("controls", ...controls),
  );
  el.dataset.anchor = title;
  return el;
}
function group(title, ...rows) {
  const block = node("div");
  if (title) {
    const header = node("h2", "", title);
    header.dataset.anchor = "group:" + title;
    block.append(header);
  }
  block.append(wrap("card", ...rows));
  return block;
}
function disclosure(title, ...rows) {
  const el = node("details", "card");
  el.dataset.anchor = "group:" + title;
  el.append(node("summary", "", title), ...rows);
  return el;
}
function ask(title, message, confirm, fields = [], danger = false) {
  return new Promise((resolve) => {
    const dialog = document.querySelector("dialog");
    if (dialog.open) return resolve(null);
    const heading = node("h2", "", title);
    heading.id = "dialog-title";
    dialog.replaceChildren(heading, node("p", "", message));
    for (const [name, input] of fields) {
      const label = node("label", "", name);
      label.append(input);
      dialog.append(label);
    }
    const cancel = node("button", "", "Cancel"),
      accept = node("button", danger ? "primary danger" : "primary", confirm);
    cancel.append(node("kbd", "", "Esc"));
    accept.append(node("kbd", "", danger ? "Ctrl ↵" : "↵"));
    dialog.append(wrap("actions", cancel, accept));
    let answer = null;
    cancel.onclick = () => dialog.close();
    accept.onclick = () => {
      for (const [, input] of fields) if (!input.reportValidity()) return;
      answer = fields.map(([, el]) => (el.type === "password" ? el.value : el.value.trim()));
      dialog.close();
    };
    dialog.onkeydown = (e) => {
      if (
        e.key === "Enter" &&
        e.target !== cancel &&
        e.target !== accept &&
        e.target.tagName !== "TEXTAREA"
      ) {
        e.preventDefault();
        if (!danger || e.ctrlKey) accept.click();
      }
    };
    dialog.onclose = () => {
      dialog.onclose = dialog.onkeydown = null;
      dialog.replaceChildren();
      resolve(answer);
    };
    dialog.showModal();
    (fields[0]?.[1] || cancel).focus();
  });
}
const confirmAction = (title, message, confirm = "Remove") => ask(title, message, confirm, [], true);
const nameField = (label, value = "") => {
  const input = field(label, value);
  input.required = true;
  input.pattern = ".*\\S.*";
  input.maxLength = 180;
  return input;
};

// Each request renders only into its own page generation. Leaving a page
// releases its profile data, stops polling and discards late replies.
async function load(id, draw, version = generation) {
  if (version !== generation) return;
  const target = $(id);
  if (!target.childElementCount) target.replaceChildren(node("small", "", "Loading…"));
  try {
    const children = await draw();
    if (version === generation && children) target.replaceChildren(...[children].flat().filter(Boolean));
  } catch (e) {
    if (version === generation)
      target.replaceChildren(
        group(
          "",
          row(
            "Couldn’t load this section",
            e.message,
            button("Try Again", () => load(id, draw)),
          ),
        ),
      );
  }
}
function refresh() {
  return show(section, null, true);
}
function commit(path, value) {
  const [group, key] = path.split(".");
  const keys = key ? [group, key] : [group];
  send({ cmd: "setting", path: keys, value });
  if (key) current[group][key] = value;
  else current[group] = value;
}
function set(path, value) {
  commit(path, value);
  updateControls();
}
function reset(themeOnly) {
  for (const [name, fields] of Object.entries(defaults)) {
    if (themeOnly && name !== "theme") continue;
    if (name === "windowsShortcuts") {
      commit(name, {});
      continue;
    }
    for (const [key, value] of Object.entries(fields)) {
      if (themeOnly && key.startsWith("loading")) continue;
      if (omitted.includes(key) || JSON.stringify(current[name][key]) !== JSON.stringify(value))
        commit(name + "." + key, value);
    }
  }
  if (!themeOnly) omitted.length = 0;
  updateControls();
  refresh();
}
const pathValue = (path) => {
  const [g, k] = path.split(".");
  return current[g][k];
};
const control = (path) => document.querySelector('[data-path="' + path + '"]');
const showRow = (path, visible) => (control(path).closest(".row").hidden = !visible);
function paint() {
  const theme = current.theme,
    root = document.documentElement;
  const shade = theme.useSpaceColors && /^#[\da-f]{6}$/i.test(spaceColour) ? spaceColour : theme.tintHex;
  const rgb = parseInt(shade.slice(1), 16);
  const light = 0.2126 * (rgb >> 16) + 0.7152 * ((rgb >> 8) & 255) + 0.0722 * (rgb & 255) >= 140.25;
  const lightMode = theme.appearance === "light" || (theme.appearance === "auto" && light);
  root.classList.toggle("light", lightMode);
  root.classList.toggle("contrast", lightMode !== light);
  root.classList.toggle("reduced", current.general.reduceMotion);
  root.style.setProperty("--tint", shade);
  root.style.setProperty("--loading", theme.loadingColorHex);
}
function updateControls() {
  paint();
  for (const el of all("[data-path]")) {
    const path = el.dataset.path,
      value = pathValue(path);
    if (el.type === "checkbox") el.checked = value;
    else if (el.type === "range") {
      el.value =
        el.max === "100" ? Math.round(value * 100) : el.max === "80" ? Math.round(100 - value * 100) : value;
      rangeText(el);
    } else if (el.tagName === "DIV") {
      for (const btn of all("button", el))
        btn.setAttribute("aria-pressed", String(btn.dataset.value === value));
    } else {
      if (el.tagName === "SELECT" && !Array.from(el.options).some((o) => o.value === String(value)))
        el.add(new Option(value, value));
      el.value = value;
    }
  }
  const { general, theme, advanced, mods } = current;
  showRow("theme.tintOpacity", ["glass", "vibrancy"].includes(theme.style));
  for (const p of ["theme.grain", "theme.sheen"]) showRow(p, theme.style !== "seamless");
  $("style-info").textContent = {
    glass: "The desktop shows through a blurred layer of colour.",
    vibrancy: "Windows’ frosted material with a light tint.",
    solid: "A flat, opaque colour.",
    seamless: "The tabs and page take on the colour of the page header.",
  }[theme.style];
  const tint = control("theme.tintHex");
  tint.disabled = theme.useSpaceColors && !currentSpace;
  tint.closest(".row").querySelector("b").textContent = theme.useSpaceColors
    ? "Current space colour"
    : "Tint";
  if (theme.useSpaceColors && spaceColour) tint.value = spaceColour;
  for (const p of ["general.animationSpeed", "general.animationBounce"])
    control(p).disabled = general.reduceMotion;
  showRow("advanced.customUserAgent", advanced.userAgent === "custom");
  showRow("search.customTemplate", general.searchEngine === "custom");
  const search = control("search.customTemplate");
  search.closest(".row").querySelector("small").textContent = !search.value
    ? "Use %s where the search terms go."
    : validTemplate(search.value)
      ? "Search terms replace %s."
      : "Use an HTTP or HTTPS address with %s. Google is used until then.";
  const engine = control("general.searchEngine").selectedOptions[0]?.text;
  const remote = control("general.searchSuggestions");
  remote.disabled = ["perplexity", "custom"].includes(general.searchEngine);
  if (remote.disabled) remote.checked = false;
  remote.closest(".row").querySelector("small").textContent = remote.disabled
    ? "This engine doesn’t offer suggestions."
    : "Send what you type to " + engine + " as you type.";
  $("bangs").hidden = !mods.bangs;
  for (const el of all("[data-optional]")) el.hidden = !capabilities.has(el.dataset.optional);
}
function validTemplate(text) {
  try {
    return text.includes("%s") && ["https:", "http:"].includes(new URL(text.replaceAll("%s", "q")).protocol);
  } catch {
    return false;
  }
}
function rangeText(el) {
  el.nextElementSibling.value = el.value + (Number(el.max) <= 100 && el.step === "2" ? "%" : "");
}
function bindControls() {
  for (const el of all("[data-path]")) {
    const path = el.dataset.path;
    if (el.tagName === "DIV") {
      for (const btn of all("button", el)) btn.onclick = () => set(path, btn.dataset.value);
      continue;
    }
    if (el.type === "range") el.oninput = () => rangeText(el);
    el.onchange = async () => {
      let value = el.value.trim();
      if (el.type === "checkbox") value = el.checked;
      else if (typeof pathValue(path) === "boolean") value = value === "true";
      else if (typeof pathValue(path) === "number")
        value =
          el.max === "80"
            ? (100 - Number(value)) / 100
            : el.max === "100"
              ? Number(value) / 100
              : Number(value);
      if (path === "theme.tintHex" && current.theme.useSpaceColors) {
        try {
          await call("spaces.update", { id: currentSpace, color: value });
          spaceColour = value;
        } catch (e) {
          notice(e.message);
        }
        return updateControls();
      }
      set(path, value);
    };
  }
  for (const el of all("[data-call]")) el.onclick = busy(el, () => call(el.dataset.call));
  for (const el of all("[data-cmd]")) el.onclick = () => send({ cmd: el.dataset.cmd });
  for (const el of all("[data-go]")) el.onclick = () => go(el.dataset.go);
  $("reset-theme").onclick = () => reset(true);
  $("reset").onclick = async () => {
    if (
      await confirmAction(
        "Reset all settings?",
        "Every setting and keyboard shortcut returns to its default. Spaces, tabs and extensions stay on this PC.",
        "Reset",
      )
    )
      reset(false);
  };
  $("choose-folder").onclick = busy($("choose-folder"), async () => {
    const path = await call("downloads.choose");
    if (path) set("downloads.folderPath", path);
  });
  $("export-settings").onclick = busy($("export-settings"), () => call("settings.export"));
  $("import-settings").onclick = busy($("import-settings"), async () => {
    const data = await call("settings.import");
    if (!data) return;
    for (const [group, fields] of Object.entries(defaults)) {
      if (group === "windowsShortcuts") {
        current[group] = {};
        for (const c of commands) {
          const binding = data[group]?.[c.id];
          if (typeof binding === "string") current[group][c.id] = binding;
        }
      }
      for (const key of Object.keys(fields)) current[group][key] = data[group]?.[key] ?? fields[key];
    }
    updateControls();
    omitted.length = 0;
    notice("Settings imported.");
  });
}

const pages = all("nav button");
function go(id, anchor) {
  query.value = "";
  search();
  show(id, anchor);
}
async function show(id, anchor, again = false) {
  const requested = id.split("/")[0];
  const key = pages.some((p) => p.dataset.go === requested) ? requested : "general";
  section = key === requested ? id : key;
  const version = ++generation;
  stopRecording();
  const article = $("page-" + key);
  for (const e of all("article")) e.hidden = e !== article;
  for (const p of pages) {
    if (p.dataset.go === key) p.setAttribute("aria-current", "page");
    else p.removeAttribute("aria-current");
  }
  const top = again ? main.scrollTop : 0;
  if (!again) {
    for (const slot of all(".slot")) slot.replaceChildren();
    main.scrollTop = 0;
    if (document.activeElement !== query) main.focus({ preventScroll: true });
  }
  const work = [];
  const draw = (name, fn) => work.push(load(name, fn, version));
  switch (key) {
    case "sync":
      draw("sync", syncPage);
      break;
    case "import":
      draw("import", importPage);
      break;
    case "backup":
      draw("backup", backupPage);
      break;
    case "spaces":
      draw("spaces", spacePage);
      break;
    case "passwords":
      draw("passwords", passwordPage);
      break;
    case "autofill":
      draw("autofill", autofillPage);
      break;
    case "extensions":
      draw("extensions", extensionPage);
      break;
    case "privacy":
      draw("blocking", blocking);
      draw("filters", filters);
      draw("website-data", websiteData);
      break;
    case "mods":
      draw("bangs", bangs);
      draw("site-mods", siteMods);
      draw("links", links);
      break;
    case "websites":
      draw("sites", sites);
      draw("web-apps", webApps);
      break;
    case "shortcuts":
      draw("shortcuts", shortcutPage);
      break;
    case "about":
      draw("about", about);
      break;
  }
  const target =
    anchor ||
    {
      "mods/sites": "group:Per-Site Mods",
      "mods/bangs": "DuckDuckGo Bangs",
      "mods/media": "Media Player",
      "mods/tracking": "Strip Tracking Parameters",
      "mods/cookies": "Hide Cookie Banners",
      "mods/links": "group:Link Routing",
    }[id];
  function highlight() {
    if (!target) return false;
    let el = all("[data-anchor]", article).find((e) => e.dataset.anchor === target && !e.hidden);
    if (!el && target === "Search URL") el = control("general.searchEngine").closest(".row");
    if (!el) return false;
    const details = el.closest("details");
    if (details) details.open = true;
    el.scrollIntoView({ block: "center" });
    el.classList.remove("flash");
    requestAnimationFrame(() => el.classList.add("flash"));
    return true;
  }
  const found = highlight();
  await Promise.all(work);
  if (generation !== version) return;
  if (again) main.scrollTop = top;
  else if (!found) highlight();
}
const fold = (text) =>
  text.toLowerCase().replaceAll("’", "'").replaceAll("colour", "color").replaceAll("favourite", "favorite");
function search() {
  const text = fold(query.value.trim()),
    words = text.split(/\s+/),
    list = $("results");
  list.replaceChildren();
  list.hidden = !text;
  nav.hidden = !!text;
  if (!text) return;
  const fits = (s) => words.every((w) => fold(s).includes(w));
  const matches = pages.filter((p) => fits(p.textContent + " " + p.dataset.terms));
  const add = ([id, title, area, anchor]) => {
    const p = pages.find((b) => b.dataset.go === id.split("/")[0]);
    if (!p) return;
    const btn = button("", () => go(id, anchor));
    btn.append(
      p.firstElementChild.cloneNode(true),
      wrap(
        "words",
        node("span", "", title),
        node("small", "", area === false ? "" : p.textContent + (area ? " › " + area : "")),
      ),
    );
    list.append(btn);
  };
  const named = (p) => fold(p.textContent).includes(text);
  const addPage = (p) => add([p.dataset.go, p.textContent, false]);
  matches.filter(named).forEach(addPage);
  const rank = ([, title]) => (fold(title).startsWith(text) ? 0 : fits(title) ? 1 : 2);
  index
    .filter(([, title, group, , terms]) => fits([title, group, terms].join(" ")))
    .sort((a, b) => rank(a) - rank(b))
    .slice(0, 40)
    .forEach(add);
  matches.filter((p) => !named(p)).forEach(addPage);
  if (!list.children.length) list.append(node("small", "pad", "No settings found"));
  list.scrollTop = 0;
}
// The browser snapshot uses a numeric index. The service can also
// supply already-resolved space and profile IDs.
async function profilesList() {
  const data = await call("profiles.list");
  const spaces = data.spaces.map((s) => ({
    ...s,
    color: s.color ?? s.colorHex,
    profileId: s.profileId ?? s.profile,
  }));
  const selected =
    typeof data.currentSpace === "number"
      ? spaces[data.currentSpace]
      : spaces.find((s) => s.id === data.currentSpace);
  return {
    ...data,
    spaces,
    currentSpace: selected?.id,
    currentProfile: data.currentProfile ?? selected?.profileId,
  };
}
function rememberSpaces(state) {
  currentSpace = state.currentSpace;
  spaceColour = state.spaces?.find((s) => s.id === currentSpace)?.color;
  updateControls();
}
function start() {
  bindControls();
  updateControls();
  query.oninput = search;
  query.onkeydown = (e) => {
    if (e.key === "Enter" || e.key === "ArrowDown") {
      const first = $("results").querySelector("button");
      if (first) {
        e.preventDefault();
        if (e.key === "Enter") first.click();
        else first.focus();
      }
    }
    if (e.key === "Escape") {
      query.value = "";
      search();
    }
  };
  document.addEventListener(
    "keydown",
    (e) => {
      if (recording) return recordKey(e);
      if (document.querySelector("dialog").open) return;
      if (e.ctrlKey && e.key.toLowerCase() === "f") {
        e.preventDefault();
        query.focus();
        query.select();
      }
    },
    true,
  );
  window.addEventListener("blur", stopRecording);
  const ready = call("settings.capabilities")
    .then((names) => {
      for (const key of names || []) capabilities.add(key);
      updateControls();
    })
    .catch(() => {});
  profilesList()
    .then(rememberSpaces)
    .catch(() => {});
  call("defaultBrowser.status")
    .then((on) => {
      const el = document.querySelector("[data-call=defaultBrowser]");
      if (on) {
        el.textContent = "Open Windows Settings";
        el.closest(".row").querySelector("small").textContent = "Links from other apps open in Tuff.";
      }
    })
    .catch(() => {});
  Promise.race([ready, wait(150)]).then(() => {
    if (!generation) show(page);
  });
}

const chord = (keys) => {
  const parts = keys
    .replace(/\+\+$/, "+=")
    .toUpperCase()
    .split("+")
    .map((k) => k.trim());
  const key = parts.pop();
  return ["CTRL", "ALT", "SHIFT"]
    .filter((k) => parts.includes(k))
    .concat(key)
    .join("+");
};
function activeKeys() {
  const custom = current.windowsShortcuts;
  const taken = new Map(),
    assigned = new Map();
  for (const [id, keys] of Object.entries(custom).sort()) if (keys) taken.set(chord(keys), id);
  for (const c of commands) {
    const keys = Object.hasOwn(custom, c.id) ? [custom[c.id]] : [c.keys, ...(c.also || [])];
    for (const key of keys.filter(Boolean)) {
      if (taken.has(chord(key)) && taken.get(chord(key)) !== c.id) continue;
      taken.set(chord(key), c.id);
      if (!assigned.has(c.id)) assigned.set(c.id, key);
    }
  }
  return { taken, assigned };
}
function stopRecording() {
  if (!recording) return;
  recording.chip.textContent = recording.label;
  recording.chip.classList.remove("recording");
  recording = null;
}
function recordKey(e) {
  e.preventDefault();
  e.stopImmediatePropagation();
  if (e.repeat || ["Control", "Alt", "Shift", "AltGraph", "Meta"].includes(e.key)) return;
  if (e.key === "Escape" && !e.shiftKey && !e.ctrlKey && !e.altKey) return stopRecording();
  const clear = ["Delete", "Backspace"].includes(e.key) && !e.ctrlKey && !e.altKey && !e.shiftKey;
  if (!clear && (e.metaKey || (e.ctrlKey && e.altKey) || !(e.ctrlKey || e.altKey || /^F\d+$/.test(e.key))))
    return (recording.chip.textContent = "Use Ctrl or Alt");
  const names = {
    Equal: "=",
    Minus: "-",
    Comma: ",",
    Period: ".",
    Slash: "/",
    Backslash: "\\",
    BracketLeft: "[",
    BracketRight: "]",
    Semicolon: ";",
    Quote: "'",
    Backquote: "\x60",
    Backspace: "Back",
    NumpadAdd: "Add",
    NumpadSubtract: "Subtract",
    Space: "Space",
  };
  const key = names[e.code] || e.code.replace(/^Key|^Digit|^Arrow/, "").replace(/^Numpad/, "NumPad") || e.key;
  if (!key || key === "Unidentified") return;
  const keys = clear
    ? ""
    : [e.ctrlKey && "Ctrl", e.altKey && "Alt", e.shiftKey && "Shift", key].filter(Boolean).join("+");
  const { id } = recording;
  stopRecording();
  const other = activeKeys().taken.get(chord(keys));
  const changes = { ...current.windowsShortcuts };
  if (other && other !== id) {
    if (Object.hasOwn(changes, other)) changes[other] = "";
    notice(keys + " moved from " + commands.find((c) => c.id === other).title + ".");
  }
  changes[id] = keys;
  saveKeys(changes);
}
function saveKeys(changes) {
  commit("windowsShortcuts", changes);
  load("shortcuts", shortcutPage);
}
function shortcutPage() {
  const { assigned } = activeKeys(),
    groups = new Map(),
    result = [];
  const changes = current.windowsShortcuts;
  if (Object.keys(changes).length)
    result.push(
      wrap(
        "actions",
        button("Restore All", () => saveKeys({})),
      ),
    );
  for (const c of commands) {
    if (!groups.has(c.group)) groups.set(c.group, []);
    const label = assigned.get(c.id) || "None";
    const chip = node("button", "", label);
    chip.setAttribute("aria-label", c.title + " shortcut, " + label);
    chip.onclick = () => {
      stopRecording();
      recording = { id: c.id, chip, label };
      chip.classList.add("recording");
      chip.textContent = "Press keys…";
    };
    chip.onblur = () => {
      if (recording?.chip === chip) stopRecording();
    };
    const reset =
      Object.hasOwn(changes, c.id) &&
      button("Restore", () => {
        const next = { ...changes };
        delete next[c.id];
        saveKeys(next);
      });
    groups.get(c.group).push(row(c.title.replace(/…$/, ""), "", chip, reset));
  }
  return [...result, ...Array.from(groups, ([name, rows]) => group(name, ...rows))];
}

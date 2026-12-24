namespace Tuff.Model;

public sealed record Command(string Id, string Title, string Group, string Keys = "", string[]? Also = null, string Symbol = "command")
{
    /// <summary>Its shortcut works however a page would use those keys (closing a tab, a new one…).</summary>
    public bool IsReserved { get; init; }
}

/// <summary>Everything the menus, shortcuts and command bar can do, once each. The Mac's menu bar is App/MainMenu.swift; keys
/// follow windows/PLAN.md: Ctrl for ⌘, never Ctrl+Alt (it's AltGr), and Windows' own habits first.</summary>
public static class Commands
{
    public static readonly Command[] All =
    [
        new("newTab", "New Tab", "File", "Ctrl+T", Symbol: "plus") { IsReserved = true },
        new("newWindow", "New Window", "File", "Ctrl+N", Symbol: "macwindow.badge.plus") { IsReserved = true },
        new("newIncognito", "New Incognito Window", "File", "Ctrl+Shift+N", Symbol: "eyeglasses") { IsReserved = true },
        new("newSpace", "New Space", "File", "Alt+Shift+S", Symbol: "square.stack.3d.up"),
        new("newFolder", "New Folder", "File", "Alt+Shift+N", Symbol: "folder"),
        new("openLocation", "Open Location…", "File", "Ctrl+L", ["Alt+D", "F6"], "globe"),
        new("openFile", "Open File…", "File", "Ctrl+O", Symbol: "doc"),
        new("closeTab", "Close Tab", "File", "Ctrl+W", ["Ctrl+F4"], "xmark") { IsReserved = true },
        new("closeWindow", "Close Window", "File", "Ctrl+Shift+W", Symbol: "xmark.square") { IsReserved = true },
        new("reopenWindow", "Reopen Closed Window", "File", "", Symbol: "macwindow"),
        new("reopenTab", "Reopen Closed Tab", "File", "Ctrl+Shift+T", Symbol: "arrow.uturn.backward") { IsReserved = true },
        new("savePage", "Save Page As…", "File", "Ctrl+S", Symbol: "square.and.arrow.down"),
        new("installApp", "Install Page as App…", "File", "", Symbol: "app.badge"),
        new("import", "Import from Another Browser…", "File", "", Symbol: "square.and.arrow.down.on.square"),
        new("share", "Share Page…", "File", "", Symbol: "square.and.arrow.up"),
        new("print", "Print…", "File", "Ctrl+P", Symbol: "printer"),

        new("find", "Find…", "Edit", "Ctrl+F", Symbol: "magnifyingglass"),
        new("findNext", "Find Next", "Edit", "Ctrl+G", ["F3"], "chevron.down"),
        new("findPrevious", "Find Previous", "Edit", "Ctrl+Shift+G", ["Shift+F3"], "chevron.up"),
        new("copyLink", "Copy Link", "Edit", "Ctrl+Shift+C", Symbol: "link"),
        new("copyCleanLink", "Copy Clean Link", "Edit", "", Symbol: "link"),
        new("copyMarkdown", "Copy as Markdown Link", "Edit", "", Symbol: "link"),
        new("pasteAndGo", "Paste and Go", "Edit", "", Symbol: "doc.on.clipboard"),

        new("toggleSidebar", "Toggle Sidebar", "View", "Ctrl+B", Symbol: "sidebar.left"),
        new("toggleSidePanel", "Extension Panel", "View", "Alt+Shift+P", Symbol: "sidebar.right"),
        new("toggleTopBar", "Hide the Top Bar", "View", "", Symbol: "menubar.rectangle"),
        new("toggleLayout", "Horizontal Tabs", "View", "", Symbol: "rectangle.topthird.inset.filled"),
        new("split", "New Split View…", "View", "Ctrl+\\", Symbol: "rectangle.split.2x1"),
        new("splitFocus", "Switch Split Side", "View", "Alt+\\", Symbol: "arrow.left.arrow.right"),
        new("splitSwap", "Swap Split Sides", "View", "Ctrl+Shift+\\", Symbol: "arrow.left.arrow.right"),
        new("splitClose", "Close Split View", "View", "", Symbol: "rectangle"),
        new("reload", "Reload Page", "View", "Ctrl+R", ["F5"], "arrow.clockwise"),
        new("reloadHard", "Reload From Origin", "View", "Ctrl+Shift+R", ["Ctrl+F5"], "arrow.clockwise"),
        new("stop", "Stop", "View", "", Symbol: "xmark"),
        new("viewSource", "View Source", "View", "Ctrl+U", Symbol: "chevron.left.forwardslash.chevron.right"),
        new("zoomReset", "Actual Size", "View", "Ctrl+0", ["Ctrl+NumPad0"], "1.magnifyingglass"),
        new("zoomIn", "Zoom In", "View", "Ctrl+=", ["Ctrl+Shift+=", "Ctrl+Add"], "plus.magnifyingglass"),
        new("zoomOut", "Zoom Out", "View", "Ctrl+-", ["Ctrl+Subtract"], "minus.magnifyingglass"),
        new("fullScreen", "Full Screen", "View", "F11", Symbol: "arrow.up.left.and.arrow.down.right"),
        new("screenshot", "Take Screenshot…", "View", "Ctrl+Shift+S", Symbol: "camera"),
        new("screenshotArea", "Screenshot of an Area…", "View", "", Symbol: "crop"),
        new("screenshotVisible", "Screenshot of the Visible Page", "View", "", Symbol: "camera"),
        new("translate", "Translate Page", "View", "Alt+Shift+T", Symbol: "translate"),
        new("zap", "Hide an Element on This Site…", "View", "", Symbol: "dot.circle.and.pointer.arrow"),
        new("pictureInPicture", "Picture in Picture", "View", "", Symbol: "pip"),
        new("reader", "Reader Mode", "View", "Alt+Shift+R", Symbol: "doc.plaintext"),
        new("devTools", "Developer Tools", "View", "Ctrl+Shift+I", ["F12"], "hammer"),

        new("back", "Back", "History", "Alt+Left", ["BrowserBack"], "chevron.left"),
        new("forward", "Forward", "History", "Alt+Right", ["BrowserForward"], "chevron.right"),
        new("history", "Show All History", "History", "Ctrl+H", Symbol: "clock"),
        new("downloads", "Show Downloads", "History", "Ctrl+J", Symbol: "arrow.down.circle"),
        new("clearHistory", "Clear History…", "History", "Ctrl+Shift+Delete", Symbol: "trash"),

        new("bookmark", "Bookmark This Page", "Bookmarks", "Ctrl+D", Symbol: "star"),
        new("bookmarks", "Show All Bookmarks", "Bookmarks", "Ctrl+Shift+O", Symbol: "star"),
        new("bookmarksBar", "Show Bookmarks Bar", "Bookmarks", "Ctrl+Shift+B", Symbol: "menubar.rectangle"),

        new("newBookmarkFolder", "New Bookmark Folder…", "Bookmarks", "", Symbol: "folder.badge.plus"),
        new("importBookmarks", "Import Bookmarks…", "Bookmarks", "", Symbol: "square.and.arrow.down"),
        new("exportBookmarks", "Export Bookmarks…", "Bookmarks", "", Symbol: "square.and.arrow.up"),

        new("nextTab", "Next Tab", "Tabs", "Ctrl+Tab", ["Ctrl+PageDown"], "arrow.down") { IsReserved = true },
        new("previousTab", "Previous Tab", "Tabs", "Ctrl+Shift+Tab", ["Ctrl+PageUp"], "arrow.up") { IsReserved = true },
        new("pin", "Pin Tab", "Tabs", "Alt+P", Symbol: "pin"),
        new("favorite", "Add to Favourites", "Tabs", "", Symbol: "star"),
        new("duplicate", "Duplicate Tab", "Tabs", "", Symbol: "plus.square.on.square"),
        new("mute", "Mute Tab", "Tabs", "Ctrl+M", Symbol: "speaker.slash"),
        new("rename", "Rename Tab…", "Tabs", "F2", Symbol: "pencil"),
        new("closeDuplicates", "Close Duplicate Tabs", "Tabs", "", Symbol: "square.on.square"),
        .. Enumerable.Range(1, 9).Select(n => new Command($"tab{n}", n == 9 ? "Last Tab" : $"Tab {n}", "Tabs", $"Ctrl+{n}", Symbol: "square.on.square")),

        new("nextSpace", "Next Space", "Spaces", "Alt+Shift+Right", Symbol: "chevron.right"),
        new("previousSpace", "Previous Space", "Spaces", "Alt+Shift+Left", Symbol: "chevron.left"),
        .. Enumerable.Range(1, 9).Select(n => new Command($"space{n}", $"Space {n}", "Spaces", $"Alt+{n}", Symbol: "square.stack.3d.up")),

        new("minimize", "Minimize", "Window", "", Symbol: "minus"),
        new("maximize", "Maximize", "Window", "", Symbol: "macwindow"),
        new("allToFront", "Bring All to Front", "Window", "", Symbol: "macwindow.on.rectangle"),
        new("taskManager", "Task Manager", "Window", "Shift+Escape", Symbol: "chart.bar"),

        new("whatsNew", "What’s New in Tuff", "Help", "", Symbol: "sparkles"),
        new("welcome", "Set Up Tuff…", "Help", "", Symbol: "hand.wave"),
        new("shortcuts", "Keyboard Shortcuts", "Help", "Ctrl+Shift+/", Symbol: "keyboard"),

        new("settings", "Settings…", "Tuff", "Ctrl+,", Symbol: "gearshape"),
        new("extensions", "Extensions…", "Tuff", "Ctrl+Shift+E", Symbol: "puzzlepiece.extension"),
        new("about", "About Tuff", "Tuff", "", Symbol: "info.circle"),
        new("checkUpdates", "Check for Updates…", "Tuff", "", Symbol: "arrow.down.circle"),
        new("quit", "Quit Tuff", "Tuff", "", Symbol: "power"),
    ];

    private static readonly Dictionary<string, Command> ById = All.ToDictionary(c => c.Id);
    public static Command Get(string id) => ById[id];
    public static bool Exists(string id) => ById.ContainsKey(id);

    /// <summary>Commands the command bar offers for typed text, best first. Every word has to be in the title or its group.</summary>
    public static IReadOnlyList<Command> Matching(string query, int limit)
    {
        var words = query.ToLowerInvariant().Split(' ', StringSplitOptions.RemoveEmptyEntries);
        if (words.Length == 0 || query.Trim().Length < 2) return [];
        return [.. All.Where(c => !char.IsDigit(c.Id[^1]) && words.All(w => $"{c.Title} {c.Group}".Contains(w, StringComparison.OrdinalIgnoreCase)))
            .OrderByDescending(c => c.Title.StartsWith(query, StringComparison.OrdinalIgnoreCase))
            .ThenByDescending(c => c.Title.Split(' ').Any(w => w.StartsWith(words[0], StringComparison.OrdinalIgnoreCase)))
            .ThenBy(c => c.Title.Length).Take(limit)];
    }
}

/// <summary>Which keys do what now: the table's, with the user's changes.</summary>
public sealed class Shortcuts
{
    private readonly Dictionary<string, string> _commandByKeys = new(StringComparer.OrdinalIgnoreCase);
    private readonly Dictionary<string, string> _keysByCommand = [];

    public Shortcuts(IReadOnlyDictionary<string, string>? changes = null)
    {
        changes ??= new Dictionary<string, string>();
        // The user's own first: keys given to one command are taken from whichever had them.
        foreach (var (id, keys) in changes)
        {
            if (!Commands.Exists(id)) continue;
            _keysByCommand[id] = keys;
            if (keys.Length > 0) _commandByKeys[Normalize(keys)] = id;
        }
        foreach (var command in Commands.All)
        {
            if (changes.ContainsKey(command.Id)) continue;
            foreach (var keys in (command.Also ?? []).Prepend(command.Keys))
                if (keys.Length > 0 && _commandByKeys.TryAdd(Normalize(keys), command.Id)) _keysByCommand.TryAdd(command.Id, keys);
        }
    }

    public Command? Find(string keys) => _commandByKeys.TryGetValue(Normalize(keys), out var id) ? Commands.Get(id) : null;
    /// <summary>The keys to show for a command; null for none.</summary>
    public string? Keys(string id) => _keysByCommand.TryGetValue(id, out var keys) && keys.Length > 0 ? keys : null;
    /// <summary>A tooltip: the title, with the keys if it has any.</summary>
    public string Help(string id, string? title = null) => (title ?? Commands.Get(id).Title) + (Keys(id) is { } keys ? $" ({keys})" : "");

    /// <summary>The modifiers in one order, so "Shift+Ctrl+K" and "Ctrl+Shift+K" are the same.</summary>
    public static string Normalize(string keys)
    {
        // "Ctrl++" would split into nothing: the key after the last joiner may itself be a plus.
        var plus = keys.EndsWith("++");
        var parts = (plus ? keys[..^2] : keys).Split('+', StringSplitOptions.RemoveEmptyEntries | StringSplitOptions.TrimEntries).ToList();
        var key = plus ? "=" : parts.Count > 0 ? parts[^1] : "";
        if (!plus && parts.Count > 0) parts.RemoveAt(parts.Count - 1);
        bool Has(string name) => parts.Contains(name, StringComparer.OrdinalIgnoreCase);
        return (Has("Ctrl") ? "Ctrl+" : "") + (Has("Alt") ? "Alt+" : "") + (Has("Shift") ? "Shift+" : "") + key.ToUpperInvariant();
    }
}

using System.Text.Json.Nodes;
using Tuff.Model;

namespace Tuff;

/// <summary>What Tuff can be told with `Tuff.exe …`, also while it runs: the taskbar's list uses it, and scripts, as AppleScript does on the
/// Mac (App/Scripting.swift). windows/README.md lists it.</summary>
public static class CommandLine
{
    /// <summary>Does what the words say. Whether any of them opened or chose something.</summary>
    /// <param name="sender">The program that did (`LinkRoutes`).</param>
    public static bool Run(MainWindow window, IReadOnlyList<string> words, string? sender = null)
    {
        // What Windows starts Tuff with for a link or a file. Nothing in one can be taken for a command.
        if (words.Count > 0 && words[0] == "--open") return Links(window, [.. words.Skip(1)], sender);
        var did = false;
        for (var i = 0; i < words.Count; i++)
        {
            string? Next() => i + 1 < words.Count && !words[i + 1].StartsWith('-') ? words[++i] : null;
            Tab? Named(string? id) => id is null ? window.Browser.SelectedTab : App.Windows.SelectMany(w => w.Browser.AllTabs).FirstOrDefault(t => t.Id.ToString().Equals(id, StringComparison.OrdinalIgnoreCase));
            Page? PageOf(string? id) => Named(id)?.Page as Page;
            var word = words[i];
            did |= word.StartsWith("--");
            switch (word)
            {
                case "--new-tab": if (Next() is { } url) _ = Open(window, url); else window.Run("newTab"); break;
                case "--new-window": Fresh(Next(), isPrivate: false); break;
                case "--incognito": Fresh(Next(), isPrivate: true); break;
                case "--go": if (Next() is { } to && window.Browser.SelectedTab is { } tab) _ = Go(window, tab, to); break;
                case "--space":
                    var space = Next();
                    var index = App.MainBrowser.Spaces.FindIndex(s => s.Id.ToString().Equals(space, StringComparison.OrdinalIgnoreCase) || s.Name.Equals(space, StringComparison.CurrentCultureIgnoreCase));
                    if (index < 0) break;
                    App.MainBrowser.SwitchSpace(index);
                    (App.Windows.FirstOrDefault(w => w.Browser == App.MainBrowser) ?? App.NewWindow()).BringForward();
                    break;
                case "--reopen":
                    var closed = Next();
                    if (App.MainBrowser.ClosedTabs.FirstOrDefault(t => t.Id.ToString().Equals(closed, StringComparison.OrdinalIgnoreCase)) is not { } found) break;
                    (App.Windows.FirstOrDefault(w => w.Browser == App.MainBrowser) ?? App.NewWindow()).BringForward();
                    App.MainBrowser.ReopenClosedTab(found);
                    break;
                case "--select":
                    if (Named(Next()) is not { } chosen || App.Windows.FirstOrDefault(w => w.Browser.AllTabs.Contains(chosen)) is not { } its) break;
                    its.Browser.Select(chosen);
                    its.BringForward();
                    break;
                case "--close": if (Named(Next()) is { } done) App.Windows.First(w => w.Browser.AllTabs.Contains(done)).Browser.Close(done); break;
                case "--reload": PageOf(Next())?.Reload(); break;
                case "--back": PageOf(Next())?.Back(); break;
                case "--forward": PageOf(Next())?.Forward(); break;
                case "--command": if (Next() is { } id && Commands.Exists(id)) window.Run(id); break;
                case "--tabs": if (Next() is { } file) Write(file); break;
                default: did |= Links(window, [word], sender); break;
            }
        }
        return did;
    }

    private static bool Links(MainWindow window, IReadOnlyList<string> words, string? sender)
    {
        var did = false;
        foreach (var word in words)
        {
            if (word.StartsWith('-')) continue;
            // Never one of Tuff's own pages: any app or website can start Tuff with a link.
            if (Torrents.Open(window, word)) { }
            else if (File.Exists(word)) window.Browser.NewTab(new Uri(Path.GetFullPath(word)).AbsoluteUri);
            else if (Uri.TryCreate(word, UriKind.Absolute, out var uri) && uri.Scheme is "http" or "https")
            {
                var (to, space) = App.LinkRoutes.Destination(uri.AbsoluteUri, sender, window);
                to.Browser.NewTab(uri.AbsoluteUri, space: space);
                if (to != window) to.BringForward();
            }
            else continue;
            did = true;
        }
        return did;
    }

    private static async Task Open(MainWindow window, string text) => window.Browser.NewTab(await MainWindow.Resolve(text));
    private static async Task Go(MainWindow window, Tab tab, string text) => window.Navigate(tab, await MainWindow.Resolve(text));

    private static void Fresh(string? url, bool isPrivate)
    {
        var window = App.NewWindow(isPrivate, isEmpty: url is not null);
        if (url is not null) _ = Open(window, url);
    }

    /// <summary>Every tab of every window, as JSON: `[{"window":1,"incognito":false,"id":…,"title":…,"url":…,"space":…,"active":true,"loading":false}]`.</summary>
    private static void Write(string file)
    {
        var all = new JsonArray();
        var windows = App.BrowserWindows.ToList();
        for (var i = 0; i < windows.Count; i++)
        {
            var browser = windows[i].Browser;
            foreach (var tab in browser.AllTabs)
                all.Add(new JsonObject
                {
                    ["window"] = i + 1, ["incognito"] = browser.IsPrivate, ["id"] = tab.Id.ToString(), ["title"] = tab.DisplayTitle, ["url"] = tab.Url, ["space"] = browser.SpaceOf(tab)?.Name,
                    ["active"] = browser.SelectedTab == tab, ["loading"] = tab.IsLoading,
                });
        }
        try { File.WriteAllText(file, all.ToJsonString(new() { WriteIndented = true })); }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException or ArgumentException) { Log.Write($"--tabs: {e.Message}"); }
    }
}

using System.Text.Json.Nodes;
using System.Runtime.InteropServices;
using System.Text.Json;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media.Imaging;
using Tuff.Model;
using Windows.Foundation;

#if DEBUG
namespace Tuff;

/// <summary>Runs `TUFF_DEBUG_SCRIPT`: commands split by ";" or new lines, for trying a build without hands on it (the Mac's is
/// Support/DebugHooks.swift). What they find goes in the log, and to `TUFF_DEBUG_LOG` if it's set. Debug builds only: it can do
/// anything the user can.
///
///   wait 2            seconds
///   load              until the page showing has loaded (30 s at most)
///   open &lt;url&gt;        a new tab
///   go &lt;url&gt;          in this tab
///   run &lt;command&gt;     one of `Commands.All`, by ID
///   type &lt;text&gt;       real key presses, to whatever has the keyboard
///   key Ctrl+T        a real key press
///   js &lt;script&gt;       in the page
///   prompt yes|no     answers the card on screen
///   set &lt;json&gt;        changes settings, as an export has them
///   snap &lt;file&gt;       a picture of the window as it is on the screen
///   frames &lt;file&gt;     eight pictures as fast as they can be taken, of what's moving
///   top [off]         the bar at the top, when it hides, and what the window is held by
///   pointer x,y       moves the pointer there in the window, if nobody is using the PC
///   pagemenu          the one behind the button in the address
///   click &lt;name&gt;      a button, by its tooltip
///   shotarea x,y,w,h  a screenshot of that part
///   addspace          a new space, without its card
///   folder &lt;n&gt; open|color &lt;name&gt;|icon &lt;symbol&gt;|pick  the space's folder
///   settings &lt;section&gt; opens it in settings; scrollsettings &lt;y&gt; scrolls it; snapsettings &lt;file&gt; takes a picture of it
///   update [download|restart|later]  what the updater is doing; snapupdate &lt;file&gt; takes a picture of its window
///   menu              what Tuff's menu says
///   extension add|load|click|list &lt;id or path&gt;  one from the Chrome Web Store
///   dump              the tabs and spaces
///   register [off]    puts Tuff in Windows' list of browsers, or takes it out
///   downloads [add &lt;url&gt;|pause|resume|wait]  the downloads list, after doing that
///   data [remove &lt;site&gt;|all]  which sites keep data
///   backup &lt;file&gt; [password] [items…]   makes one; restore &lt;file&gt; [password] [items…] puts one back, and Tuff starts again
///   openbackup &lt;file&gt;  shows it in settings
///   import &lt;browser&gt; [kinds…]  from its first profile, as the Import button does
///   gc                clears unused memory now, which brings out crashes that would come at random
///   quit</summary>
public static partial class DebugScript
{
    private static StreamWriter? s_log;

    public static void Start(MainWindow window)
    {
        if (Environment.GetEnvironmentVariable("TUFF_DEBUG_SCRIPT") is not { Length: > 0 } script) return;
        if (Environment.GetEnvironmentVariable("TUFF_DEBUG_LOG") is { Length: > 0 } file) s_log = new StreamWriter(file) { AutoFlush = true };
        _ = Run(window, script);
    }

    private static string Rows(IEnumerable<PinnedItem> items) => string.Join(" · ", items.Select(i => i is Folder f ? $"{f.Name}[{Rows(f.Items)}]" : ((Tab)i).DisplayTitle));

    private static void Say(string text)
    {
        Log.Write("script: " + text);
        s_log?.WriteLine(text);
    }

    private static async Task Run(MainWindow first, string script)
    {
        await Task.Delay(500);
        ToFront(first.Handle);
        await Task.Delay(200);
        if (!InFront()) Say("another window is in front: keys won’t be pressed");
        foreach (var line in script.Split(['\n', ';'], StringSplitOptions.TrimEntries | StringSplitOptions.RemoveEmptyEntries))
        {
            Say("> " + line);
            var space = line.IndexOf(' ');
            var (command, rest) = space < 0 ? (line, "") : (line[..space], line[(space + 1)..].Trim());
            try { await Do(App.ActiveWindow ?? first, command, rest); }
            catch (Exception e) { Say("FAILED: " + e); }
        }
        Say("done");
    }

    private static async Task Do(MainWindow window, string command, string rest)
    {
        var browser = window.Browser;
        switch (command)
        {
            case "wait": await Task.Delay((int)(double.Parse(rest, System.Globalization.CultureInfo.InvariantCulture) * 1000)); break;
            case "load":
                var clock = System.Diagnostics.Stopwatch.StartNew();
                for (var i = 0; i < 300; i++)
                {
                    await Task.Delay(100);
                    if (browser.SelectedTab is { IsLoading: false, Page: Page { Ready.IsCompleted: true } } && i > 3) break;
                }
                Say($"loaded in {clock.ElapsedMilliseconds} ms {browser.SelectedTab?.Url} “{browser.SelectedTab?.Title}”{(window.SelectedPage?.Failed is { } failed ? " FAILED " + failed : "")}");
                break;
            case "open": window.Open(rest); break;
            case "go": if (browser.SelectedTab is { } tab) window.Navigate(tab, rest); break;
            case "run": window.Run(rest); break;
            case "js": Say((await (window.SelectedPage?.Run(rest) ?? Task.FromResult<System.Text.Json.Nodes.JsonNode?>(null)))?.ToJsonString() ?? "null"); break;
            case "prompt": Say(window.Prompts.Current?.Title ?? "no prompt"); window.Prompts.Resolve(rest == "yes"); break;
            case "set": App.Settings.Import(rest.Contains("\"theme\"") ? rest : "{\"theme\":{}," + rest.TrimStart('{')); break;
            // site <address> <what> [choice]
            case "site": if (rest.Split(' ') is [var address, var kindOf, .. var choice]) { App.Sites.Set(address, kindOf, choice.FirstOrDefault()); Say(App.Sites.Get(address, kindOf) ?? "none"); } break;
            case "state": if (browser.SelectedTab is { } its) Say($"{its.DisplayTitle}: loading {its.IsLoading}, playing {its.IsPlaying}, floating {string.Join(" ", browser.AllTabs.Where(t => t.IsFloating).Select(t => t.DisplayTitle))}, header {window.SelectedPage?.HeaderColor}"); break;
            case "type": foreach (var c in rest) { Press(0, c); await Task.Delay(12); } break;
            case "key": Chord(rest); break;
            case "snap": await Snap(window, rest); break;
            case "frames":
                var (wide, tall, taken) = (window.AppWindow.Size.Width, window.AppWindow.Size.Height, new List<byte[]>());
                for (var i = 0; i < 8; i++) { await Task.Delay(15); taken.Add(Draw(window.Handle, wide, tall)); }
                for (var i = 0; i < 8; i++) await Save(taken[i], wide, tall, Path.ChangeExtension(rest, $".{i}.png"));
                break;
            case "top":
                window.StaysOpen = true;
                window.ShowTop(rest != "off");
                await Task.Delay(600);
                foreach (var kind in new[] { Microsoft.UI.Input.NonClientRegionKind.Caption, Microsoft.UI.Input.NonClientRegionKind.Passthrough })
                    Say($"{kind}: {string.Join(" ", Microsoft.UI.Input.InputNonClientPointerSource.GetForWindowId(window.AppWindow.Id).GetRegionRects(kind).Select(r => $"{r.X},{r.Y} {r.Width}×{r.Height}"))}");
                break;
            case "pointer":
                // Someone's own hand on the mouse comes first.
                var input = new LastInput { Size = 8 };
                if (!GetLastInputInfo(ref input) || (uint)Environment.TickCount - input.Time < 20_000 || !InFront()) { Say("someone is using the PC: the pointer wasn’t moved"); break; }
                var to = rest.Split(',').Select(int.Parse).ToArray();
                SetCursorPos(window.AppWindow.Position.X + to[0], window.AppWindow.Position.Y + to[1]);
                break;
            // What every menu under the open one says.
            // rightclick <x> <y>: on the page, in its own points. pick <title>: an item of the open menu, or of its submenus.
            case "rightclick":
                foreach (var type in new[] { "mousePressed", "mouseReleased" })
                    if (window.SelectedPage?.Core is { } clicked && rest.Split(' ') is [var rx, var ry]) await Engine.Devtools(clicked, "Input.dispatchMouseEvent", $$"""{"type":"{{type}}","x":{{rx}},"y":{{ry}},"button":"right","clickCount":1}""");
                await Task.Delay(600);
                break;
            // The open menu, which is a window of its own that `snap` doesn't get.
            case "snapmenu":
                foreach (var popup in Microsoft.UI.Xaml.Media.VisualTreeHelper.GetOpenPopupsForXamlRoot(window.Content.XamlRoot).Where(p => p.Child is MenuFlyoutPresenter))
                {
                    var target = new RenderTargetBitmap();
                    await target.RenderAsync(popup.Child);
                    await Save(System.Runtime.InteropServices.WindowsRuntime.WindowsRuntimeBufferExtensions.ToArray(await target.GetPixelsAsync()), target.PixelWidth, target.PixelHeight, rest);
                }
                break;
            case "pick":
                static IEnumerable<MenuFlyoutItemBase> All(IEnumerable<MenuFlyoutItemBase> items) => items.SelectMany(i => i is MenuFlyoutSubItem sub ? All(sub.Items) : [i]);
                if (All((window.OpenMenu as MenuFlyout)?.Items ?? []).OfType<MenuFlyoutItem>().FirstOrDefault(i => i.Text == rest) is { } picked)
                    ((Microsoft.UI.Xaml.Automation.Provider.IInvokeProvider)new Microsoft.UI.Xaml.Automation.Peers.MenuFlyoutItemAutomationPeer(picked).GetPattern(Microsoft.UI.Xaml.Automation.Peers.PatternInterface.Invoke)).Invoke();
                else Say("no such item");
                window.OpenMenu?.Hide();
                break;
            case "openmenu":
                static string Deep(IEnumerable<MenuFlyoutItemBase> items) => string.Join(" | ", items.Select(i => i is MenuFlyoutSubItem sub ? $"{sub.Text} [{Deep(sub.Items)}]" : Menu.Titles([i]).First()));
                Say(Deep((window.OpenMenu as MenuFlyout)?.Items ?? []));
                window.OpenMenu?.Hide();
                break;
            case "webapp":
                if (rest.StartsWith("open ")) WebApps.Open(WebApps.Installed().First(a => a.Name == rest[5..]));
                Say(string.Join(" | ", WebApps.Installed().Select(a => $"{a.Name} {a.StartUrl} in {a.Scope} {a.ThemeColor} {a.Window} {a.Shortcut}")) + $" here: {window.WebApp?.Name} peek: {window.Peeked?.Tab.Url}");
                break;
            case "leave": if (window.SelectedPage is { } left) WebApps.OpenInTuff(rest.Length > 0 ? rest : left.Tab.Url!); break;
            case "inspector": if (window.SelectedPage?.Card.Inspector is not { } inspector) Say("no inspector"); else if (rest == "turn") inspector.Turn(); else if (rest == "detach") inspector.Detach(); else Say("open"); break;
            case "peek": window.Peek(rest); break;
            case "swipe": foreach (var step in rest.Split(' ')) { window.Swipe(double.Parse(step)); await Task.Delay(16); } break;
            case "backlist": await BackList.Show(window, (Microsoft.UI.Xaml.FrameworkElement)window.Content, rest == "forward" ? 1 : -1); break;
            case "count": if (window.SelectedPage is { } counted) Say((await App.Blocker.Count(counted)).ToString()); break;
            case "cli": App.Reactivate(rest.Split(' ')); break;
            case "windows": Say(string.Join(" | ", App.Windows.Select(w => $"{w.Title}{(w.Browser == App.MainBrowser ? " (main)" : "")} {w.Browser.WindowPlacement}")) + " closed: " + string.Join(" | ", App.ClosedWindows.Select(c => c.Title))); break;
            case "closewindow": App.Windows[int.Parse(rest)].CloseNow(); break;
            case "suggest": window.Run("newTab"); await Task.Delay(400); foreach (var c in rest) { Press(0, c); await Task.Delay(12); } await Task.Delay(500); Say(window.BarSays); window.CloseBar(); break;
            case "exportbookmarks": Say(await BookmarkActions.Export(window, BookmarkActions.ProfileId(window), Path.GetFullPath(rest)) ?? "none"); break;
            case "jumplist": if (rest == "remove") JumpList.Remove(); else JumpList.Update(browser); break;
            case "pagemenu": window.OpenPageMenu(); break;
            case "click":
                // The first button whose name for screen readers starts so.
                static IEnumerable<Button> Buttons(Microsoft.UI.Xaml.DependencyObject of) => Enumerable.Range(0, Microsoft.UI.Xaml.Media.VisualTreeHelper.GetChildrenCount(of))
                    .Select(i => Microsoft.UI.Xaml.Media.VisualTreeHelper.GetChild(of, i)).SelectMany(child => child is Button b ? Buttons(child).Prepend(b) : Buttons(child));
                static string Name(Button b) => Microsoft.UI.Xaml.Automation.AutomationProperties.GetName(b) is { Length: > 0 } name ? name
                    : b.Content as string ?? (b.Content as Microsoft.UI.Xaml.Controls.TextBlock)?.Text ?? "";
                var button = Buttons((TaskWindow.Shown?.Content ?? SettingsWindow.Shown?.Content) ?? window.Content).LastOrDefault(b => Name(b).StartsWith(rest, StringComparison.Ordinal))
                    ?? Microsoft.UI.Xaml.Media.VisualTreeHelper.GetOpenPopupsForXamlRoot(window.Content.XamlRoot).SelectMany(p => Buttons(p.Child).Prepend(p.Child as Button)).OfType<Button>().LastOrDefault(b => Name(b).StartsWith(rest, StringComparison.Ordinal))
                    ?? Buttons(window.Content).LastOrDefault(b => Name(b).StartsWith(rest, StringComparison.Ordinal));
                if (button is null) Say("no such button"); else ((Microsoft.UI.Xaml.Automation.Provider.IInvokeProvider)new Microsoft.UI.Xaml.Automation.Peers.ButtonAutomationPeer(button)).Invoke();
                break;
            case "editor": Say(window.Editor is { } editor ? await editor.Run(rest) : "no editor"); break;
            case "shotarea": if (window.SelectedPage is { } shown) { var n = rest.Split(',').Select(double.Parse).ToArray(); await Screenshots.Take(shown, new Rect(n[0], n[1], n[2], n[3]), new Size(shown.Card.ActualWidth, shown.Card.ActualHeight)); } break;
            case "openbackup": if (SettingsWindow.Shown is { } page) await page.OpenBackup(Path.GetFullPath(rest)); break;
            case "backup" or "restore":
                var asked = rest.Split(' ');
                var pass = asked.ElementAtOrDefault(1) is { Length: > 0 } p && p != "-" ? p : null;
                HashSet<BackupItem> chosen = asked.Length > 2 ? [.. asked[2..].Select(BackupItems.Parse).OfType<BackupItem>()] : [.. BackupItems.All];
                if (command == "backup") { await Backups.Create(chosen, Path.GetFullPath(asked[0]), pass); Say($"{new FileInfo(asked[0]).Length} bytes"); break; }
                var held = OpenedBackup.Open(File.ReadAllBytes(asked[0]), pass);
                chosen.IntersectWith(held.Manifest.Holds);
                Say(string.Join(", ", chosen.Select(i => $"{i}: {held.Manifest.Summaries.GetValueOrDefault(i.Id())}")));
                var missing = Backups.Missing(held, chosen, new Dictionary<Guid, Guid>());
                if (missing is { IsComplete: false }) missing = Backups.Missing(held, chosen, missing.Sources.ToDictionary(s => s.Id, _ => missing.Destinations[0].Id));
                if (missing is not null) Say($"moves {missing.DataNames}: {string.Join(", ", missing.Map.Select(m => $"{m.Key} to {m.Value}"))}");
                await Backups.Stage(held, chosen, missing);
                held.Discard();
                await Backups.Relaunch("a debug script restores a backup");
                break;
            case "media":  // over, out, play, next, previous, dismiss or open: the card in the sidebar.
                window.TryMedia(rest);
                break;
            case "hover" or "drop":
                // hover <title> x,y [window], then drop.
                if (command == "drop") { TabDrag.End(drops: true); break; }
                var named = rest.Split('|');
                var spot = named[1].Split(',').Select(double.Parse).ToArray();
                var dragged = (PinnedItem?)browser.AllTabs.FirstOrDefault(t => t.DisplayTitle == named[0]) ?? browser.CurrentSpace.AllFolders.First(f => f.Name == named[0]);
                TabDrag.Begin(window, dragged);
                TabDrag.Show(App.Windows[named.Length > 2 ? int.Parse(named[2]) : 0], dragged, new Point(spot[0], spot[1]));
                break;
            case "mark": browser.Click(browser.AllTabs.First(t => t.DisplayTitle == rest), ctrl: true, shift: false); break;
            case "tabmenu":
                var menuOf = browser.AllTabs.FirstOrDefault(t => t.DisplayTitle == rest);
                (menuOf is not null ? Menus.Tab(window, menuOf) : Menus.Folder(window, browser.CurrentSpace.AllFolders.First(f => f.Name == rest), (Microsoft.UI.Xaml.FrameworkElement)window.Content)).Show((Microsoft.UI.Xaml.FrameworkElement)window.Content);
                await Task.Delay(300);
                Say(string.Join(" | ", Menu.Titles((window.OpenMenu as Microsoft.UI.Xaml.Controls.MenuFlyout)?.Items ?? [])));
                window.OpenMenu?.Hide();
                break;
            case "rows": Say(string.Join(" · ", browser.CurrentProfile.Favorites.Select(t => t.DisplayTitle)) + " ‖ " + Rows(browser.CurrentSpace.Pinned) + " ‖ " + Rows(browser.CurrentSpace.TabItems)); break;
            case "addspace": browser.AddSpace(); break;
            case "folder":
                var words = rest.Split(' ');
                var folder = browser.CurrentSpace.AllFolders.ElementAt(int.Parse(words[0]));
                if (words[1] == "open") folder.IsOpen = !folder.IsOpen;
                else if (words[1] == "color") folder.Color = words[2];
                else if (words[1] == "icon") folder.Icon = words[2];
                else FolderIconPicker.Show(window, folder, (Microsoft.UI.Xaml.FrameworkElement)window.Content);
                browser.Edited();
                break;
            case "snaptasks": if (TaskWindow.Shown is { } tasks) await Snap(tasks, rest); else Say("it isn’t open"); break;
            case "snapsettings": if (SettingsWindow.Shown is { } settings) await Snap(settings, rest); else Say("settings aren’t open"); break;
            case "scrollsettings":
                static Microsoft.UI.Xaml.Controls.ScrollViewer? Page(Microsoft.UI.Xaml.DependencyObject of) => Enumerable.Range(0, Microsoft.UI.Xaml.Media.VisualTreeHelper.GetChildrenCount(of))
                    .Select(i => Microsoft.UI.Xaml.Media.VisualTreeHelper.GetChild(of, i))
                    .Select(child => child is Microsoft.UI.Xaml.Controls.ScrollViewer { ScrollableHeight: > 0 } scroll ? scroll : Page(child)).LastOrDefault(found => found is not null);
                if (SettingsWindow.Shown is { } long_) { Page(long_.Content)?.ChangeView(null, double.Parse(rest), null, true); await Task.Delay(200); }
                break;
            case "settingscheck":
                if (SettingsWindow.Shown is null) SettingsWindow.Open(null);
                foreach (var gap in await SettingsWindow.Shown!.CheckIndex()) Say("no row: " + gap);
                Say("settingscheck done");
                break;
            case "settings": window.OpenSettings(rest); break;
            // welcome <step>  of the welcome card, which `run welcome` opens.
            case "welcome": (window.Overlay as Onboarding)?.Try(rest); break;
            case "snapupdate": if (UpdateWindow.Shown is { } update) await Snap(update, rest); else Say("the update window isn’t open"); break;
            case "update":
                if (rest == "download") App.Updates.Download(); else if (rest == "restart") App.Updates.RestartNow(); else if (rest == "later") App.Updates.InstallLater();
                Say($"{App.Updates.Phase}: {App.Updates.Status}");
                break;
            case "menu": AppMenu.Show(window, (Microsoft.UI.Xaml.FrameworkElement)window.Content); await Task.Delay(300); Say(string.Join(" | ", Menu.Titles((window.OpenMenu as Microsoft.UI.Xaml.Controls.MenuFlyout)?.Items ?? []))); break;
            // eval <code>  as js, but as if the user had clicked, awaiting what it gives.
            case "eval":
                if (window.SelectedPage?.Core is { } evaluated)
                    Say(JsonNode.Parse(await Engine.Devtools(evaluated, "Runtime.evaluate", new JsonObject { ["expression"] = rest, ["awaitPromise"] = true, ["returnByValue"] = true, ["userGesture"] = true }.ToJsonString()))?["result"] is { } got ? (got["value"] ?? got["description"] ?? got).ToString() : "");
                break;
            case "extension":
                // An extension by its ID, or a part of its name with no spaces.
                ExtensionRecord? Known(string name) => App.Extensions.All.FirstOrDefault(r => r.Id == name || r.Name.Replace(" ", "").Contains(name, StringComparison.OrdinalIgnoreCase));
                var (what, id) = (rest.Split(' ')[0], rest.Split(' ')[^1]);
                if (what == "add") _ = App.Extensions.AddFromStore(ExtensionSource.Chrome, id, window);
                else if (what == "load") _ = App.Extensions.AddLocal(id, window);
                else if (what == "click" && Known(id) is { } record) ExtensionPopup.Click(window, record, null);
                else if (what == "firefox") _ = App.Extensions.AddFromStore(ExtensionSource.Firefox, id, window);
                else if (what == "pin" && Known(id) is { } pinned) App.Extensions.SetPinned(pinned, true);
                else if (what == "menu" && Known(id) is { } its2) ExtensionButtons.Menu(window, its2).Show(window.AddressAnchor);
                else if (what == "access" && Known(rest.Split(' ')[1]) is { } limited) await App.Extensions.ChangeAccess(limited, r => r.SiteAccess = Enum.Parse<SiteAccess>(id));
                else if (what == "page" && Known(rest.Split(' ')[1]) is { } its3) window.Open($"chrome-extension://{its3.Id}/{id}");
                else if (what == "link" && Known(id) is { } linked) await App.Extensions.ToggleLink(linked, browser.CurrentSpace.Id);
                else foreach (var one in App.Extensions.All) Say($"{one.Id} {one.Name} {one.Version}{(one.Enabled ? "" : " off")}");
                break;
            case "focus": Say(window.FocusedPage is null ? "not in a page" : "in the page"); break;
            case "dump":
                Say(JsonSerializer.Serialize(Session.Take(browser, true), ModelJson.Default.SessionSnapshot));
                break;
            case "core": rest = rest.Replace("$profile", browser.CurrentProfile.Id.ToString()); Say((await App.Core.Try(rest.Split(' ')[0], rest.Contains(' ') ? System.Text.Json.Nodes.JsonNode.Parse(rest[rest.IndexOf(' ')..]) as System.Text.Json.Nodes.JsonObject : null))?.ToJsonString() ?? "null"); break;
            case "register": if (rest == "off") DefaultBrowser.Unregister(); else DefaultBrowser.Register(); Say($"default: {DefaultBrowser.IsDefault}"); break;
            case "downloads":
                if (rest.StartsWith("add ")) window.Download(rest[4..]);
                else if (rest == "pause") foreach (var one in App.Downloads.Items.ToList()) App.Downloads.Pause(one);
                else if (rest == "resume") foreach (var one in App.Downloads.Items.ToList()) App.Downloads.Resume(one, window);
                else if (rest == "wait") for (var i = 0; i < 600 && App.Downloads.IsBusy; i++) await Task.Delay(100);
                foreach (var one in App.Downloads.Items) Say($"{one.Name} {one.State} {one.Received}/{one.Total} {(one.Engine is not null || one.Transfer is not null ? $"Tuff's, {one.Connections} connections" : "the browser's")} {one.Reason}");
                break;
            case "data":
                if (rest.StartsWith("remove ")) await WebsiteData.Remove(rest[7..]); else if (rest == "all") await WebsiteData.RemoveAll();
                Say(string.Join(" | ", (await WebsiteData.Sites()).Select(s => $"{s.Name}: {string.Join(", ", s.Kinds)}")));
                break;
            case "import":
                if (rest.Split(' ') is not [var from, .. var kinds] || (await Importer.Sources()).FirstOrDefault(s => s.Id == from) is not { } source) { Say("no such browser"); break; }
                var outcome = await Importer.Run(source, source.Profiles.FirstOrDefault().Id ?? "", kinds.Length > 0 ? kinds : [.. source.Kinds.Select(k => k.Id)], App.MainBrowser.CurrentProfile, window.Prompts);
                Say($"{(outcome.Worked ? "imported" : "FAILED")}: {outcome.Text}");
                break;
            case "gc": for (var i = 0; i < 3; i++) { GC.Collect(); GC.WaitForPendingFinalizers(); await Task.Delay(100); } break;
            case "quit": foreach (var w in App.Windows.ToList()) w.Close(); break;
            default: Say("no such command"); break;
        }
    }

    // Keys, as the keyboard sends them

    [StructLayout(LayoutKind.Sequential)] private struct LastInput { public uint Size, Time; }
    [LibraryImport("user32.dll")] [return: MarshalAs(UnmanagedType.Bool)] private static partial bool GetLastInputInfo(ref LastInput input);
    [LibraryImport("user32.dll")] [return: MarshalAs(UnmanagedType.Bool)] private static partial bool SetCursorPos(int x, int y);

    [StructLayout(LayoutKind.Sequential)] private struct KeyInput { public uint Type, Gap; public ushort Key, Scan; public uint Flags, Time; public nint Extra; public long Pad; }
    [LibraryImport("user32.dll")] private static unsafe partial uint SendInput(uint count, KeyInput* inputs, int size);

    [LibraryImport("user32.dll")] [return: MarshalAs(UnmanagedType.Bool)] private static partial bool SetForegroundWindow(nint window);
    [LibraryImport("user32.dll")] private static partial nint GetForegroundWindow();
    [LibraryImport("user32.dll")] private static partial uint GetWindowThreadProcessId(nint window, out uint process);
    [LibraryImport("user32.dll")] [return: MarshalAs(UnmanagedType.Bool)] private static partial bool AttachThreadInput(uint thread, uint to, [MarshalAs(UnmanagedType.Bool)] bool attach);
    [LibraryImport("kernel32.dll")] private static partial uint GetCurrentThreadId();

    /// <summary>Windows lets a program started by another one come to the front only as part of the window that's there.</summary>
    private static void ToFront(nint window)
    {
        var (front, own) = (GetWindowThreadProcessId(GetForegroundWindow(), out _), GetCurrentThreadId());
        var attached = front != 0 && front != own && AttachThreadInput(own, front, true);
        SetForegroundWindow(window);
        if (attached) AttachThreadInput(own, front, false);
    }

    /// <summary>Keys go to the window in front, which may be another program that someone is using.</summary>
    private static bool InFront()
    {
        GetWindowThreadProcessId(GetForegroundWindow(), out var process);
        return process == Environment.ProcessId;
    }

    private static unsafe void Press(ushort key, char character = '\0', bool up = true, bool down = true)
    {
        if (down && !InFront()) { Say("another window is in front: a key wasn’t pressed"); return; }
        var input = new KeyInput { Type = 1, Key = key, Scan = character, Flags = character == 0 ? 0u : 4u };
        if (down && SendInput(1, &input, 40) == 0) Say("the key couldn’t be sent");
        input.Flags |= 2;
        if (up) SendInput(1, &input, 40);
    }

    private static void Chord(string keys)
    {
        var parts = keys.Split('+');
        ushort Code(string name) => name switch
        {
            "Ctrl" => 0x11, "Alt" => 0x12, "Shift" => 0x10, "Tab" => 0x09, "Enter" => 0x0D, "Escape" => 0x1B, "Left" => 0x25, "Up" => 0x26, "Right" => 0x27, "Down" => 0x28, "Back" => 0x08,
            { Length: > 1 } f when f[0] == 'F' => (ushort)(0x6F + int.Parse(f[1..])), _ => char.ToUpperInvariant(name[0]),
        };
        if (!InFront()) { Say("another window is in front: the keys weren’t pressed"); return; }
        foreach (var part in parts) Press(Code(part), up: false);
        foreach (var part in parts.Reverse()) Press(Code(part), down: false);
    }

    // Pictures

    [LibraryImport("user32.dll")] [return: MarshalAs(UnmanagedType.Bool)] private static partial bool PrintWindow(nint window, nint context, uint flags);
    [LibraryImport("user32.dll")] private static partial nint GetDC(nint window);
    [LibraryImport("user32.dll")] private static partial int ReleaseDC(nint window, nint context);
    [LibraryImport("gdi32.dll")] private static partial nint CreateCompatibleDC(nint context);
    [LibraryImport("gdi32.dll")] private static partial nint CreateCompatibleBitmap(nint context, int width, int height);
    [LibraryImport("gdi32.dll")] private static partial nint SelectObject(nint context, nint item);
    [LibraryImport("gdi32.dll")] [return: MarshalAs(UnmanagedType.Bool)] private static partial bool DeleteObject(nint item);
    [LibraryImport("gdi32.dll")] [return: MarshalAs(UnmanagedType.Bool)] private static partial bool DeleteDC(nint context);
    [LibraryImport("gdi32.dll")] private static unsafe partial int GetDIBits(nint context, nint bitmap, uint start, uint lines, byte* bits, BitmapInfo* info, uint usage);
    [StructLayout(LayoutKind.Sequential)] private struct BitmapInfo { public uint Size; public int Width, Height; public ushort Planes, Bits; public uint Compression, ImageSize; public int X, Y; public uint Used, Important, Color; }

    private static async Task Snap(Microsoft.UI.Xaml.Window window, string file)
    {
        var (width, height) = (window.AppWindow.Size.Width, window.AppWindow.Size.Height);
        var pixels = Draw(WinRT.Interop.WindowNative.GetWindowHandle(window), width, height);
        // Windows draws no windows while the screen is off, or gives old pictures of them (TUFF_SNAP=drawn when that shows). What Tuff
        // itself drew can still be put together then.
        if (IsBlack(pixels) || Environment.GetEnvironmentVariable("TUFF_SNAP") == "drawn") (pixels, width, height) = await Compose(window);
        await Save(pixels, width, height, file);
    }

    private static bool IsBlack(byte[] pixels)
    {
        for (var i = pixels.Length / 4; i < pixels.Length; i += 4) if (pixels[i] + pixels[i + 1] + pixels[i + 2] > 0) return false;
        return true;
    }

    /// <summary>The interface as XAML draws it, with each page's own picture where nothing is over it.</summary>
    private static async Task<(byte[], int, int)> Compose(Microsoft.UI.Xaml.Window window)
    {
        var root = (Microsoft.UI.Xaml.FrameworkElement)window.Content;
        var picture = new RenderTargetBitmap();
        await picture.RenderAsync(root);
        var (width, height) = (picture.PixelWidth, picture.PixelHeight);
        var pixels = System.Runtime.InteropServices.WindowsRuntime.WindowsRuntimeBufferExtensions.ToArray(await picture.GetPixelsAsync());
        if (width * height * 4 > pixels.Length) { Say("nothing was drawn"); return (new byte[width * height * 4], width, height); }
        var scale = width / root.ActualWidth;
        static IEnumerable<WebView2> Views(Microsoft.UI.Xaml.DependencyObject of) => Enumerable.Range(0, Microsoft.UI.Xaml.Media.VisualTreeHelper.GetChildrenCount(of))
            .Select(i => Microsoft.UI.Xaml.Media.VisualTreeHelper.GetChild(of, i)).SelectMany(child => child is Microsoft.UI.Xaml.UIElement { Visibility: Microsoft.UI.Xaml.Visibility.Collapsed } ? [] : child is WebView2 view ? [view] : Views(child));
        foreach (var view in Views(root))
        {
            if (view.ActualWidth < 20 || view.CoreWebView2 is not { } core) continue;
            using var stream = new Windows.Storage.Streams.InMemoryRandomAccessStream();
            var taken = core.CapturePreviewAsync(Microsoft.Web.WebView2.Core.CoreWebView2CapturePreviewImageFormat.Png, stream).AsTask();
            if (await Task.WhenAny(taken, Task.Delay(4000)) != taken) { Say("a page gave no picture"); continue; }
            var at = view.TransformToVisual(root).TransformPoint(default);
            var (x0, y0, w, h) = ((int)(at.X * scale), (int)(at.Y * scale), (int)(view.ActualWidth * scale), (int)(view.ActualHeight * scale));
            var decoder = await Windows.Graphics.Imaging.BitmapDecoder.CreateAsync(stream);
            var page = (await decoder.GetPixelDataAsync(Windows.Graphics.Imaging.BitmapPixelFormat.Bgra8, Windows.Graphics.Imaging.BitmapAlphaMode.Ignore, new Windows.Graphics.Imaging.BitmapTransform { ScaledWidth = (uint)w, ScaledHeight = (uint)h },
                Windows.Graphics.Imaging.ExifOrientationMode.IgnoreExifOrientation, Windows.Graphics.Imaging.ColorManagementMode.DoNotColorManage)).DetachPixelData();
            // What's behind the page in its middle is what shows wherever nothing covers it.
            var counts = new Dictionary<int, int>();
            for (var y = Math.Max(0, y0); y < Math.Min(height, y0 + h); y += 7)
                for (var x = Math.Max(0, x0); x < Math.Min(width, x0 + w); x += 7) { var c = BitConverter.ToInt32(pixels, (y * width + x) * 4); counts[c] = counts.GetValueOrDefault(c) + 1; }
            if (counts.Count == 0) continue;
            var behind = counts.MaxBy(c => c.Value).Key;
            for (var y = Math.Max(0, y0); y < Math.Min(height, y0 + h); y++)
                for (var x = Math.Max(0, x0); x < Math.Min(width, x0 + w); x++)
                {
                    var i = (y * width + x) * 4;
                    if (BitConverter.ToInt32(pixels, i) == behind && page[((y - y0) * w + x - x0) * 4 + 3] > 0) Array.Copy(page, ((y - y0) * w + x - x0) * 4, pixels, i, 4);
                }
        }
        return (pixels, width, height);
    }

    private static async Task Save(byte[] pixels, int width, int height, string file)
    {
        for (var i = 3; i < pixels.Length; i += 4) pixels[i] = 255;
        Directory.CreateDirectory(Path.GetDirectoryName(Path.GetFullPath(file))!);
        using var stream = new Windows.Storage.Streams.InMemoryRandomAccessStream();
        var encoder = await Windows.Graphics.Imaging.BitmapEncoder.CreateAsync(Windows.Graphics.Imaging.BitmapEncoder.PngEncoderId, stream);
        encoder.SetPixelData(Windows.Graphics.Imaging.BitmapPixelFormat.Bgra8, Windows.Graphics.Imaging.BitmapAlphaMode.Ignore, (uint)width, (uint)height, 96, 96, pixels);
        await encoder.FlushAsync();
        stream.Seek(0);
        await using var target = File.Create(file);
        await stream.AsStreamForRead().CopyToAsync(target);
        Say($"saved {file} ({width}×{height})");
    }

    private static unsafe byte[] Draw(nint window, int width, int height)
    {
        var screen = GetDC(0);
        var context = CreateCompatibleDC(screen);
        var bitmap = CreateCompatibleBitmap(screen, width, height);
        var old = SelectObject(context, bitmap);
        // 2: what the compositor has for the window, which is the only place pages are drawn.
        PrintWindow(window, context, 2);
        SelectObject(context, old);
        var pixels = new byte[width * height * 4];
        var info = new BitmapInfo { Size = 40, Width = width, Height = -height, Planes = 1, Bits = 32 };
        fixed (byte* p = pixels) GetDIBits(context, bitmap, 0, (uint)height, p, &info, 0);
        DeleteObject(bitmap);
        DeleteDC(context);
        ReleaseDC(0, screen);
        return pixels;
    }
}
#endif

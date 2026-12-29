using System.Buffers.Binary;
using System.Text.Json;
using System.Text.Json.Nodes;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media.Imaging;
using System.Runtime.InteropServices.WindowsRuntime;
using Tuff.Model;

namespace Tuff;

/// <summary>Sites installed as apps (File → Install Page as App… on the Mac, WebApps/WebAppInstaller.swift). There an app is a copy of Tuff; here
/// it's a shortcut in the Start menu that starts `Tuff.exe --app {id}`, which shows one page in a bare window (`MainWindow.WebApp`) with its own
/// taskbar button. It shares Tuff's process, so its settings, ad blocker and saved passwords are Tuff's, but it has a WebView2 profile of its own.</summary>
public static class WebApps
{
    private static string Folder => Path.Combine(Paths.Data, "Web Apps");
    private static string FolderOf(WebApp app) => Path.Combine(Folder, app.Id.ToString("N"));
    private static string IconOf(WebApp app) => Path.Combine(FolderOf(app), "icon.ico");
    private static string PictureOf(WebApp app) => Path.Combine(FolderOf(app), "icon.png");
    public static string Identity(WebApp app) => "Tuff.WebApp." + app.Id.ToString("N");
    private static bool IsTrial => Environment.GetEnvironmentVariable("TUFF_DATA_DIR") is { Length: > 0 };

    /// <summary>Tuffs being tried out keep their shortcuts to themselves.</summary>
    public static string Shortcuts => IsTrial ? Path.Combine(Paths.Data, "Start Menu")
        : Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.Programs),
#if DEBUG
            "Tuff Apps (Debug)");
#else
            "Tuff Apps");
#endif

    private static readonly HttpClient s_http = new(new SocketsHttpHandler { UseCookies = false }) { Timeout = TimeSpan.FromSeconds(12), MaxResponseContentBufferSize = 10_000_000 };

    public static List<WebApp> Installed() => !Directory.Exists(Folder) ? [] :
        [.. Directory.GetDirectories(Folder).Select(d => JsonFile.Load(Path.Combine(d, "app.json"), ModelJson.Default.WebApp)).OfType<WebApp>().OrderBy(a => a.Name, StringComparer.CurrentCultureIgnoreCase)];

    /// <summary>The installed app whose pages include `url`: the narrowest, if several do.</summary>
    public static WebApp? For(string url) => Installed().Where(a => a.Contains(url)).MaxBy(a => a.Scope.Length);

    private static void Save(WebApp app) => JsonFile.Save(Path.Combine(FolderOf(app), "app.json"), app, ModelJson.Default.WebApp);

    // Its window

    /// <summary>The app a command line asks for, and the page in it: `--app {id} [address]`.</summary>
    public static (WebApp App, string? Url)? Asked(IReadOnlyList<string> words) =>
        words.Count > 1 && words[0] == "--app" && Guid.TryParse(words[1], out var id) && Installed().FirstOrDefault(a => a.Id == id) is { } app ? (app, words.Count > 2 ? words[2] : null) : null;

    /// <summary>Opens the app, on `url` if that's one of its pages.</summary>
    public static MainWindow Open(WebApp app, string? url = null)
    {
        if (!app.Contains(url)) url = null;
        if (WindowOf(app) is { } open)
        {
            open.BringForward();
            if (url is not null) open.SelectedPage?.Navigate(url);
            return open;
        }
        var browser = new Browser(() => App.Settings.Current) { SidebarVisible = false, WindowPlacement = app.Window };
        browser.Profiles.Clear();
        browser.Profiles.Add(new Profile { Id = app.Id, Name = app.Name });
        browser.CurrentSpace.ProfileId = app.Id;
        browser.NewTab(url ?? app.StartUrl);
        browser.Elsewhere = address => address is null ? new Tab() : OpenInTuff(address);
        var window = new MainWindow(browser, app);
        window.Activate();
        return window;
    }

    private static MainWindow? WindowOf(WebApp app) => App.Windows.FirstOrDefault(w => w.WebApp?.Id == app.Id);

    /// <summary>A link that leaves an app's pages.</summary>
    public static Tab OpenInTuff(string url)
    {
        var (window, space) = App.LinkRoutes.Destination(url, null, App.TuffWindow(isEmpty: true));
        var tab = window.Browser.NewTab(url, space: space);
        window.BringForward();
        return tab;
    }

    public static void WindowClosing(MainWindow window)
    {
        // Not one that was just uninstalled, or its file would come back.
        if (window.WebApp is { } app && Installed().FirstOrDefault(a => a.Id == app.Id) is { } kept) Save(kept with { Window = window.Browser.WindowPlacement });
    }

    public static void Dress(MainWindow window, WebApp app)
    {
        window.AppWindow.SetIcon(IconOf(app));
        Shell.Identify(window.Handle, Identity(app), app.Name, IconOf(app), $"\"{Environment.ProcessPath}\" --app {app.Id:N}");
    }

    // Installing

    public static async Task Install(MainWindow window)
    {
        if (window.Browser.IsPrivate || window.WebApp is not null || window.SelectedPage is not { Core: { } core, IsInternal: false } page || Addresses.Origin(core.Source) is null)
        {
            window.Toast("exclamationmark.triangle", "Only a website can be installed as an app");
            return;
        }
        var url = core.Source;
        var host = Addresses.Host(url)!;
        var existing = For(url);
        if (existing is not null)
        {
            var again = await window.Prompts.Ask(new Prompt
            {
                Picture = PictureOf(existing), Title = $"{existing.Name} is already installed", Message = $"It opens {host} in a window of its own. Install it again to pick up the site’s new name or icon.",
                Confirm = "Open", Alternate = "Install Again",
            });
            if (again.Confirmed) Open(existing, url);
            if (!again.Alternate) return;
        }

        JsonObject? said = null, manifest = null;
        try
        {
            if (await page.Run(File.ReadAllText(Paths.Beside(@"Pages\webapp.js"))) is JsonValue value && value.TryGetValue<string>(out var text)) said = JsonNode.Parse(text) as JsonObject;
            manifest = JsonNode.Parse(await page.Devtools("Page.getAppManifest") ?? "null") as JsonObject;
        }
        catch (JsonException) { }
        var plan = WebAppPlan.Make(url, said, manifest);
        Dictionary<int, byte[]> pictures;
        try { pictures = await Draw(window, page.Profile, plan, page.Tab.FaviconUrl); }
        catch (Exception e)
        {
            Log.Write($"A web app’s icon: {e.Message}");
            window.Toast("exclamationmark.triangle", "Couldn’t make the app’s icon");
            return;
        }
        var app = new WebApp { StartUrl = plan.StartUrl, Scope = plan.Scope, ThemeColor = plan.ThemeColor, ProfileId = page.Profile.Id, Window = existing?.Window };
        if (existing is not null) app = app with { Id = existing.Id };
        var site = (await App.Core.Try("sites.names", new() { ["hosts"] = new JsonArray((JsonNode)host) }) as JsonObject)?[host]?.GetValue<string>() ?? host;
        var picture = Path.Combine(Paths.Cache, "web-app.png");
        await File.WriteAllBytesAsync(picture, pictures[256]);
        var answer = await window.Prompts.Ask(new Prompt
        {
            Picture = picture, Title = $"Install {plan.Name} as an app?", Subtitle = app.Label,
            Message = $"It gets a window and a taskbar button of its own, and you’ll find it in the Start menu. You stay signed in: your cookies for {site} are copied into it. Links to other sites open in Tuff.",
            Confirm = "Install", Fields = [new("Name", plan.Name)],
        });
        if (!answer.Confirmed) return;
        var name = answer.Fields[0].Trim() is { Length: > 0 } typed ? typed : plan.Name;
        app = app with { Name = name.Length > 60 ? name[..60] : name };
        window.Toast("app.badge", $"Installing {app.Name}…");
        try
        {
            if (existing is not null) WindowOf(existing)?.CloseNow();
            await CopyCookies(page, app, site);
            Directory.CreateDirectory(FolderOf(app));
            File.WriteAllBytes(PictureOf(app), pictures[256]);
            File.WriteAllBytes(IconOf(app), Ico(pictures));
            if (existing?.Shortcut is { } old) File.Delete(old);
            app = MakeShortcut(app with { Shortcut = FreeName(app.Name) });
        }
        catch (Exception e)
        {
            Log.Write($"Installing a web app: {e}");
            window.Toast("exclamationmark.triangle", $"Couldn’t install {app.Name}: {e.Message}");
            return;
        }
        window.Toast("checkmark.circle", $"Installed {app.Name} in the Start menu");
        Open(app);
    }

    private static WebApp MakeShortcut(WebApp app)
    {
        Shell.Save(Shell.Link($"--app {app.Id:N}", IconOf(app), Identity(app)), app.Shortcut!);
        app = app with { Program = Environment.ProcessPath };
        Save(app);
        return app;
    }

    /// <summary>`{name}.lnk`, numbered if another app has the name.</summary>
    private static string FreeName(string name)
    {
        var safe = string.Concat(name.Select(c => Path.GetInvalidFileNameChars().Contains(c) ? '-' : c)).Trim(' ', '.');
        if (safe.Length == 0) safe = "Web App";
        for (var n = 1; ; n++) if (Path.Combine(Shortcuts, (n == 1 ? safe : $"{safe} {n}") + ".lnk") is var file && !File.Exists(file)) return file;
    }

    /// <summary>The app starts signed in: with the profile's cookies for its site.</summary>
    private static async Task CopyCookies(Page from, WebApp app, string site)
    {
        if (from.Core is not { } core) return;
        var cookies = (await core.CookieManager.GetCookiesAsync("")).Where(c => c.Domain.TrimStart('.').ToLowerInvariant() is var domain && (domain == site || domain.EndsWith("." + site, StringComparison.Ordinal))).ToList();
        var environment = await App.Engine.Environment;
        await using var view = await HiddenView.Open(from.Window, environment, Engine.Options(environment, new Profile { Id = app.Id, Name = app.Name }));
        foreach (var cookie in cookies)
            try { view.Core.CookieManager.AddOrUpdateCookie(view.Core.CookieManager.CopyCookie(cookie)); }
            catch (Exception e) when (e is ArgumentException or System.Runtime.InteropServices.COMException) { Log.Write($"A cookie: {e.Message}"); }  // One the browser itself wouldn't take.
        // It answers once it has them all, and only then may the view close.
        await view.Core.CookieManager.GetCookiesAsync("");
    }

    /// <summary>Tuff moved: its apps' shortcuts have to find it.</summary>
    public static void Refresh() => Task.Run(() =>
    {
        foreach (var app in Installed().Where(a => a.Program != Environment.ProcessPath && a.Shortcut is not null))
            try { MakeShortcut(app); }
            catch (Exception e) when (e is IOException or UnauthorizedAccessException or System.Runtime.InteropServices.COMException) { Log.Write($"A web app’s shortcut: {e.Message}"); }
    });

    /// <summary>Tuff is being uninstalled: nothing would open them.</summary>
    public static void RemoveShortcuts()
    {
        try { if (Directory.Exists(Shortcuts)) Directory.Delete(Shortcuts, true); }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException) { }
    }

    public static void Reveal(WebApp app)
    {
        if (File.Exists(app.Shortcut)) System.Diagnostics.Process.Start("explorer.exe", $"/select,\"{app.Shortcut}\"");
    }

    public static async Task<bool> Uninstall(WebApp app, PromptHost prompts)
    {
        if (!await prompts.Present(new Prompt { Picture = PictureOf(app), Title = $"Uninstall {app.Name}?", Message = "Removes the app from the Start menu, with its sign-ins, site data and settings. You can still open the site in Tuff.", Confirm = "Uninstall", Destructive = true })) return false;
        var own = WindowOf(app);
        try
        {
            if (File.Exists(app.Shortcut)) File.Delete(app.Shortcut);
            if (Directory.Exists(Shortcuts) && !Directory.EnumerateFileSystemEntries(Shortcuts).Any()) Directory.Delete(Shortcuts);
            Directory.Delete(FolderOf(app), true);
        }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException) { Log.Write($"Uninstalling a web app: {e.Message}"); }
        // The profile goes once no page uses it, but only a window can reach it: another, or the app's own before it closes.
        if (App.Windows.FirstOrDefault(w => w != own) is { } other) { own?.CloseNow(); await other.DeleteProfileData(new Profile { Id = app.Id, Name = app.Name }); }
        else if (own is not null) { await own.DeleteProfileData(own.Browser.Profiles[0]); own.CloseNow(); }
        return true;
    }

    // Its icon

    /// <summary>Draws the site's icon on a rounded tile, as the Mac does (WebAppIcon.swift), at every size Windows shows one. The first that's big
    /// enough wins, then the biggest, then the tab's own, then a letter. The browser does the drawing: it reads every kind of picture a site has.</summary>
    private static async Task<Dictionary<int, byte[]>> Draw(MainWindow window, Profile profile, WebAppPlan plan, string? favicon)
    {
        async Task<string?> Fetch(string url)
        {
            if (url.StartsWith("data:", StringComparison.Ordinal)) return url;
            try
            {
                using var request = new HttpRequestMessage(HttpMethod.Get, url);
                if (Engine.OwnUserAgent is { } agent) request.Headers.TryAddWithoutValidation("User-Agent", agent);
                using var answer = await s_http.SendAsync(request);
                if (!answer.IsSuccessStatusCode) return null;
                var type = answer.Content.Headers.ContentType?.MediaType is { } mime && mime.StartsWith("image/", StringComparison.Ordinal) ? mime : url.Contains(".svg", StringComparison.OrdinalIgnoreCase) ? "image/svg+xml" : "image/png";
                return $"data:{type};base64,{Convert.ToBase64String(await answer.Content.ReadAsByteArrayAsync())}";
            }
            catch (Exception e) when (e is HttpRequestException or TaskCanceledException or InvalidOperationException or UriFormatException) { return null; }
        }
        var icons = plan.Icons.Take(8).ToList();
        var found = await Task.WhenAll(icons.Select(i => Fetch(i.Url)));
        var pictures = new JsonArray([.. icons.Zip(found).Where(p => p.Second is not null).Select(p => (JsonNode)new JsonObject { ["url"] = p.Second, ["fills"] = p.First.FillsTile })]);
        if (favicon is not null && await Fetch(favicon) is { } last) pictures.Add((JsonNode)new JsonObject { ["url"] = last, ["fills"] = false });
        var ask = new JsonObject { ["icons"] = pictures, ["background"] = plan.BackgroundColor ?? plan.ThemeColor, ["color"] = plan.ThemeColor ?? "#546175", ["name"] = plan.Name.Trim() };
        var environment = await App.Engine.Environment;
        await using var view = await HiddenView.Open(window, environment, Engine.Options(environment, profile));
        var drawn = await view.Ask($"({Artist})({ask.ToJsonString()})") as JsonObject ?? throw new IOException("It wasn’t drawn.");
        return drawn.ToDictionary(p => int.Parse(p.Key), p => Convert.FromBase64String(p.Value!.GetValue<string>()));
    }

    private const string Artist = """
        async ({ icons, background, color, name }) => {
          const S = 256, M = 8, T = S - 2 * M, R = 54;
          const sheet = side => Object.assign(document.createElement('canvas'), { width: side, height: side }).getContext('2d', { willReadFrequently: true });
          const load = src => new Promise(done => { const i = new Image(); i.onload = () => done(i); i.onerror = () => done(null); i.src = src; });
          const luminance = (r, g, b) => (0.2126 * r + 0.7152 * g + 0.0722 * b) / 255;
          const ofHex = hex => luminance(...[1, 3, 5].map(i => parseInt(hex.slice(i, i + 2), 16)));
          let best = null;
          for (const { url, fills } of icons) {
            const image = await load(url);
            if (!image) continue;
            const isDrawing = url.startsWith('data:image/svg'), w = image.naturalWidth || 512, h = image.naturalHeight || 512, side = isDrawing ? 512 : Math.min(w, h);
            if (!best || side > best.side) best = { image, w, h, side, fills };
            if (side >= 120) break;
          }
          const c = sheet(S);
          c.imageSmoothingQuality = 'high';
          c.beginPath(); c.roundRect(M, M, T, T, R);
          if (best) {
            const { image, w, h, side } = best, look = sheet(32);
            look.drawImage(image, 0, 0, 32, 32);
            const pixels = look.getImageData(0, 0, 32, 32).data, alpha = (x, y) => pixels[(y * 32 + x) * 4 + 3];
            const isSquare = Math.abs(w - h) <= Math.max(2, w / 50) && [[0, 0], [31, 0], [0, 31], [31, 31], [16, 0], [0, 16], [31, 16], [16, 31]].every(([x, y]) => alpha(x, y) > 230);
            const fills = best.fills || isSquare;
            let sum = 0, weight = 0;
            for (let i = 0; i < pixels.length; i += 4) { const a = pixels[i + 3] / 255; if (a > 0.1) { sum += luminance(pixels[i], pixels[i + 1], pixels[i + 2]) * a; weight += a; } }
            const isLight = !fills && weight && sum / weight > 0.86;
            c.fillStyle = !isLight ? '#fff' : background && ofHex(background) < 0.7 ? background : '#1c1c1f';
            c.fill();
            c.save(); c.clip();
            // A small picture blown up to the whole tile is a blur.
            const scale = fills ? Math.max(T / w, T / h) : T * (side < 128 ? 0.5 : 0.68) / Math.max(w, h);
            c.drawImage(image, (S - w * scale) / 2, (S - h * scale) / 2, w * scale, h * scale);
            c.restore();
          } else {
            c.fillStyle = color; c.fill();
            c.fillStyle = ofHex(color) > 0.6 ? 'rgba(0,0,0,.8)' : '#fff';
            c.font = '600 136px "Segoe UI Variable Display", "Segoe UI"'; c.textAlign = 'center'; c.textBaseline = 'alphabetic';
            const letter = ([...name][0] || 'W').toUpperCase(), box = c.measureText(letter);
            c.fillText(letter, S / 2, S / 2 + (box.actualBoundingBoxAscent - box.actualBoundingBoxDescent) / 2);
          }
          c.beginPath(); c.roundRect(M, M, T, T, R); c.strokeStyle = 'rgba(0,0,0,.1)'; c.lineWidth = 1.5; c.stroke();
          const all = {};
          for (const side of [16, 20, 24, 32, 40, 48, 64, 128, 256]) {
            // By halves, or the smallest lose their thin lines.
            let from = c.canvas;
            while (from.width / 2 >= side) { const half = sheet(from.width / 2); half.imageSmoothingQuality = 'high'; half.drawImage(from, 0, 0, half.canvas.width, half.canvas.width); from = half.canvas; }
            const to = sheet(side); to.imageSmoothingQuality = 'high'; to.drawImage(from, 0, 0, side, side);
            all[side] = to.canvas.toDataURL('image/png').split(',')[1];
          }
          return all;
        }
        """;

    /// <summary>Windows' icon file: a list of sizes, then a PNG for each.</summary>
    private static byte[] Ico(Dictionary<int, byte[]> pictures)
    {
        var all = pictures.OrderBy(p => p.Key).ToList();
        var file = new MemoryStream();
        void Number(int value, int bytes) { Span<byte> four = stackalloc byte[4]; BinaryPrimitives.WriteInt32LittleEndian(four, value); file.Write(four[..bytes]); }
        Number(0, 2); Number(1, 2); Number(all.Count, 2);
        var at = 6 + 16 * all.Count;
        foreach (var (side, png) in all)
        {
            Number(side % 256, 1); Number(side % 256, 1); Number(0, 2); Number(1, 2); Number(32, 2); Number(png.Length, 4); Number(at, 4);
            at += png.Length;
        }
        foreach (var (_, png) in all) file.Write(png);
        return file.ToArray();
    }

    public static Image Picture(WebApp app, double size) => Views.Picture(PictureOf(app), size);

    // Its badge

    /// <summary>`navigator.setAppBadge`: a count on the taskbar button, a dot for one below 0, nothing for 0.</summary>
    public static async void Badge(MainWindow window, double value)
    {
        if (value == 0) { Shell.Badge(window.Handle, null, 0, ""); return; }
        var text = value < 0 ? "" : value > 99 ? "99+" : ((int)value).ToString();
        const int side = 32;
        var scale = window.Content.XamlRoot?.RasterizationScale ?? 1;
        var plate = new Border
        {
            Width = side / scale, Height = side / scale, CornerRadius = new CornerRadius(side / scale / 2), Background = window.Theme.Fixed(Theme.Red),
            Child = new TextBlock { Text = text, FontSize = (text.Length > 2 ? 14 : text.Length > 1 ? 18 : 21) / scale, FontWeight = Microsoft.UI.Text.FontWeights.Bold, Foreground = window.Theme.Fixed(new(255, 255, 255)), HorizontalAlignment = HorizontalAlignment.Center, VerticalAlignment = VerticalAlignment.Center },
        };
        window.Backstage.Children.Add(plate);
        try
        {
            var picture = new RenderTargetBitmap();
            await picture.RenderAsync(plate, side, side);
            Shell.Badge(window.Handle, (await picture.GetPixelsAsync()).ToArray(), side, value < 0 ? "Something new" : $"{value:0} new");
        }
        catch (Exception e) when (e is ArgumentException or System.Runtime.InteropServices.COMException) { Log.Write($"A badge: {e.Message}"); }
        finally { window.Backstage.Children.Remove(plate); }
    }

    /// <summary>In an app's own pages: a click on a link out of its scope goes to Tuff, and the badge to the taskbar.</summary>
    public static string PageScript(WebApp app) => $$"""
        if (window === top) (() => {
          const post = window.chrome?.webview?.postMessage?.bind(window.chrome.webview);
          if (!post) return;
          const scope = new URL({{JsonValue.Create(app.Scope).ToJsonString()}});
          addEventListener('click', e => {
            if (!e.isTrusted || e.defaultPrevented || e.button) return;
            const link = e.composedPath().find(n => n.tagName === 'A' && n.href);
            if (!link || link.hasAttribute('download')) return;
            let to;
            try { to = new URL(link.href); } catch { return; }
            if (!/^https?:$/.test(to.protocol) || to.origin === scope.origin && to.pathname.startsWith(scope.pathname)) return;
            e.preventDefault();
            post({ tuff: 'leave', url: to.href });
          });
          const define = (name, value) => Object.defineProperty(Navigator.prototype, name, { configurable: true, writable: true, value });
          define('setAppBadge', function setAppBadge(contents) {
            const n = contents === undefined ? -1 : Number(contents);
            if (contents !== undefined && !(isFinite(n) && n >= 0)) return Promise.reject(new TypeError('The badge must be a number of 0 or more.'));
            post({ tuff: 'badge', value: Math.min(Math.floor(n), 2147483647) });
            return Promise.resolve();
          });
          define('clearAppBadge', function clearAppBadge() { post({ tuff: 'badge', value: 0 }); return Promise.resolve(); });
        })();
        """;
}

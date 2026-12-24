using System.Security.Cryptography;
using System.Text.Json;
using System.Text.Json.Nodes;
using Microsoft.UI.Xaml.Media;
using Microsoft.Web.WebView2.Core;
using Tuff.Model;
using Windows.Graphics.Imaging;
using Windows.Storage.Streams;

namespace Tuff;

/// <summary>What the page in a tab says is playing, and the buttons it has for it, for the sidebar's media card (`Ui/MediaCard.cs`). The Mac's
/// `NowPlayingReader`: it asks the page once a second while something plays, and nothing at all while nothing does.</summary>
public sealed class NowPlaying
{
    // What the page tells the system about its player is kept where only this name, new at every start, gets at it.
    private static readonly string s_key = "__tuffMedia" + Convert.ToHexString(RandomNumberGenerator.GetBytes(12));
    private static string? s_hook;
    /// <summary>For every page, in its top frame, as it starts. The Mac's own (`MediaSessionHook`).</summary>
    public static string Hook => s_hook ??= "if (window === top) {\n" + File.ReadAllText(Paths.Beside(Path.Combine("Pages", "media.js"))).Replace("{{key}}", s_key) + "\n}";

    private static readonly HttpClient s_http = new(new SocketsHttpHandler { UseCookies = false }) { Timeout = TimeSpan.FromSeconds(8), MaxResponseContentBufferSize = 4_000_000 };
    private static readonly List<(string Url, byte[] Data)> s_covers = [];

    public sealed record Song(string Title, string Artist, string Album, string? Cover)
    {
        public string? Subtitle => Artist.Length > 0 ? Artist : Album.Length > 0 ? Album : null;
    }

    /// <summary>A button of the card: the page's own (`Action`), or else `Seconds` forward or back in what plays.</summary>
    public sealed record Control(string? Action, double Seconds);

    public Tab? Tab { get; private set; }
    public Song? Info { get; private set; }
    public ImageSource? Cover { get; private set; }
    public CoverColors? Colors { get; private set; }
    public (double Elapsed, double Duration)? Progress { get; private set; }
    public Control? Previous { get; private set; }
    public Control? Next { get; private set; }
    private bool _showsVideo;
    private string? _coverUrl;
    private CoreWebView2Frame? _frame;
    private CancellationTokenSource? _following;

    /// <summary>Music, or anything else the page names that isn't a video on screen: worth a card even on its own tab.</summary>
    public bool IsMusic => Info is not null && !_showsVideo;
    public event Action? Changed;

    public async void Follow(Tab? tab)
    {
        if (tab == Tab) return;
        _following?.Cancel();
        (Tab, Info, Cover, Colors, Progress, Previous, Next, _showsVideo, _coverUrl, _frame) = (tab, null, null, null, null, null, null, false, null, null);
        if (tab is null) return;
        var token = (_following = new()).Token;
        while (!token.IsCancellationRequested)
        {
            await Refresh();
            // Slower for a paused one, or for the tab in front while it's only being asked whether it's music.
            var isWatched = tab.IsPlaying && (IsMusic || !IsInFront(tab));
            try { await Task.Delay(isWatched ? 1000 : 3000, token); } catch (TaskCanceledException) { }
        }
    }

    private static bool IsInFront(Tab tab) => tab.Page is Page page && page.Window.Browser.SelectedTab == tab;

    private const string Fallback = """
        const media = Array.from(document.querySelectorAll('video, audio')).filter(e => !e.muted && e.volume > 0 && isFinite(e.duration) && e.duration > 0);
        const element = media.find(e => !e.paused && !e.ended) || media.find(e => e.currentTime > 0);
        """;

    private static string Reader => $$"""
        (() => {
          const s = navigator.mediaSession, m = s && s.metadata;
          const metadata = m && m.title ? { title: String(m.title), artist: String(m.artist || ''), album: String(m.album || ''), artwork: Array.from(m.artwork || []).map(a => ({ src: String(a.src || ''), sizes: String(a.sizes || '') })) } : null;
          const hook = s && typeof s['{{s_key}}'] === 'function' ? s['{{s_key}}']() : null;
          if (hook) return { metadata, progress: hook.progress, actions: hook.actions, seekable: hook.seekable, video: hook.video };
          {{Fallback}}
          return { metadata, progress: element ? { duration: element.duration, position: element.currentTime, age: 0 } : null, actions: [], seekable: !!element, video: !!element && element.tagName === 'VIDEO' && element.videoWidth > 0 && element.offsetWidth > 0 };
        })()
        """;

    private async Task Refresh()
    {
        if (Tab is not { Page: Page page } tab) return;
        var (found, from) = (await Run(page, null, Reader) as JsonObject, null as CoreWebView2Frame);
        if (Empty(found))
            foreach (var frame in page.Frames.ToList())
                if (await Run(page, frame, Reader) is JsonObject other && !Empty(other)) { (found, from) = (other, frame); break; }
        if (Tab != tab) return;
        _frame = from;
        // All of it comes from the page, which may say anything.
        var actions = (found?["actions"] as JsonArray ?? []).Select(a => Text(a)).ToHashSet();
        var canSeek = found?["seekable"] is JsonValue seek && seek.GetValueKind() == JsonValueKind.True;
        _showsVideo = found?["video"] is JsonValue video && video.GetValueKind() == JsonValueKind.True;
        Previous = actions.Contains("previoustrack") ? new("previoustrack", 0) : actions.Contains("seekbackward") ? new("seekbackward", -10) : canSeek ? new(null, -10) : null;
        Next = actions.Contains("nexttrack") ? new("nexttrack", 0) : actions.Contains("seekforward") ? new("seekforward", 10) : canSeek ? new(null, 10) : null;
        Info = found?["metadata"] is JsonObject said ? new(Text(said["title"]), Text(said["artist"]), Text(said["album"]), Best(said["artwork"] as JsonArray)) : null;
        var (duration, position) = (Number(found?["progress"], "duration"), Number(found?["progress"], "position") + (tab.IsPlaying ? Number(found?["progress"], "age") / 1000 : 0));
        Progress = duration is > 0 and < 1e9 && double.IsFinite(position) ? (Math.Clamp(position, 0, duration), duration) : null;
        Changed?.Invoke();
        if (Info?.Cover == _coverUrl) return;
        _coverUrl = Info?.Cover;
        Cover = null;
        if (_coverUrl is not { } url) { Colors = null; Changed?.Invoke(); return; }
        var data = await Fetch(url);
        var (image, colors) = data is null ? (null, null) : (await Picture(data), await CoverColors.Of(data));
        // The old colours stayed until now, so they go from one to the next.
        if (_coverUrl == url && Tab == tab) { (Cover, Colors) = (image, colors); Changed?.Invoke(); }

        static bool Empty(JsonObject? read) => read is null || read["metadata"] is null && read["progress"] is null && read["actions"] is not JsonArray { Count: > 0 };
        static string Text(JsonNode? node) => node is JsonValue value && value.TryGetValue<string>(out var text) ? text.Length > 300 ? text[..300] : text : "";
        static double Number(JsonNode? of, string key) => of?[key] is JsonValue value && value.TryGetValue<double>(out var number) ? number : 0;
        // The smallest picture that still fills the tile on a sharp screen, or the biggest there is.
        static string? Best(JsonArray? all)
        {
            var usable = (all ?? []).Where(a => a?["src"] is JsonValue).Select(a => (Url: a!["src"]!.ToString(), Side: Text(a["sizes"]).Split(' ').Select(s => int.TryParse(s.ToLowerInvariant().Split('x')[0], out var side) ? side : 0).DefaultIfEmpty(0).Max()))
                .Where(a => a.Url.StartsWith("http", StringComparison.OrdinalIgnoreCase) || a.Url.StartsWith("data:", StringComparison.OrdinalIgnoreCase)).ToList();
            return usable.Where(a => a.Side >= 96).OrderBy(a => a.Side).Concat(usable.OrderByDescending(a => a.Side)).Select(a => a.Url).FirstOrDefault();
        }
    }

    /// <summary>Plays or pauses by the page's own button or player, or whatever plays in its document.</summary>
    public async Task SetPlaying(bool on)
    {
        if (Tab is not { Page: Page page }) return;
        var done = await Run(page, _frame, $"(() => {{ const s = navigator.mediaSession, run = s && s['{s_key}']; return typeof run === 'function' && run.call(s, '{(on ? "play" : "pause")}'); }})()");
        if (done?.GetValueKind() != JsonValueKind.True)
            await Run(page, _frame, """
                (() => {
                  const media = Array.from(document.querySelectorAll('video, audio')), playing = media.filter(m => !m.paused && !m.ended);
                  if (playing.length) { playing.forEach(m => m.pause()); return; }
                  (media.find(m => m.currentTime > 0) ?? media[0])?.play().catch(() => {});
                })()
                """);
    }

    public async Task Press(Control control)
    {
        if (Tab is not { Page: Page page }) return;
        var (action, by) = (JsonValue.Create(control.Action ?? "")!.ToJsonString(), control.Seconds.ToString(System.Globalization.CultureInfo.InvariantCulture));
        await Run(page, _frame, $$"""
            (() => {
              const s = navigator.mediaSession, run = s && s['{{s_key}}'];
              if (typeof run === 'function') { if ({{action}} && run.call(s, {{action}})) return; if ({{by}}) run.call(s, 'skip', {{by}}); return; }
              {{Fallback}}
              if (element && {{by}}) element.currentTime = Math.min(Math.max(element.currentTime + {{by}}, 0), element.duration);
            })()
            """);
        await Task.Delay(350);
        await Refresh();
    }

    private static async Task<JsonNode?> Run(Page page, CoreWebView2Frame? frame, string script)
    {
        if (frame is null) return await page.Run(script);
        try { return frame.IsDestroyed() != 0 ? null : JsonNode.Parse(await frame.ExecuteScriptAsync(script)); }
        catch (Exception e) when (e is JsonException or System.Runtime.InteropServices.COMException or InvalidOperationException) { return null; }
    }

    // Covers: fetched without cookies, the last few kept in memory

    private static async Task<byte[]?> Fetch(string url)
    {
        if (s_covers.FirstOrDefault(c => c.Url == url).Data is { } kept) return kept;
        try
        {
            var data = url.StartsWith("data:", StringComparison.OrdinalIgnoreCase) ? url[..Math.Max(0, url.IndexOf(','))].EndsWith(";base64") ? Convert.FromBase64String(Uri.UnescapeDataString(url[(url.IndexOf(',') + 1)..])) : null : await s_http.GetByteArrayAsync(url);
            if (data is null) return null;
            s_covers.Add((url, data));
            if (s_covers.Count > 12) s_covers.RemoveAt(0);
            return data;
        }
        catch (Exception e) when (e is HttpRequestException or FormatException or TaskCanceledException or InvalidOperationException) { return null; }
    }

    private static async Task<ImageSource?> Picture(byte[] data)
    {
        try
        {
            using var stream = new InMemoryRandomAccessStream();
            await stream.WriteAsync(System.Runtime.InteropServices.WindowsRuntime.WindowsRuntimeBufferExtensions.AsBuffer(data));
            stream.Seek(0);
            var image = new Microsoft.UI.Xaml.Media.Imaging.BitmapImage { DecodePixelWidth = 96 };
            await image.SetSourceAsync(stream);
            return image;
        }
        catch (Exception) { return null; }  // Not a picture Windows can read.
    }
}

/// <summary>A cover's colours for the card: the leading one, and nine laid out as they are in the picture, top row first. The Mac's `ArtworkCache.palette`.</summary>
public sealed record CoverColors(Rgb Leading, Rgb[] Grid)
{
    public static async Task<CoverColors?> Of(byte[] data)
    {
        const uint Side = 24;
        try
        {
            using var stream = new InMemoryRandomAccessStream();
            await stream.WriteAsync(System.Runtime.InteropServices.WindowsRuntime.WindowsRuntimeBufferExtensions.AsBuffer(data));
            stream.Seek(0);
            var decoder = await BitmapDecoder.CreateAsync(stream);
            var pixels = (await decoder.GetPixelDataAsync(BitmapPixelFormat.Rgba8, BitmapAlphaMode.Straight, new() { ScaledWidth = Side, ScaledHeight = Side, InterpolationMode = BitmapInterpolationMode.Fant },
                ExifOrientationMode.IgnoreExifOrientation, ColorManagementMode.DoNotColorManage)).DetachPixelData();
            return From(pixels, (int)Side);
        }
        catch (Exception) { return null; }  // Not a picture Windows can read.
    }

    /// <summary>Up to five key colours by k-means; each ninth takes the one most of that part belongs to.</summary>
    public static CoverColors? From(byte[] rgba, int side)
    {
        List<(double R, double G, double B)> colors = [];
        List<int> regions = [];
        for (var i = 0; i < side * side; i++)
        {
            if (rgba[i * 4 + 3] < 128) continue;
            colors.Add((rgba[i * 4] / 255.0, rgba[i * 4 + 1] / 255.0, rgba[i * 4 + 2] / 255.0));
            regions.Add(i / side * 3 / side * 3 + i % side * 3 / side);
        }
        if (colors.Count == 0) return null;
        static double Far((double R, double G, double B) a, (double R, double G, double B) b) => (a.R - b.R) * (a.R - b.R) + (a.G - b.G) * (a.G - b.G) + (a.B - b.B) * (a.B - b.B);

        // Seeds: the average, then each time the colour furthest from every seed so far.
        List<(double R, double G, double B)> centres = [(colors.Average(c => c.R), colors.Average(c => c.G), colors.Average(c => c.B))];
        while (centres.Count < Math.Min(5, colors.Count))
        {
            var furthest = colors.MaxBy(c => centres.Min(s => Far(c, s)));
            if (centres.Min(s => Far(furthest, s)) <= 0.002) break;
            centres.Add(furthest);
        }
        var cluster = new int[colors.Count];
        for (var round = 0; round < 9; round++)
        {
            for (var i = 0; i < cluster.Length; i++) cluster[i] = Enumerable.Range(0, centres.Count).MinBy(c => Far(colors[i], centres[c]));
            if (round == 8) break;
            for (var c = 0; c < centres.Count; c++)
                if (colors.Where((_, i) => cluster[i] == c).ToList() is { Count: > 0 } own) centres[c] = (own.Average(o => o.R), own.Average(o => o.G), own.Average(o => o.B));
        }
        // The leading colour: common, and colourful rather than grey or near black.
        static double Vivid((double R, double G, double B) c) => Math.Max(c.R, Math.Max(c.G, c.B)) - Math.Min(c.R, Math.Min(c.G, c.B));
        var leading = Enumerable.Range(0, centres.Count).MaxBy(c => cluster.Count(x => x == c) * (0.25 + Vivid(centres[c])));
        return new(Gentle(centres[leading]), [.. Enumerable.Range(0, 9).Select(region =>
        {
            var tally = new int[centres.Count];
            for (var i = 0; i < cluster.Length; i++) if (regions[i] == region) tally[cluster[i]]++;
            var best = Enumerable.Range(0, tally.Length).MaxBy(c => tally[c]);
            return Gentle(centres[tally[best] > 0 ? best : leading]);
        })]);
    }

    /// <summary>In a range that reads in light and dark sidebars.</summary>
    private static Rgb Gentle((double R, double G, double B) c)
    {
        var (high, low) = (Math.Max(c.R, Math.Max(c.G, c.B)), Math.Min(c.R, Math.Min(c.G, c.B)));
        var saturation = high > 0 ? (high - low) / high : 0;
        var (wanted, bright) = (Math.Min(saturation * 1.15, 0.8), Math.Clamp(high, 0.4, 0.85));
        // The same hue: each part keeps its place between the lowest and the highest.
        byte Part(double v) => (byte)Math.Round(255 * bright * (1 - wanted * (high > low ? (high - v) / (high - low) : 0)));
        return high > low ? new(Part(c.R), Part(c.G), Part(c.B)) : new((byte)(255 * bright), (byte)(255 * bright), (byte)(255 * bright));
    }
}

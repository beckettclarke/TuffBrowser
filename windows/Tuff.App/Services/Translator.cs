using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using System.Text.Json.Nodes;
using Microsoft.Web.WebView2.Core;
using Tuff.Model;

namespace Tuff;

/// <summary>Translates on this PC with Mozilla's Bergamot, in a page of its own that nobody sees and that goes again when it hasn't been
/// used for a while. The languages come from Mozilla once each and work offline after.</summary>
public static class Translator
{
    private const string Records = "https://firefox.settings.services.mozilla.com/v1/buckets/main/collections/translations-models/records";
    private const string Attachments = "https://firefox-settings-attachments.cdn.mozilla.net/";
    private const string Host = "translator.tuff.invalid", ModelsHost = "languages.tuff.invalid";
    private static readonly HttpClient s_http = new(new SocketsHttpHandler { UseCookies = false }) { Timeout = TimeSpan.FromMinutes(5) };
    private static string Folder { get; } = Path.Combine(Paths.Data, "Languages");
    private static string ListFile => Path.Combine(Folder, "models.json");

    private static TranslationModels? s_models;
    private static HiddenView? s_view;
    private static MainWindow? s_window;
    private static readonly SemaphoreSlim s_turn = new(1, 1), s_getting = new(1, 1);
    private static readonly Microsoft.UI.Xaml.DispatcherTimer s_idle = new() { Interval = TimeSpan.FromMinutes(3) };

    static Translator()
    {
        s_idle.Tick += async (_, _) =>
        {
            if (!await s_turn.WaitAsync(0)) return;
            try { await Close(); } finally { s_turn.Release(); }
        };
    }

    /// <summary>What it takes to go from one language to the other; null when Mozilla has no model for one of them.</summary>
    public static async Task<TranslationModels.Pack[]?> Packs(string from, string to) => (await Models())?.Between(from, to);
    public static bool IsHere(TranslationModels.Pack pack) => pack.Files.All(f => File.Exists(FileOf(pack, f)));
    private static string FileOf(TranslationModels.Pack pack, TranslationModels.File file) => Path.Combine(Folder, pack.Name, file.Kind + ".bin");

    private static async Task<TranslationModels?> Models()
    {
        var isOld = !File.Exists(ListFile) || DateTime.UtcNow - File.GetLastWriteTimeUtc(ListFile) > TimeSpan.FromDays(7);
        if (s_models is not null && !isOld) return s_models;
        string? text = null;
        if (isOld)
        {
            try
            {
                using var limit = new CancellationTokenSource(TimeSpan.FromSeconds(12));
                text = await s_http.GetStringAsync(Records, limit.Token);
                Directory.CreateDirectory(Folder);
                await File.WriteAllTextAsync(ListFile, text);
            }
            catch (Exception e) when (e is HttpRequestException or IOException or TaskCanceledException or UnauthorizedAccessException) { Log.Write($"Translator: {e.Message}"); }
        }
        try
        {
            text ??= File.Exists(ListFile) ? await File.ReadAllTextAsync(ListFile) : null;
            if (text is not null) s_models = new TranslationModels(await Task.Run(() => JsonNode.Parse(text)));
        }
        catch (Exception e) when (e is IOException or JsonException or InvalidOperationException) { Log.Write($"Translator: {e.Message}"); }
        return s_models;
    }

    /// <summary>Gets what isn't here yet. Each file must be exactly the one Mozilla's list names.</summary>
    public static async Task Download(TranslationModels.Pack[] packs, CancellationToken stop)
    {
        // Two pages in one language want the same files.
        await s_getting.WaitAsync(stop);
        try { await Get(packs, stop); }
        finally { s_getting.Release(); }
    }

    private static async Task Get(TranslationModels.Pack[] packs, CancellationToken stop)
    {
        foreach (var pack in packs.Where(p => !IsHere(p)))
        {
            var to = Path.Combine(Folder, pack.Name);
            Directory.CreateDirectory(to);
            await Task.WhenAll(pack.Files.Where(f => !File.Exists(FileOf(pack, f))).Select(async file =>
            {
                var bytes = await s_http.GetByteArrayAsync(Attachments + file.Location, stop);
                if (!Convert.ToHexStringLower(SHA256.HashData(bytes)).Equals(file.Hash, StringComparison.OrdinalIgnoreCase)) throw new IOException($"{file.Name} isn’t the file it should be.");
                await File.WriteAllBytesAsync(FileOf(pack, file) + ".part", bytes, stop);
                File.Move(FileOf(pack, file) + ".part", FileOf(pack, file), overwrite: true);
            }));
            // The ones before it.
            foreach (var old in Directory.GetDirectories(Folder, $"{pack.From}-{pack.To}-*").Where(d => Path.GetFileName(d) != pack.Name))
                try { Directory.Delete(old, recursive: true); } catch (Exception e) when (e is IOException or UnauthorizedAccessException) { }
        }
    }

    public static async Task<string[]> Translate(TranslationModels.Pack[] packs, string[] texts)
    {
        await s_turn.WaitAsync();
        try
        {
            s_idle.Stop();
            var view = await Open();
            foreach (var pack in packs)
            {
                var files = new JsonObject();
                foreach (var file in pack.Files.Where(f => f.Kind is "model" or "lex" or "vocab" or "srcvocab" or "trgvocab")) files[file.Kind] = $"https://{ModelsHost}/{pack.Name}/{file.Kind}.bin";
                if ((await view.Ask($"load({Quoted(pack.Name)}, {Quoted(pack.From)}, {Quoted(pack.To)}, {files.ToJsonString()}, {Quoted(pack.Precision)})", TimeSpan.FromMinutes(1)))?.GetValueKind() != JsonValueKind.True) { await Close(); throw new IOException("The language couldn’t be loaded."); }
            }
            var answer = await view.Ask($"translate({new JsonArray([.. packs.Select(p => (JsonNode)p.Name)]).ToJsonString()}, {new JsonArray([.. texts.Select(t => (JsonNode)t)]).ToJsonString()})", TimeSpan.FromMinutes(2)) as JsonArray;
            if (answer?.Count != texts.Length) { await Close(); throw new IOException("The translator stopped."); }
            return [.. answer.Select(t => t?.GetValue<string>() ?? "")];
        }
        finally { s_idle.Start(); s_turn.Release(); }
    }

    private static string Quoted(string text) => JsonValue.Create(text).ToJsonString();

    private static async Task<HiddenView> Open()
    {
        if (s_view is not null && s_window is not null && App.Windows.Contains(s_window)) return s_view;
        await Close();
        s_window = App.ActiveWindow ?? App.Windows.First();
        var environment = await App.Engine.Environment;
        var options = environment.CreateCoreWebView2ControllerOptions();
        // A profile with none of the user's extensions, which would see its page otherwise, and that leaves nothing behind.
        (options.ProfileName, options.IsInPrivateModeEnabled) = ("Translator", true);
        var view = s_view = await HiddenView.Open(s_window, environment, options);
        view.Core.SetVirtualHostNameToFolderMapping(Host, Paths.Beside(@"Pages\translate"), CoreWebView2HostResourceAccessKind.DenyCors);
        Directory.CreateDirectory(Folder);
        view.Core.SetVirtualHostNameToFolderMapping(ModelsHost, Folder, CoreWebView2HostResourceAccessKind.Allow);
        view.Core.ProcessFailed += (sender, e) => { if (Engine.EndsPage(e)) App.OnUi(() => { if (s_view == view) _ = Close(); }); };
        if (await view.Go($"https://{Host}/index.html")) return view;
        await Close();
        throw new IOException("The translator didn’t open.");
    }

    private static async Task Close()
    {
        s_idle.Stop();
        if (s_view is not { } view) return;
        (s_view, s_window) = (null, null);
        await view.DisposeAsync();
    }

    /// <summary>With Google Translate, by the address its own extension uses: no key and no cookies, but the text goes to Google.</summary>
    public static async Task<string[]> Google(string[] texts, string from, string to, CancellationToken stop)
    {
        // Well under what one request may hold.
        const int limit = 4500;
        var (chunks, size) = (new List<List<string>> { new() }, 0);
        foreach (var text in texts)
        {
            var length = Encoding.UTF8.GetByteCount(text);
            if (size + length > limit && chunks[^1].Count > 0) { chunks.Add([]); size = 0; }
            chunks[^1].Add(text);
            size += length;
        }
        using var turns = new SemaphoreSlim(4);
        var parts = await Task.WhenAll(chunks.Select(async chunk =>
        {
            await turns.WaitAsync(stop);
            try
            {
                using var body = new FormUrlEncodedContent(chunk.Select(t => new KeyValuePair<string, string>("q", t)));
                using var response = await s_http.PostAsync($"https://translate.googleapis.com/translate_a/t?client=gtx&sl={Languages.Google(from)}&tl={Languages.Google(to)}&format=text", body, stop);
                if (!response.IsSuccessStatusCode) throw new HttpRequestException($"Google Translate didn’t answer ({(int)response.StatusCode}).");
                // One for each text: the translation, or it and the language it was in.
                if (JsonNode.Parse(await response.Content.ReadAsStringAsync(stop)) is not JsonArray list || list.Count != chunk.Count) throw new HttpRequestException("Google Translate’s answer couldn’t be read.");
                return list.Select((entry, i) => (entry is JsonArray pair ? pair.FirstOrDefault() : entry)?.GetValue<string>() ?? chunk[i]).ToArray();
            }
            finally { turns.Release(); }
        }));
        return [.. parts.SelectMany(p => p)];
    }
}

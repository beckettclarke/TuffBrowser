using System.Globalization;
using System.Text.Json;
using System.Text.Json.Nodes;
using Tuff.Model;

namespace Tuff;

/// <summary>A page being shown in another language: the Mac's shared/TuffKit/Web/PageTranslation.swift, whose script collects the page's
/// text and puts the translation in its place. Pages the tab goes to next in the same language are translated as well, until Show Original.</summary>
public sealed class PageTranslation(Page page)
{
    private const string World = "Tuff Translation";
    private static readonly string s_script = File.ReadAllText(Paths.Beside(@"Pages\translate.js"));
    /// <summary>What the script calls to say there is more text answers whoever waits for it.</summary>
    private const string More = """
        if (!window.__tuffMore) {
          let waiting = null, isMore = false;
          window.webkit = { messageHandlers: { tuffTranslate: { postMessage() { isMore = true; waiting?.(); } } } };
          window.__tuffMore = async () => { if (!isMore) await new Promise(done => { waiting = done; }); isMore = false; waiting = null; };
        }

        """;
    private sealed record Following(string Source, string Target, bool IsGoogle, string? Site);

    private Following? _following;
    private CancellationTokenSource? _run;
    private int _page;
    /// <summary>The page it's starting on. One that waits for an answer mustn't keep the next page from it.</summary>
    private int? _starting;

    /// <summary>The page is, or is about to be, in the user's language.</summary>
    public bool IsOn => _run is not null;
    public static string Target => Languages.Code(CultureInfo.CurrentUICulture.Name) ?? "en";
    public string Title => IsOn ? "Show Original" : $"Translate to {Languages.Name(Target)}";

    public void Toggle() { if (IsOn) ShowOriginal(); else _ = Start(); }

    private async void ShowOriginal()
    {
        _following = null;
        Stop();
        try { await Run("window.__tuffTranslate?.restore()"); } catch (Exception e) { Log.Write($"Translation: {e.Message}"); }
    }

    private void Stop() { _run?.Cancel(); _run = null; }

    /// <summary>Another document is loading: what ran was for the one before.</summary>
    public void Moved() { _page++; Stop(); }
    public void Loaded() { if (_following is not null && !IsOn) _ = Start(isFollowing: true); }

    private async Task Start(bool isFollowing = false)
    {
        if (_starting == _page || page.Core is null) return;
        var now = _page;
        _starting = now;
        try
        {
            // Any of these waits can outlast the page, and one the user didn't ask about is never translated, or sent to Google.
            bool IsStillHere() => _page == now && !IsOn && page.Core is not null;
            var target = Target;
            var source = await Language();
            if (!IsStillHere()) return;
            if (source is null) { if (!isFollowing) Say("character.bubble", "Couldn’t tell what language this page is in"); return; }
            if (source == target) { if (!isFollowing) Say("character.bubble", $"This page is already in {Languages.Name(target)}"); return; }
            if (isFollowing && _following?.Source != source) return;
            var packs = await Translator.Packs(source, target);
            if (!IsStillHere()) return;
            bool isGoogle;
            if (packs is not null && packs.All(Translator.IsHere)) isGoogle = false;
            else if (isFollowing && _following is { } following && (!following.IsGoogle || !page.IsPrivate && following.Site is not null && following.Site == await WebsiteData.SiteOf(page.Tab.Url))) isGoogle = following.IsGoogle;
            else
            {
                var choice = await Choose(source, target, packs);
                if (!IsStillHere()) return;
                if (choice is not { } chosen) { if (isFollowing) _following = null; return; }
                isGoogle = chosen;
            }
            var site = await WebsiteData.SiteOf(page.Tab.Url);
            if (!IsStillHere()) return;
            _following = new(source, target, isGoogle, site);
            _run = new CancellationTokenSource();
            _ = Translate(source, target, isGoogle ? null : packs, !isFollowing, _run);
        }
        catch (Exception e) { Log.Write($"Translation: {e.Message}"); }
        finally { if (_starting == now) _starting = null; }
    }

    /// <summary>What its text reads as, else what the page says it's in.</summary>
    private async Task<string?> Language()
    {
        await Run(More + s_script);
        var sample = JsonNode.Parse(await Run("return JSON.stringify(window.__tuffTranslate.sample())") ?? "null");
        var declared = Languages.Code(sample?["lang"]?.GetValue<string>());
        var read = await App.Shield.Ask(page, "language", new() { ["text"] = sample?["text"]?.GetValue<string>() ?? "" });
        // How it's written isn't told apart there.
        if (read?["language"]?.GetValue<string>() is not { } language || Languages.Code(language) is not { } code) return declared;
        if (code == "zh-Hans" && declared == "zh-Hant") return declared;
        return read["sure"]?.GetValue<bool>() == true || declared is null ? code : declared;
    }

    /// <summary>The language isn't on this PC: true for Google, false to download it, null for neither. Settings can answer for the
    /// user, but a page in Incognito never goes to Google unasked.</summary>
    private async Task<bool?> Choose(string source, string target, TranslationModels.Pack[]? packs)
    {
        var isPrivate = page.IsPrivate;
        var setting = App.Settings.Current.Privacy.TranslationFallback;
        if (setting == TranslationFallback.Download && packs is not null) return false;
        if (setting == TranslationFallback.Google && !isPrivate) return true;
        var (from, into) = (Languages.Name(source), Languages.Name(target));
        var remember = isPrivate ? null : "Remember my choice";
        var answer = await page.Window.Prompts.Ask(packs is not null
            ? new Prompt
            {
                IconUrl = page.Tab.FaviconUrl, Symbol = "character.bubble", Title = $"Translate this page from {from}?",
                Message = $"{from} isn’t on this PC yet. Download it ({packs.Where(p => !Translator.IsHere(p)).Sum(p => p.Size) / 1_000_000} MB) to translate here, privately (it works offline after), or use Google Translate now, which sends the page’s text to Google.",
                Confirm = "Download", Alternate = "Use Google", Checkbox = remember,
            }
            : new Prompt
            {
                IconUrl = page.Tab.FaviconUrl, Symbol = "character.bubble", Title = "Translate with Google?",
                Message = $"This PC can’t translate {from} into {into}. Google Translate can, but it sends the page’s text to Google.", Confirm = "Use Google Translate", Checkbox = remember,
            });
        if (!answer.Confirmed && !answer.Alternate) return null;
        var isGoogle = answer.Alternate || packs is null;
        if (answer.Checked) App.Settings.Update(s => s.Privacy.TranslationFallback = isGoogle ? TranslationFallback.Google : TranslationFallback.Download);
        return isGoogle;
    }

    private async Task Translate(string source, string target, TranslationModels.Pack[]? packs, bool announces, CancellationTokenSource run)
    {
        var stop = run.Token;
        try
        {
            if (packs is not null && !packs.All(Translator.IsHere))
            {
                Say("arrow.down.to.line", $"Getting {Languages.Name(source)}…");
                await Translator.Download(packs, stop);
            }
            await NewText();
            stop.ThrowIfCancellationRequested();
            if (announces) Say("character.bubble", $"Translated from {Languages.Name(source)}{(packs is null ? " with Google" : "")}");
            await Run("window.__tuffTranslate.watch()");
            // Each comes back when the page has added text.
            while (true)
            {
                // It fails when the page goes, which `Moved` hears of as well.
                try { await Run("await window.__tuffMore()"); } catch (Exception) { return; }
                stop.ThrowIfCancellationRequested();
                await NewText();
            }
        }
        catch (Exception) when (stop.IsCancellationRequested) { }
        catch (Exception e)
        {
            Log.Write($"Translation: {e.Message}");
            // The page went, or the text couldn't be translated.
            if (_run == run && page.Core is not null) { Stop(); Say("exclamationmark.triangle", "Couldn’t translate this page"); }
        }

        async Task NewText()
        {
            var pairs = (JsonNode.Parse(await Run("return JSON.stringify(window.__tuffTranslate.collect())") ?? "[]") as JsonArray ?? []).OfType<JsonArray>().Select(p => (Id: p[0]!.GetValue<int>(), Text: p[1]!.GetValue<string>())).ToArray();
            // Few at a time on this PC, so the top of the page changes soon.
            foreach (var batch in pairs.Chunk(packs is null ? 400 : 40))
            {
                stop.ThrowIfCancellationRequested();
                string[] texts = [.. batch.Select(p => p.Text)];
                var translated = packs is null ? await Translator.Google(texts, source, target, stop) : await Translator.Translate(packs, texts);
                stop.ThrowIfCancellationRequested();
                var results = new JsonArray([.. batch.Select((p, i) => (JsonNode)new JsonArray(p.Id, translated[i]))]);
                await Run($"window.__tuffTranslate.apply({results.ToJsonString()})");
            }
        }
    }

    private Task<string?> Run(string code) => page.Core is { } core ? Engine.Run(core, World, code) : throw new IOException("The page is gone.");
    private void Say(string symbol, string text) => page.Window.Toast(symbol, text);
}

using System.Runtime.InteropServices;
using System.Text.Json.Nodes;
using Microsoft.UI.Xaml;
using Microsoft.Web.WebView2.Core;
using Tuff.Model;

namespace Tuff;

/// <summary>`SpeechRecognition` for pages and extensions' pages, which WebView2 has in name only: it always ends with a network error.
/// The page's side is the Mac's script (Web/PageSpeech.swift); `Listener` turns what's said into text, on this PC, with the microphone the
/// user put first in Settings › Websites.</summary>
public static class PageSpeech
{
    // Another name each time Tuff starts, for what Tuff calls in the page.
    private static readonly string s_key = "__tuffSpeech" + Random.Shared.NextInt64().ToString("x");
    private static readonly string s_script = File.ReadAllText(Paths.Beside(@"Pages\speech.js")).Replace("{{key}}", s_key);
    // One at a time, as in Chrome.
    private static Session? s_session;

    /// <param name="who">Whose page it is, when that's an extension.</param>
    /// <param name="changed">It began or stopped listening.</param>
    public static async Task Prepare(CoreWebView2 core, MainWindow window, string? who = null, Action? changed = null)
    {
        core.WebMessageReceived += (_, e) =>
        {
            if (JsonNode.Parse(e.WebMessageAsJson) is not JsonObject message || Text(message, "tuff") != "speech" || Text(message, "id") is not { Length: > 0 and <= 64 } id) return;
            var mine = s_session is { } now && now.Core == core && now.Id == id ? now : null;
            switch (Text(message, "op"))
            {
                case "start" when mine is null:
                    s_session?.Abort();
                    s_session = new Session(core, window, id, who, e.Source, Text(message, "lang") ?? "en-US", Is(message, "continuous"), Is(message, "interimResults"), changed);
                    s_session.Start();
                    break;
                case "stop": mine?.Stop(); break;
                case "abort": mine?.Abort(); break;
            }
        };
        // Another document: nobody is left to hear the rest.
        core.ContentLoading += (_, _) => StopAll(core);
        core.ProcessFailed += (_, e) => { if (Engine.EndsPage(e)) StopAll(core); };
        try { await core.AddScriptToExecuteOnDocumentCreatedAsync(s_script); }
        catch (Exception e) when (e is COMException or InvalidOperationException) { Log.Write($"Speech to text: {e.Message}"); }
    }

    private static string? Text(JsonObject message, string key) => message[key] is JsonValue value && value.TryGetValue<string>(out var text) ? text : null;
    private static bool Is(JsonObject message, string key) => message[key] is JsonValue value && value.TryGetValue<bool>(out var on) && on;

    public static bool IsListening(CoreWebView2? core) => core is not null && s_session?.Core == core;
    public static void StopAll(CoreWebView2? core) { if (IsListening(core)) s_session!.Abort(); }

    public static void Pause(CoreWebView2? core, bool pause) { if (IsListening(core)) s_session!.IsPaused = pause; }

    /// <summary>One `start()` to its `end`.</summary>
    private sealed class Session(CoreWebView2 core, MainWindow window, string id, string? who, string url, string language, bool isContinuous, bool wantsInterim, Action? changed)
    {
        private enum Phase { Starting, Listening, Stopping, Ended }

        public CoreWebView2 Core => core;
        public string Id => id;
        /// <summary>It hears silence.</summary>
        public bool IsPaused { get; set; }
        private readonly SpeechPhrases _phrases = new();
        private readonly DispatcherTimer _quiet = new() { Interval = TimeSpan.FromSeconds(8) };
        private Microphones? _microphone;
        private Phase _phase = Phase.Starting;
        private Task _reading = Task.CompletedTask;
        private int _phrase = 1, _read;
        private string _code = "en";
        private bool _hasSpoken, _hasStarted;

        public async void Start()
        {
            changed?.Invoke();
            try
            {
                if (Addresses.Origin(url) is null && !url.StartsWith("chrome-extension://", StringComparison.Ordinal)) { Fail("not-allowed", "Speech recognition needs a secure page."); return; }
                if (!await PageDialogs.MayUseMicrophone(window, url, who)) { Fail("not-allowed", "Microphone access was not allowed."); return; }
                if (_phase != Phase.Starting) return;
                if (Listener.Language(language) is not { } code) { Fail("language-not-supported", $"Speech recognition doesn't support {language}."); return; }
                _code = code;
                if (!Listener.IsHere)
                {
                    // It isn't started afterwards by itself: by then nobody expects the microphone to open.
                    var wants = Listener.IsDownloading || await window.Prompts.Present(new Prompt
                    {
                        Symbol = "mic", Title = "Download speech to text?", Message = $"{who ?? Addresses.DisplayHost(url)} wants to turn what you say into text. Tuff does that on this PC, so nobody else hears it, once it has downloaded what it needs ({Listener.Megabytes} MB).",
                        Confirm = "Download",
                    });
                    Fail("service-not-allowed", "Speech to text isn't on this PC yet.");
                    if (wants) await Download(window);
                    return;
                }
#if DEBUG
                // Hears a sound file instead, at its own pace: 16 bits, one channel, 48,000 samples a second.
                if (Environment.GetEnvironmentVariable("TUFF_SPEECH_TEST_FILE") is { Length: > 0 } file) { _phase = Phase.Listening; await Play(file); return; }
#endif
                var (connected, usual) = await Microphones.Connected();
                if (_phase != Phase.Starting) return;
                if (SpeechMicrophone.Preferred(App.Settings.Current.Privacy.SpeechMicrophones, connected, usual) is not { } device) { Fail("audio-capture", "No microphone was found."); return; }
                _phase = Phase.Listening;
                _microphone = new Microphones();
                _microphone.Start(device, sound => App.OnUi(() => Hear(sound)), e => App.OnUi(() =>
                {
                    Log.Write($"The microphone: {e.Message}");
                    if (e is UnauthorizedAccessException) Fail("not-allowed", "Windows doesn't let apps use the microphone (Settings, Privacy & security, Microphone).");
                    else Fail("audio-capture", _hasStarted ? "The microphone was disconnected." : "The microphone couldn't be opened.");
                }));
            }
            catch (Exception e) { Log.Write($"Speech to text: {e}"); Fail("audio-capture", "The microphone couldn't be opened."); }
        }

#if DEBUG
        private async Task Play(string file)
        {
            var bytes = await File.ReadAllBytesAsync(file);
            var samples = MemoryMarshal.Cast<byte, short>(bytes.AsSpan(44, (bytes.Length - 44) / 2 * 2)).ToArray();
            float[] sound = [.. new float[16000], .. samples.Chunk(3).Select(three => three.Sum(s => s) / 32768f / three.Length), .. new float[64000]];
            foreach (var chunk in sound.Chunk(1600)) { if (_phase != Phase.Listening) return; Hear(chunk); await Task.Delay(100); }
        }
#endif

        private void Hear(float[] sound)
        {
            if (_phase != Phase.Listening) return;
            if (IsPaused) sound = new float[sound.Length];
            if (!_hasStarted)
            {
                _hasStarted = true;
                Send("start");
                Send("audiostart");
                _quiet.Tick += (_, _) => { if (!_hasSpoken && !_phrases.IsSpeaking && _reading.IsCompleted) Fail("no-speech", "No speech was heard."); };
                if (!isContinuous) _quiet.Start();
            }
            foreach (var phrase in _phrases.Hear(sound)) Finish(phrase);
            // What was said so far, each time there's more of it and nothing else is being read.
            if (wantsInterim && _phrases.IsSpeaking && _reading.IsCompleted && _phrases.Current is var soFar && soFar.Length - _read > SpeechPhrases.Rate * 7 / 10)
            {
                _read = soFar.Length;
                _reading = Read(soFar, _phrase, isFinal: false);
            }
        }

        /// <summary>The speaker paused, or stopped: the phrase is read once more, for good.</summary>
        private void Finish(float[] phrase)
        {
            var (number, before) = (_phrase++, _reading);
            _read = 0;
            _reading = Then();
            async Task Then() { await before; await Read(phrase, number, isFinal: true); }
        }

        private async Task Read(float[] sound, int number, bool isFinal)
        {
            if (_phase == Phase.Ended) return;
            try
            {
                var (text, confidence) = await Listener.Read(sound, _code);
                // One still being read when its phrase ended is about to be replaced.
                if (_phase == Phase.Ended || text.Length == 0 || !isFinal && number != _phrase) return;
                if (!_hasSpoken) { _hasSpoken = true; Send("soundstart"); Send("speechstart"); }
                Send("result", new JsonObject { ["segment"] = number, ["final"] = isFinal, ["alternatives"] = new JsonArray(new JsonObject { ["transcript"] = text, ["confidence"] = confidence }) });
                if (isFinal && !isContinuous) End(null);
            }
            catch (Exception e) { Log.Write($"Whisper: {e}"); Fail("service-not-allowed", "Speech recognition couldn't start."); }
        }

        /// <summary>`stop()`: no more listening, and the page gets what was heard.</summary>
        public async void Stop()
        {
            if (_phase == Phase.Starting) { End(null); return; }
            if (_phase != Phase.Listening) return;
            _phase = Phase.Stopping;
            _microphone?.Stop();
            _quiet.Stop();
            if (_phrases.Finish() is { } rest) Finish(rest);
            await Task.WhenAny(_reading, Task.Delay(TimeSpan.FromSeconds(15)));
            End(null);
        }

        public void Abort() => Fail("aborted", "Recognition was aborted.");
        private void Fail(string error, string message) => End(new JsonObject { ["error"] = error, ["message"] = message });

        private void End(JsonObject? error)
        {
            if (_phase == Phase.Ended) return;
            _phase = Phase.Ended;
            _microphone?.Stop();
            _quiet.Stop();
            if (s_session == this) s_session = null;
            if (error is not null) Send("error", error);
            if (_hasSpoken) { Send("speechend"); Send("soundend"); }
            if (_hasStarted) Send("audioend");
            Send("end");
            changed?.Invoke();
        }

        private async void Send(string type, JsonObject? data = null)
        {
            try { await core.ExecuteScriptAsync($"window['{s_key}']?.({JsonValue.Create(id).ToJsonString()}, '{type}', {data?.ToJsonString() ?? "{}"})"); }
            // The page is gone. What listened for it stops as well.
            catch (Exception e) when (e is COMException or InvalidOperationException or ObjectDisposedException) { if (_phase != Phase.Ended) End(null); }
        }
    }

    /// <summary>Gets what speech to text needs, and says how that went.</summary>
    public static async Task Download(MainWindow window)
    {
        if (Listener.IsDownloading) { window.Toast("arrow.down.to.line", "Still getting speech to text…"); return; }
        window.Toast("arrow.down.to.line", "Getting speech to text…");
        try { await Listener.Download(); window.Toast("mic", "Speech to text is ready. Start talking again."); }
        catch (Exception e) when (e is HttpRequestException or IOException or TaskCanceledException or UnauthorizedAccessException)
        {
            Log.Write($"Whisper: {e.Message}");
            window.Toast("exclamationmark.triangle", "Couldn’t download speech to text");
        }
    }
}

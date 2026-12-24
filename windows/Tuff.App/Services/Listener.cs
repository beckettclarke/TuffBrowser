using System.Security.Cryptography;
using System.Text;
using System.Text.RegularExpressions;
using Whisper.net;

namespace Tuff;

/// <summary>Turns speech into text on this PC, with OpenAI's Whisper. Its model is downloaded once, after asking (`PageSpeech`), and leaves
/// memory when nobody has spoken for a while.</summary>
public static partial class Listener
{
    // One version of whisper.cpp's file, so it can't become another one.
    private const string Source = "https://huggingface.co/ggerganov/whisper.cpp/resolve/5359861c739e955e79d9a303bcbc70fb988958b1/ggml-base-q5_1.bin";
    private const string Hash = "422f1ae452ade6f30a004d7e5c6a43195e4433bc370bf23fac9cc591f01a8898";
    public const int Megabytes = 60;

    private static readonly string s_file = Path.Combine(Paths.Data, "Speech", "whisper-base.bin");
    private static readonly SemaphoreSlim s_turn = new(1, 1);
    private static readonly Timer s_idle = new(_ => { if (s_turn.Wait(0)) try { Unload(); } finally { s_turn.Release(); } });
    private static WhisperFactory? s_factory;
    private static Task? s_download;

    public static bool IsHere => File.Exists(s_file);
    public static bool IsDownloading => s_download is { IsCompleted: false };

    public static Task Download() => IsDownloading ? s_download! : s_download = Get();

    private static async Task Get()
    {
        using var http = new HttpClient(new SocketsHttpHandler { UseCookies = false }) { Timeout = TimeSpan.FromMinutes(15) };
        var bytes = await http.GetByteArrayAsync(Source);
        if (Convert.ToHexStringLower(SHA256.HashData(bytes)) != Hash) throw new IOException("The speech model isn’t the file it should be.");
        Directory.CreateDirectory(Path.GetDirectoryName(s_file)!);
        await File.WriteAllBytesAsync(s_file + ".part", bytes);
        File.Move(s_file + ".part", s_file, overwrite: true);
    }

    public static async Task Remove()
    {
        await s_turn.WaitAsync();
        try { Unload(); File.Delete(s_file); }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException) { Log.Write($"Whisper: {e.Message}"); }
        finally { s_turn.Release(); }
    }

    private static void Unload() { s_factory?.Dispose(); s_factory = null; }

    /// <summary>Whisper's name for a page's language; null when it doesn't know it.</summary>
    public static string? Language(string tag)
    {
        var code = tag.Split('-', '_')[0].ToLowerInvariant();
        code = code switch { "nb" => "no", "cmn" => "zh", "fil" => "tl", "iw" => "he", "in" => "id", "jv" => "jw", _ => code };
        return s_languages.Contains(code) ? code : null;
    }

    private static readonly HashSet<string> s_languages = [.. ("en zh de es ru ko fr ja pt tr pl ca nl ar sv it id hi fi vi he uk el ms cs ro da hu ta no th ur hr bg lt la mi ml cy sk te fa lv bn sr az sl kn et mk br eu is hy ne mn bs kk "
        + "sq sw gl mr pa si km sn yo so af oc ka be tg sd gu am yi lo uz fo ht ps tk nn mt sa lb my bo tl mg as tt haw ln ha ba jw su yue").Split(' ')];

    /// <summary>What was said, and how sure it is of that. The text is empty for noise.</summary>
    /// <param name="sound">Up to half a minute, 16,000 samples a second.</param>
    public static async Task<(string Text, float Confidence)> Read(float[] sound, string language)
    {
        await s_turn.WaitAsync();
        try
        {
            return await Task.Run(async () =>
            {
                s_factory ??= WhisperFactory.FromPath(s_file, new WhisperFactoryOptions { UseGpu = false });
                // It always reads half a minute; a shorter window makes a short phrase quick.
                var window = Math.Clamp((sound.Length / 320 + 128 + 63) / 64 * 64, 512, 1500);
                await using var reader = s_factory.CreateBuilder().WithLanguage(language).WithThreads(Math.Clamp(Environment.ProcessorCount / 2, 2, 8))
                    .WithNoContext().WithProbabilities().WithAudioContextSize(window).Build();
                // It won't read less than a second.
                if (sound.Length < 20_000) Array.Resize(ref sound, 20_000);
                var (text, sure, count) = (new StringBuilder(), 0f, 0);
                await foreach (var part in reader.ProcessAsync(sound))
                {
                    if (part.NoSpeechProbability > 0.6 && part.Probability < 0.5) continue;
                    text.Append(part.Text);
                    sure += part.Probability;
                    count++;
                }
                return (Aside().Replace(text.ToString(), "").Trim(), count == 0 ? 0 : sure / count);
            });
        }
        finally { s_turn.Release(); s_idle.Change(TimeSpan.FromMinutes(3), Timeout.InfiniteTimeSpan); }
    }

    /// <summary>It writes down sounds as well: “[MUSIC]”, “(coughs)”, “♪”.</summary>
    [GeneratedRegex(@"\[[^\]]*\]|\([^)]*\)|\*[^*]*\*|♪")]
    private static partial Regex Aside();
}

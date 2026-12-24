using Windows.Media.Core;
using Windows.Media.Playback;
using Windows.Media.SpeechSynthesis;

namespace Tuff;

/// <summary>Reads text aloud with the voice chosen in Windows, on this PC (the Mac's Speech › Start Speaking).</summary>
public static class Speech
{
    private static MediaPlayer? s_player;
    public static bool IsSpeaking => s_player is not null;

    public static async void Start(string text)
    {
        Stop();
        try
        {
            using var voice = new SpeechSynthesizer();
            var sound = await voice.SynthesizeTextToStreamAsync(text);
            var player = new MediaPlayer { Source = MediaSource.CreateFromStream(sound, sound.ContentType) };
            // Not music: Windows' media keys stay with the page.
            player.CommandManager.IsEnabled = false;
            player.MediaEnded += (_, _) => App.OnUi(() => { if (s_player == player) Stop(); });
            player.MediaFailed += (_, _) => App.OnUi(() => { if (s_player == player) Stop(); });
            Stop();
            s_player = player;
            player.Play();
        }
        catch (Exception e) { Log.Write($"Speech: {e.Message}"); }
    }

    public static void Stop() { s_player?.Dispose(); s_player = null; }
}

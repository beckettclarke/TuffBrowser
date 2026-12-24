using System.Runtime.InteropServices;

namespace Tuff.Model;

/// <summary>Finds the phrases in what a microphone hears: each begins with a voice and ends with a pause. It goes by how loud things are
/// next to the quietest of the last seconds, so a room's own noise isn't taken for talking.</summary>
public sealed class SpeechPhrases
{
    public const int Rate = 16000;
    private const int Frame = Rate * 30 / 1000;
    private const int Pause = Rate, Before = Rate * 2 / 5, After = Rate * 3 / 10, Longest = Rate * 28;
    // About a quarter of a second of voice: less is a click or a bump.
    private const int FewestVoiced = 8;

    private readonly List<float> _heard = [];
    private readonly Queue<float> _levels = new();
    private readonly Queue<bool> _recent = new();
    private int _read, _voiced, _lastVoice;

    /// <summary>Someone is talking, or stopped less than a pause ago.</summary>
    public bool IsSpeaking { get; private set; }
    /// <summary>What was said since the phrase began.</summary>
    public float[] Current => IsSpeaking ? [.. _heard] : [];

    /// <summary>Takes the next piece of sound and gives back the phrases it ended.</summary>
    public List<float[]> Hear(ReadOnlySpan<float> sound)
    {
        var ended = new List<float[]>();
        _heard.AddRange(sound);
        while (_heard.Count - _read >= Frame)
        {
            var isVoice = IsVoice(CollectionsMarshal.AsSpan(_heard).Slice(_read, Frame));
            _read += Frame;
            _recent.Enqueue(isVoice);
            if (_recent.Count > FewestVoiced) _recent.Dequeue();
            if (isVoice) { _voiced++; _lastVoice = _read; }
            if (IsSpeaking)
            {
                if ((_read - _lastVoice >= Pause || _read >= Longest) && End(_read) is { } phrase) ended.Add(phrase);
            }
            else if (_recent.Count(v => v) is >= 4 and var voiced) (IsSpeaking, _voiced) = (true, voiced);
            // Only the moment before it is kept, for a word's quiet start.
            else if (_read - Before is > 0 and var extra) { _heard.RemoveRange(0, extra); (_read, _lastVoice) = (_read - extra, _lastVoice - extra); }
        }
        return ended;
    }

    /// <summary>Nothing more is coming: the phrase so far, if there is one.</summary>
    public float[]? Finish() => IsSpeaking ? End(_heard.Count) : null;

    private float[]? End(int at)
    {
        var phrase = _voiced >= FewestVoiced ? _heard.GetRange(0, Math.Min(at, _lastVoice + After)).ToArray() : null;
        _heard.RemoveRange(0, at);
        _recent.Clear();
        (IsSpeaking, _voiced, _lastVoice, _read) = (false, 0, 0, 0);
        return phrase;
    }

    private bool IsVoice(ReadOnlySpan<float> frame)
    {
        var sum = 0f;
        foreach (var sample in frame) sum += sample * sample;
        var level = MathF.Sqrt(sum / frame.Length);
        _levels.Enqueue(level);
        if (_levels.Count > 200) _levels.Dequeue();
        // A first word has nothing to be compared with yet.
        var quiet = _levels.Count < 10 ? 0.002f : _levels.Order().ElementAt(_levels.Count / 10);
        return level > Math.Max(quiet * 3, 0.004f);
    }
}

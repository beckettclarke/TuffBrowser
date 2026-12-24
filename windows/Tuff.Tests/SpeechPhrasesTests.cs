using Tuff.Model;

namespace Tuff.Tests;

public class SpeechPhrasesTests
{
    private readonly SpeechPhrases _phrases = new();
    private readonly List<float[]> _ended = [];
    private readonly Random _random = new(7);

    private void Hear(double seconds, float loudness)
    {
        for (var left = (int)(seconds * SpeechPhrases.Rate); left > 0; left -= 1600)
            _ended.AddRange(_phrases.Hear([.. Enumerable.Range(0, Math.Min(1600, left)).Select(_ => (float)(_random.NextDouble() * 2 - 1) * loudness)]));
    }

    [Fact]
    public void APauseEndsAPhrase()
    {
        Hear(1, 0.001f);
        Hear(2, 0.2f);
        Assert.True(_phrases.IsSpeaking);
        Hear(0.5, 0.001f);
        Assert.Empty(_ended);
        Hear(2, 0.001f);
        var phrase = Assert.Single(_ended);
        Assert.InRange(phrase.Length / (double)SpeechPhrases.Rate, 2.1, 2.9);
        Assert.False(_phrases.IsSpeaking);
        Hear(1, 0.2f);
        Hear(2, 0.001f);
        Assert.Equal(2, _ended.Count);
    }

    [Fact]
    public void QuietAndClicksAndNoiseAreNotSpeech()
    {
        Hear(3, 0.001f);
        Hear(0.04, 0.8f);
        Hear(3, 0.001f);
        Hear(5, 0.003f);
        Assert.Empty(_ended);
        Assert.False(_phrases.IsSpeaking);
        Assert.Null(_phrases.Finish());
    }

    [Fact]
    public void ALongOneIsCutAndStoppingGivesTheRest()
    {
        Hear(1, 0.001f);
        // Words with gaps in them, as people talk.
        for (var i = 0; i < 100; i++) { Hear(0.3, 0.2f); Hear(0.1, 0.001f); }
        Assert.Single(_ended);
        Assert.InRange(_ended[0].Length, 1, 29 * SpeechPhrases.Rate);
        Assert.NotNull(_phrases.Finish());
        Assert.Null(_phrases.Finish());
    }

    [Fact]
    public void MicrophonesAreUsedInOrder()
    {
        SpeechMicrophone[] here = [new("a", "A"), new("b", "B")];
        Assert.Equal("a", SpeechMicrophone.Preferred([], here, "a"));
        Assert.Equal("b", SpeechMicrophone.Preferred([new("gone", "Gone"), new("b", "B"), SpeechMicrophone.System], here, "a"));
        Assert.Equal("a", SpeechMicrophone.Preferred([SpeechMicrophone.System, new("b", "B")], here, "a"));
        Assert.Null(SpeechMicrophone.Preferred([], [], null));
        Assert.Equal(["system", "gone", "a", "b"], SpeechMicrophone.Shown([new("gone", "Gone")], here).Select(m => m.Id));
    }
}

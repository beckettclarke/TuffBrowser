namespace Tuff.Model;

/// <summary>One entry in Settings › Websites › Speech to text: a microphone, or whichever Windows uses.</summary>
/// <param name="Id">Windows' own for it, which stays the same when it's plugged in again, or "system".</param>
/// <param name="Name">Kept so one that isn't plugged in still has a name in the list.</param>
public sealed record SpeechMicrophone(string Id, string Name)
{
    public static readonly SpeechMicrophone System = new("system", "System input");
    [global::System.Text.Json.Serialization.JsonIgnore] public bool IsSystem => Id == System.Id;

    /// <summary>The first connected one in the user's order; Windows' own when that comes first, or none of them is connected.</summary>
    public static string? Preferred(IEnumerable<SpeechMicrophone> order, IReadOnlyCollection<SpeechMicrophone> connected, string? usual)
    {
        foreach (var choice in order)
        {
            if (choice.IsSystem) break;
            if (connected.Any(d => d.Id == choice.Id)) return choice.Id;
        }
        return usual ?? connected.FirstOrDefault()?.Id;
    }

    /// <summary>The order to show: the saved one, then any connected microphone it doesn't have yet.</summary>
    public static List<SpeechMicrophone> Shown(IReadOnlyCollection<SpeechMicrophone> saved, IReadOnlyCollection<SpeechMicrophone> connected)
    {
        var list = saved.ToList();
        if (!list.Any(m => m.IsSystem)) list.Insert(0, System);
        list.AddRange(connected.Where(d => list.All(m => m.Id != d.Id)));
        return [.. list.Select(m => connected.FirstOrDefault(d => d.Id == m.Id) ?? m)];
    }
}

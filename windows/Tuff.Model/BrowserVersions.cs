namespace Tuff.Model;

/// <summary>What other browsers call themselves by now, for sites that ask (shared/TuffKit/Support/BrowserVersions.swift, with Windows' names).</summary>
public static class BrowserVersions
{
    /// <summary>Chrome ships every two weeks since 153 (8 September 2026). A version counts from a week after its release day.</summary>
    public static int Chrome(DateTime now) => now < new DateTime(2026, 9, 8) ? Counted(142, new(2025, 10, 28), now) : 153 + Math.Max(0, (now - new DateTime(2026, 9, 8)).Days - 7) / 14;
    /// <summary>Firefox ships every four weeks.</summary>
    public static int Firefox(DateTime now) => Counted(144, new(2025, 10, 14), now);
    private static int Counted(int known, DateTime released, DateTime now) => known + Math.Max(0, (now - released).Days) / 28;

    /// <summary>Null for the browser's own.</summary>
    public static string? UserAgent(UserAgentMode mode, string custom, DateTime now) => mode switch
    {
        UserAgentMode.Chrome => $"Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/{Chrome(now)}.0.0.0 Safari/537.36",
        UserAgentMode.Firefox => $"Mozilla/5.0 (Windows NT 10.0; Win64; x64; rv:{Firefox(now)}.0) Gecko/20100101 Firefox/{Firefox(now)}.0",
        UserAgentMode.MacSafari => "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/26.0 Safari/605.1.15",
        UserAgentMode.Custom when custom.Trim().Length > 0 => custom.Trim(),
        _ => null,
    };
}

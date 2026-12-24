using System.Text.Json.Nodes;
using Tuff.Model;

namespace Tuff.Tests;

public sealed class CrashTests
{
    private static string Event(string at, params string[] data) =>
        $"<Event xmlns='http://schemas.microsoft.com/win/2004/08/events/event'><System><TimeCreated SystemTime='{at}'/></System><EventData>{string.Concat(data.Select(d => $"<Data>{System.Security.SecurityElement.Escape(d)}</Data>"))}</EventData></Event>";

    private static string Crash(string path) => Event("2026-12-24T12:02:19.5Z", "Tuff.exe", "0.1.0.0", "6aff0000", "CoreMessagingXP.dll", "12.7.2.0", "6b132d60", "c000027b", "00000000000adf5e", "0x78AC", "0x1DD939E8F13015A", path, @"C:\Windows\x.dll", "id", "", "");

    [Fact]
    public void ACrashSaysWhatWentWrongButNotWhere()
    {
        var stack = CrashReport.Runtime(Event("2026-12-24T12:02:17Z", "Application: Tuff.exe\nCoreCLR Version: 10.0.1\nException Info: System.InvalidOperationException: https://private.example/page?q=1 of someone@example.com in example.org/a\n   at Tuff.App.Go() in C:\\Users\\Some One\\src\\App.cs:line 3\n"))!.Value;
        var report = CrashReport.Parse(Crash(@"C:\Apps\Tuff\Tuff.exe"), @"C:\Apps\Tuff\", "Windows 10.0.26300, X64", [stack])!;
        Assert.Equal("System.InvalidOperationException: <address> of <email> in <address>", report.Summary);
        Assert.Contains("Tuff 0.1.0.0, Windows 10.0.26300, X64", report.Text);
        Assert.Contains("0xc000027b in CoreMessagingXP.dll 12.7.2.0 + 0xadf5e", report.Text);
        Assert.Contains(@"at Tuff.App.Go() in ~\src\App.cs:line 3", report.Text);
        Assert.DoesNotContain("example", report.Text);
        Assert.DoesNotContain("Some One", report.Text);
    }

    [Fact]
    public void AnotherBuildsCrashIsntThisOnes()
    {
        Assert.Null(CrashReport.Parse(Crash(@"C:\Apps\Tuff Old\Tuff.exe"), @"C:\Apps\Tuff\", "", []));
        // An older stack is some other crash's.
        var old = CrashReport.Runtime(Event("2026-12-24T11:00:00Z", "Application: Tuff.exe\nException Info: Old"))!.Value;
        Assert.DoesNotContain("Old", CrashReport.Parse(Crash(@"C:\Apps\Tuff\Tuff.exe"), @"C:\Apps\Tuff", "", [old])!.Text);
        Assert.Null(CrashReport.Runtime("not xml"));
    }

    [Fact]
    public void ADraftFitsInAnAddress()
    {
        var url = new CrashReport(default, "Tuff", new string('é', 200), string.Concat(Enumerable.Repeat("😀 at Tuff.App.Go()\n", 900))).IssueUrl("https://github.com/a/b");
        Assert.InRange(url.Length, 4000, 7000);
        Assert.Contains(Uri.EscapeDataString("\n…\n```"), url);
        Assert.StartsWith("https://github.com/a/b/issues/new?title=Crash%3A%20", url);
    }

    [Fact]
    public void UsageCountsHaveChoicesAndNothingTyped()
    {
        var root = Directory.CreateTempSubdirectory("tuff-usage").FullName;
        try
        {
            var store = new SettingsStore(root);
            store.Update(s => { s.Tabs.Layout = TabLayout.Horizontal; s.Tabs.NewTabPageHorizontal = false; s.Search.CustomTemplate = "https://secret.example/%s"; s.Advanced.UserAgent = UserAgentMode.Custom; s.Advanced.CustomUserAgent = "Secret/1"; s.Privacy.AdBlockAllowlist.Add("secret.example"); });
            var all = UsageProperties.From((JsonObject)JsonNode.Parse(store.Export())!);
            Assert.Equal(24, all.Count);
            Assert.Equal(("horizontal", "custom", false), (all["tab_layout"]!.GetValue<string>(), all["user_agent"]!.GetValue<string>(), all["new_tab_page"]!.GetValue<bool>()));
            Assert.DoesNotContain("ecret", all.ToJsonString());
        }
        finally { Directory.Delete(root, true); }
    }
}

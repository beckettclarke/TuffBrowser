using System.Runtime.InteropServices;
using Tuff.Model;

namespace Tuff;

/// <summary>Tuff's crashes, as Windows keeps them in its Application log, which anyone may read. Nothing is sent by itself: after a crash the next
/// start says so once, and the report can be read, copied, or turned into a GitHub issue that opens in a tab for the user to read and post.</summary>
public static partial class CrashReports
{
    private static readonly string s_file = Path.Combine(Paths.Data, "crashes.txt");

    /// <summary>Newest first. It reads the log: not on the UI thread.</summary>
    public static List<CrashReport> Load(int limit)
    {
        try
        {
            var system = $"Windows {Environment.OSVersion.Version.ToString(3)}, {RuntimeInformation.ProcessArchitecture}";
            var runtime = Events("*[System[Provider[@Name='.NET Runtime'] and EventID=1026]]", 60).Select(CrashReport.Runtime).OfType<(DateTimeOffset, string)>().ToList();
            return [.. Events("*[System[Provider[@Name='Application Error'] and EventID=1000] and EventData[Data='Tuff.exe' or Data='tuff-core.exe']]", 60)
                .Select(xml => CrashReport.Parse(xml, AppContext.BaseDirectory, system, runtime)).OfType<CrashReport>().Take(limit)];
        }
        catch (System.ComponentModel.Win32Exception e) { Log.Write($"Crash reports: {e.Message}"); return []; }
    }

    /// <summary>Looks for a crash since the last look and, if there is one, says so. The first look only marks the time.</summary>
    public static async void CheckAfterLaunch(MainWindow window)
    {
        DateTimeOffset? seen = File.Exists(s_file) && DateTimeOffset.TryParse(File.ReadAllText(s_file), null, System.Globalization.DateTimeStyles.RoundtripKind, out var at) ? at : null;
        var newest = (await Task.Run(() => Load(10))).FirstOrDefault(r => r.Program == "Tuff");
        JsonFile.SaveText(s_file, (newest is not null && newest.Date > seen ? newest.Date : seen ?? DateTimeOffset.UtcNow).ToString("O"));
        if (seen is null || newest is null || newest.Date <= seen || !App.Windows.Contains(window)) return;
        window.Toast("exclamationmark.triangle", "Tuff quit unexpectedly last time", "View Report", () => Show(newest, window.Prompts));
    }

    public static async void Show(CrashReport report, PromptHost prompts)
    {
        var result = await prompts.Ask(new Prompt
        {
            Symbol = "exclamationmark.triangle", SymbolColor = new(255, 149, 0), Title = "Tuff quit unexpectedly", Subtitle = report.Date.ToLocalTime().ToString("f"),
            Message = "Check the report for private details. Report Issue sends the report to GitHub to fill in a draft. You can edit the draft before posting it.",
            Report = report.Text, Confirm = "Report Issue", Cancel = "Close", Alternate = "Copy Report",
        });
        if (result.Alternate) PageMenu.Copy(report.Text);
        if (!result.Confirmed) return;
        var window = App.TuffWindow();
        window.Browser.NewTab(report.IssueUrl(Updates.Repository));
        window.BringForward();
    }

    // Windows' event log. .NET's own reader for it is a package of its own, for these five calls.

    private static List<string> Events(string query, int limit)
    {
        const uint channel = 0x1, newestFirst = 0x200, asXml = 1;
        var all = new List<string>();
        var found = EvtQuery(0, "Application", query, channel | newestFirst);
        if (found == 0) throw new System.ComponentModel.Win32Exception();
        try
        {
            var next = new nint[1];
            while (all.Count < limit && EvtNext(found, 1, next, 2000, 0, out var count) && count == 1)
            {
                try
                {
                    EvtRender(0, next[0], asXml, 0, null, out var size, out _);
                    var text = new char[size / 2 + 1];
                    if (EvtRender(0, next[0], asXml, (uint)text.Length * 2, text, out var used, out _)) all.Add(new string(text, 0, (int)used / 2).TrimEnd('\0'));
                }
                finally { EvtClose(next[0]); }
            }
        }
        finally { EvtClose(found); }
        return all;
    }

    [LibraryImport("wevtapi.dll", SetLastError = true, StringMarshalling = StringMarshalling.Utf16)] private static partial nint EvtQuery(nint session, string path, string query, uint flags);
    [LibraryImport("wevtapi.dll", SetLastError = true)] [return: MarshalAs(UnmanagedType.Bool)] private static partial bool EvtNext(nint found, uint size, [Out] nint[] events, uint timeout, uint flags, out uint count);
    [LibraryImport("wevtapi.dll", SetLastError = true, StringMarshalling = StringMarshalling.Utf16)] [return: MarshalAs(UnmanagedType.Bool)] private static partial bool EvtRender(nint context, nint fragment, uint flags, uint size, [Out] char[]? buffer, out uint used, out uint properties);
    [LibraryImport("wevtapi.dll")] [return: MarshalAs(UnmanagedType.Bool)] private static partial bool EvtClose(nint handle);
}

using System.Diagnostics;
using System.Runtime.InteropServices;
using Tuff.Model;

namespace Tuff;

/// <summary>Sends links from other apps into the space their rule names (Settings → Mods → Link Routing), the Mac's Model/LinkRouter.swift.</summary>
public sealed partial class LinkRoutes
{
    private readonly string _file = Path.Combine(Paths.Data, "link-routes.json");
    private static string SenderFile => Path.Combine(Paths.Cache, "opened-by.txt");
    private List<LinkRoute> _all;

    public LinkRoutes() => _all = JsonFile.Load(_file, ModelJson.Default.ListLinkRoute) ?? [];

    public IReadOnlyList<LinkRoute> All => _all;

    public void Put(LinkRoute rule)
    {
        rule = rule with { SourceApp = rule.SourceApp.Trim(), HostPattern = rule.HostPattern.Trim() };
        if (rule.IsEmpty) return;
        var at = _all.FindIndex(r => r.Id == rule.Id);
        if (at < 0) _all.Add(rule); else _all[at] = rule;
        Save();
    }

    public void Remove(LinkRoute rule) { _all.RemoveAll(r => r.Id == rule.Id); Save(); }

    public void Move(LinkRoute rule, int by)
    {
        var at = _all.FindIndex(r => r.Id == rule.Id);
        if (at < 0 || at + by < 0 || at + by >= _all.Count) return;
        (_all[at], _all[at + by]) = (_all[at + by], _all[at]);
        Save();
    }

    private void Save() => JsonFile.Save(_file, _all, ModelJson.Default.ListLinkRoute);

    /// <summary>The window and space a link from outside goes to: its rule's, wherever that space is open, or else `fallback` as it is.</summary>
    public (MainWindow Window, Space? Space) Destination(string url, string? sender, MainWindow fallback)
    {
        if (_all.Count > 0 && LinkRoute.For(_all, url, NamesOf(sender)) is { } rule)
            foreach (var window in App.BrowserWindows.Where(w => !w.Browser.IsPrivate))
                if (window.Browser.Spaces.FirstOrDefault(s => s.Id == rule.SpaceId) is { } space) return (window, space);
        return (fallback, null);
    }

    // Which app sent a link

    /// <summary>What an app may be called in a rule: "Slack" and "slack.exe".</summary>
    public static string?[] NamesOf(string? program)
    {
        if (program is null) return [];
        try { return [NameOf(program), Path.GetFileName(program)]; } catch (ArgumentException) { return []; }
    }

    public static string NameOf(string program)
    {
        try { if (FileVersionInfo.GetVersionInfo(program).FileDescription?.Trim() is { Length: > 0 } name) return name; }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException or ArgumentException) { }
        return Path.GetFileNameWithoutExtension(program);
    }

    /// <summary>The program that started this one, which for a link is the app it was clicked in. Null when Windows won't say, or it has gone.</summary>
    public static string? Sender()
    {
        try
        {
            using var self = Process.GetCurrentProcess();
            var info = new BasicInformation();
            if (NtQueryInformationProcess(self.Handle, 0, ref info, Marshal.SizeOf<BasicInformation>(), out _) != 0) return null;
            using var parent = Process.GetProcessById((int)info.Parent);
            // The number may have gone to a newer program since.
            return parent.StartTime <= self.StartTime ? parent.MainModule?.FileName : null;
        }
        catch (Exception e) when (e is ArgumentException or InvalidOperationException or System.ComponentModel.Win32Exception) { return null; }
    }

    /// <summary>A second Tuff hands its links to the first, and leaves this beside them.</summary>
    public static void TellSender() { if (Sender() is { } sender) try { Directory.CreateDirectory(Paths.Cache); File.WriteAllText(SenderFile, sender); } catch (Exception e) when (e is IOException or UnauthorizedAccessException) { } }

    public static string? TakeSender()
    {
        try
        {
            if (!File.Exists(SenderFile)) return null;
            var sender = DateTime.UtcNow - File.GetLastWriteTimeUtc(SenderFile) < TimeSpan.FromSeconds(20) ? File.ReadAllText(SenderFile) : null;
            File.Delete(SenderFile);
            return sender;
        }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException) { return null; }
    }

    /// <summary>Apps with a window open now, and those in the Start menu.</summary>
    public static List<(string Name, bool IsRunning)> Apps()
    {
        var names = new SortedDictionary<string, bool>(StringComparer.CurrentCultureIgnoreCase);
        foreach (var process in Process.GetProcesses())
            using (process)
                try { if (process.MainWindowHandle != 0 && process.Id != Environment.ProcessId && process.MainModule?.FileName is { } file) names[NameOf(file)] = true; }
                catch (Exception e) when (e is InvalidOperationException or System.ComponentModel.Win32Exception) { }
        foreach (var folder in new[] { Environment.SpecialFolder.CommonPrograms, Environment.SpecialFolder.Programs })
            try
            {
                foreach (var file in Directory.EnumerateFiles(Environment.GetFolderPath(folder), "*.lnk", new EnumerationOptions { RecurseSubdirectories = true, IgnoreInaccessible = true }))
                    if (Path.GetFileNameWithoutExtension(file) is var name && !name.Contains("uninstall", StringComparison.OrdinalIgnoreCase)) names.TryAdd(name, false);
            }
            catch (Exception e) when (e is IOException or UnauthorizedAccessException) { }
        return [.. names.Select(n => (n.Key, n.Value))];
    }

    [StructLayout(LayoutKind.Sequential)] private struct BasicInformation { public nint Status, Peb, Affinity, Priority, Id, Parent; }
    [LibraryImport("ntdll.dll")] private static partial int NtQueryInformationProcess(nint process, int what, ref BasicInformation information, int size, out int written);
}

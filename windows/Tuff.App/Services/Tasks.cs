using System.Runtime.InteropServices;
using Microsoft.Web.WebView2.Core;
using Tuff.Model;

namespace Tuff;

/// <summary>What Tuff is running, with the memory and processor time of each: Tuff, its core, WebView2's processes, extensions and every tab
/// that's awake. WebView2 says which frames each of its processes draws; Windows says the rest.</summary>
public sealed partial class Tasks
{
    private Dictionary<int, (long Cpu, long At)> _before = [];
    public Dictionary<string, (MainWindow Window, Tab Tab)> Tabs { get; private set; } = [];
    public static long PcMemory { get; } = GC.GetGCMemoryInfo().TotalAvailableMemoryBytes;

    public async Task<List<TaskEntry>> Look()
    {
        var infos = await (await App.Engine.Environment).GetProcessExtendedInfosAsync();
        var pages = new Dictionary<uint, (string Id, MainWindow Window, Tab Tab, Page Page)>();
        foreach (var window in App.Windows)
            foreach (var tab in window.Browser.AllTabs.Append(window.Peeked?.Tab).OfType<Tab>().Distinct())
                if (tab.Page is Page { Core: { } core } page) pages[core.FrameId] = ("tab:" + tab.Id, window, tab, page);
        Tabs = pages.Values.ToDictionary(p => p.Id, p => (p.Window, p.Tab));

        List<(int Pid, CoreWebView2ProcessKind Kind, List<(uint Page, string Source)> Frames)> processes = [];
        foreach (var info in infos)
        {
            List<(uint, string)> frames = [];
            foreach (var frame in info.AssociatedFrameInfos)
            {
                var top = frame;
                while (top.ParentFrameInfo is { } parent) top = parent;
                frames.Add((top.FrameId, frame.Source));
            }
            processes.Add(((int)info.ProcessInfo.ProcessId, info.ProcessInfo.Kind, frames));
        }
        var (own, helper, torrents) = (Environment.ProcessId, App.Core.ProcessId, Torrents.ProcessId);
        var pids = processes.Select(p => p.Pid).Concat([own, helper, torrents]).Where(p => p != 0).Distinct().ToList();
        var (now, words) = await Task.Run(() => (pids.ToDictionary(p => p, Measure), processes.DistinctBy(p => p.Pid).ToDictionary(p => p.Pid, p => Words(p.Pid))));
        var at = Environment.TickCount64;

        double Cpu(int pid) => now.TryGetValue(pid, out var n) && _before.TryGetValue(pid, out var b) && at > b.At
            ? Math.Clamp((n.Cpu - b.Cpu) / 10_000.0 / (at - b.At) / Environment.ProcessorCount * 100, 0, 100) : 0;
        TaskEntry Row(string id, TaskKind kind, string title, string subtitle, int pid, string symbol) => new(id, kind, title, subtitle, pid, now.GetValueOrDefault(pid).Memory, Cpu(pid)) { Symbol = symbol };

        List<TaskEntry> rows = [Row("browser", TaskKind.Browser, "Tuff Browser", "Main process", own, "macwindow")];
        if (helper != 0) rows.Add(Row("core", TaskKind.Browser, "Tuff Core", "History, bookmarks, passwords and sync", helper, "gearshape"));
        if (torrents != 0) rows.Add(Row("torrents", TaskKind.Browser, "Torrents", "Tuff’s torrent client", torrents, "arrow.down.circle"));
        foreach (var (pid, kind, frames) in processes)
        {
            var line = words.GetValueOrDefault(pid) ?? "";
            if (kind == CoreWebView2ProcessKind.Renderer) { rows.AddRange(Drawn(pid, line, frames)); continue; }
            var (title, about, symbol) = kind switch
            {
                CoreWebView2ProcessKind.Browser => ("WebView2", "The browser engine’s main process", "square.stack.3d.up"),
                CoreWebView2ProcessKind.Gpu => ("Graphics & Media", "Draws pages and decodes video", "sparkles"),
                _ when line.Contains("NetworkService") => ("Networking", "WebView2 network & cache", "network"),
                _ when line.Contains("AudioService") => ("Sound", "Plays and records for pages", "speaker.wave.2"),
                _ when line.Contains("StorageService") => ("Storage", "What websites keep on this PC", "externaldrive"),
                _ => ("Helper", "WebView2 process", "gearshape"),
            };
            rows.Add(Row("process:" + pid, TaskKind.Browser, title, about, pid, symbol));
        }
        _before = now.ToDictionary(n => n.Key, n => (n.Value.Cpu, at));
        var shared = rows.Where(r => r.Id.StartsWith("tab:")).GroupBy(r => r.Pid).Where(g => g.Count() > 1).Select(g => g.Key).ToHashSet();
        return [.. rows.Select(r => r.Kind == TaskKind.Tab && shared.Contains(r.Pid) ? r with { IsShared = true } : r)];

        // What a process that draws pages is for: tabs, parts of tabs from other sites, or extensions.
        List<TaskEntry> Drawn(int pid, string line, List<(uint Page, string Source)> frames)
        {
            List<TaskEntry> found = [];
            foreach (var page in frames.GroupBy(f => f.Page))
            {
                if (!pages.TryGetValue(page.Key, out var its)) continue;
                var source = its.Page.Core?.Source;
                var isWhole = page.Any(f => Same(f.Source, source));
                var isPrivate = its.Window.Browser.IsPrivate;
                var place = its.Window.Peeked == its.Page ? "Peek" : its.Window.WebApp is not null ? "Web app" : isPrivate ? "Incognito" : its.Window.Browser.SpaceOf(its.Tab)?.Name;
                var host = Host(isWhole ? source ?? its.Tab.Url : page.First().Source);
                found.Add(isWhole
                    ? Row(its.Id, TaskKind.Tab, its.Tab.DisplayTitle, string.Join(" · ", new[] { host, place }.Where(t => !string.IsNullOrEmpty(t))), pid, isPrivate ? "eye.slash" : "globe") with { IsPrivate = isPrivate, IconUrl = its.Tab.FaviconUrl }
                    : Row($"frame:{pid}:{its.Id}", TaskKind.Tab, host.Length > 0 ? host : "Part of a page", $"Part of {its.Tab.DisplayTitle}", pid, "square.on.square") with { IsPrivate = isPrivate });
            }
            foreach (var record in frames.Select(f => Uri.TryCreate(f.Source, UriKind.Absolute, out var uri) && uri.Scheme == "chrome-extension" ? App.Extensions.Find(uri.Host) : null).OfType<ExtensionRecord>().Distinct())
                found.Add(Row($"ext:{pid}:{record.Id}", TaskKind.Extension, record.Name, "Extension", pid, "puzzlepiece.extension"));
            if (found.Count > 0) return found;
            // An extension's worker has no frame that would say whose it is, nor has a process kept ready for the next page.
            return [line.Contains("--extension-process") ? Row("process:" + pid, TaskKind.Extension, "Extensions in the background", "Tuff’s own blocker, and extensions’ workers", pid, "puzzlepiece.extension")
                : frames.Count > 0 ? Row("process:" + pid, TaskKind.Browser, "Tuff’s own page", "Works in the background", pid, "macwindow")
                : Row("process:" + pid, TaskKind.Browser, "Ready for the next page", "WebView2 keeps one, so pages open faster", pid, "clock")];
        }
    }

    private static bool Same(string a, string? b) => b is not null && a.Split('#')[0] == b.Split('#')[0];
    private static string Host(string? url) => !Uri.TryCreate(url, UriKind.Absolute, out var uri) ? "" : uri.Scheme == "tuff" ? "Tuff" : uri.IsFile ? "On this PC" : uri.Host;

    // Windows

    private static (long Memory, long Cpu) Measure(int pid)
    {
        var process = OpenProcess(0x1000, false, (uint)pid);  // Only what anyone may know of it.
        if (process == 0) return default;
        try
        {
            var memory = new Counters { Size = (uint)Marshal.SizeOf<Counters>() };
            // The number Windows' Task Manager shows. Older Windows only fills in the shorter record.
            if (!GetProcessMemoryInfo(process, ref memory, memory.Size)) { memory.Size -= 16; GetProcessMemoryInfo(process, ref memory, memory.Size); }
            GetProcessTimes(process, out _, out _, out var kernel, out var user);
            return ((long)(memory.PrivateWorkingSet > 0 ? memory.PrivateWorkingSet : memory.Private), kernel + user);
        }
        finally { CloseHandle(process); }
    }

    /// <summary>What a process was started with, which says what kind of helper it is.</summary>
    private static unsafe string Words(int pid)
    {
        var process = OpenProcess(0x1000, false, (uint)pid);
        if (process == 0) return "";
        try
        {
            const int commandLine = 60;  // A length, then a pointer to the text after it.
            _ = NtQueryInformationProcess(process, commandLine, null, 0, out var size);
            if (size is 0 or > 1 << 20) return "";
            var buffer = new byte[size];
            fixed (byte* start = buffer) return NtQueryInformationProcess(process, commandLine, start, size, out _) == 0 ? new string(*(char**)(start + 8), 0, *(ushort*)start / 2) : "";
        }
        finally { CloseHandle(process); }
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct Counters { public uint Size, Faults; public nuint PeakWorkingSet, WorkingSet, A, B, C, D, Pagefile, PeakPagefile, Private, PrivateWorkingSet; public ulong SharedCommit; }

    [LibraryImport("kernel32.dll")] private static partial nint OpenProcess(uint access, [MarshalAs(UnmanagedType.Bool)] bool inherit, uint pid);
    [LibraryImport("kernel32.dll")] [return: MarshalAs(UnmanagedType.Bool)] private static partial bool CloseHandle(nint handle);
    [LibraryImport("kernel32.dll", EntryPoint = "K32GetProcessMemoryInfo")] [return: MarshalAs(UnmanagedType.Bool)] private static partial bool GetProcessMemoryInfo(nint process, ref Counters counters, uint size);
    [LibraryImport("kernel32.dll")] [return: MarshalAs(UnmanagedType.Bool)] private static partial bool GetProcessTimes(nint process, out long created, out long exited, out long kernel, out long user);
    [LibraryImport("ntdll.dll")] private static unsafe partial int NtQueryInformationProcess(nint process, int what, void* answer, uint size, out uint needed);
}

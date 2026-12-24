using System.Runtime.InteropServices;
using Tuff.Model;

namespace Tuff;

/// <summary>What right-clicking Tuff on the taskbar offers, the Mac's Dock menu (App/DockMenu.swift): new tabs and windows, the spaces, what was
/// closed lately. Windows keeps the list and starts Tuff with a command line for each (`CommandLine`).</summary>
public static class JumpList
{
    private const int ClosedLimit = 8;
    private static string s_shown = "";

    /// <summary>With a data folder of its own this is a Tuff being tried out, which leaves the taskbar alone.</summary>
    private static bool IsOff => Environment.GetEnvironmentVariable("TUFF_DATA_DIR") is { Length: > 0 } && Environment.GetEnvironmentVariable("TUFF_JUMP_LIST") != "1";

    public static void Update(Browser browser)
    {
        if (IsOff) return;
        List<(string Title, string Arguments)> tasks = [("New Tab", "--new-tab"), ("New Window", "--new-window"), ("New Incognito Window", "--incognito")];
        List<(string Title, string Arguments)> spaces = browser.Spaces.Count < 2 ? [] : [.. browser.Spaces.Select(s => (browser.Profiles.Count > 1 ? $"{s.Name} · {browser.ProfileOf(s).Name}" : s.Name, "--space " + s.Id))];
        // Windows writes the list to the disk, so what isn't to be kept there stays out of it.
        List<(string Title, string Arguments)> closed = App.Settings.Current.Privacy is { SaveHistory: true, ClearHistoryOnQuit: false }
            ? [.. browser.ClosedTabs.AsEnumerable().Reverse().Where(t => t.Url is not null).Take(ClosedLimit).Select(t => (Menu.Short(t.CustomTitle ?? (t.Title.Trim() is { Length: > 0 } title ? title : Addresses.DisplayHost(t.Url!))), "--reopen " + t.Id))] : [];
        var now = string.Join('\n', spaces.Concat(closed));
        if (now == s_shown && s_shown.Length > 0) return;
        s_shown = now + " ";
        try { Write(tasks, ("Spaces", spaces), ("Recently Closed", closed)); }
        catch (Exception e) when (e is COMException or InvalidCastException or UnauthorizedAccessException) { Log.Write($"Jump list: {e.Message}"); }
    }

    /// <summary>Takes it off the taskbar.</summary>
    public static void Remove()
    {
        try { ((ICustomDestinationList)new DestinationList()).DeleteList(null); }
        catch (Exception e) when (e is COMException or InvalidCastException) { Log.Write($"Jump list: {e.Message}"); }
    }

    private static void Write(List<(string, string)> tasks, params (string Title, List<(string, string)> Items)[] groups)
    {
        var list = (ICustomDestinationList)new DestinationList();
        var kind = typeof(IObjectArray).GUID;
        list.BeginList(out _, ref kind, out _);
        foreach (var (title, items) in groups)
            // Refused when the user has turned recent items off in Windows. The spaces aren't that, and go with the tasks then.
            if (items.Count > 0) try { list.AppendCategory(title, Links(items)); } catch (Exception e) when (e is COMException or UnauthorizedAccessException) { if (title == "Spaces") tasks.AddRange(items); }
        list.AddUserTasks(Links(tasks));
        list.CommitList();
    }

    private static IObjectArray Links(List<(string Title, string Arguments)> items)
    {
        var all = (IObjectCollection)new ObjectCollection();
        foreach (var (title, arguments) in items) all.AddObject(Shell.Link(arguments, title: title));
        return (IObjectArray)all;
    }

    [ComImport, Guid("77f10cf0-3db5-4966-b520-b7c54fd35ed6")] private class DestinationList;
    [ComImport, Guid("2d3468c1-36a7-43b6-ac24-d3f02fd9607a")] private class ObjectCollection;

    [ComImport, Guid("6332debf-87b5-4670-90c0-5e57b408a49e"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    private interface ICustomDestinationList
    {
        void SetAppID([MarshalAs(UnmanagedType.LPWStr)] string id);
        void BeginList(out uint slots, ref Guid kind, [MarshalAs(UnmanagedType.Interface)] out object removed);
        void AppendCategory([MarshalAs(UnmanagedType.LPWStr)] string title, IObjectArray items);
        void AppendKnownCategory(int category);
        void AddUserTasks(IObjectArray items);
        void CommitList();
        void GetRemovedDestinations(ref Guid kind, [MarshalAs(UnmanagedType.Interface)] out object removed);
        void DeleteList([MarshalAs(UnmanagedType.LPWStr)] string? id);
        void AbortList();
    }

    [ComImport, Guid("92CA9DCD-5622-4bba-A805-5E9F541BD8C9"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    private interface IObjectArray
    {
        void GetCount(out uint count);
        void GetAt(uint index, ref Guid kind, [MarshalAs(UnmanagedType.Interface)] out object item);
    }

    [ComImport, Guid("5632b1a4-e38a-400a-928a-d4cd63230295"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    private interface IObjectCollection
    {
        void GetCount(out uint count);
        void GetAt(uint index, ref Guid kind, [MarshalAs(UnmanagedType.Interface)] out object item);
        void AddObject([MarshalAs(UnmanagedType.IUnknown)] object item);
        void AddFromArray(IObjectArray items);
        void RemoveObjectAt(uint index);
        void Clear();
    }
}

using System.Runtime.InteropServices;

namespace Tuff;

/// <summary>Windows' shortcuts, and what it knows a taskbar button by.</summary>
public static class Shell
{
    private static readonly Guid s_app = new("9F4C2855-9F79-4B39-A8D0-E1D42DE1D5F3"), s_summary = new("F29F85E0-4FF9-1068-AB91-08002B27B3D9");

    /// <summary>A shortcut to this Tuff.</summary>
    /// <param name="identity">What the taskbar groups its windows by, when not with Tuff's own.</param>
    /// <param name="title">Its name in a jump list.</param>
    internal static IShellLink Link(string arguments, string? icon = null, string? identity = null, string? title = null)
    {
        var link = (IShellLink)new ShellLink();
        link.SetPath(Environment.ProcessPath!);
        link.SetArguments(arguments);
        link.SetIconLocation(icon ?? Environment.ProcessPath!, 0);
        var properties = (IPropertyStore)link;
        if (title is not null) Set(properties, s_summary, 2, title);
        if (identity is not null) Set(properties, s_app, 5, identity);
        properties.Commit();
        return link;
    }

    internal static void Save(IShellLink link, string file)
    {
        Directory.CreateDirectory(Path.GetDirectoryName(file)!);
        ((System.Runtime.InteropServices.ComTypes.IPersistFile)link).Save(file, true);
    }

    /// <summary>Gives a window a taskbar button of its own, which starts it again once it's pinned.</summary>
    public static void Identify(nint window, string identity, string name, string icon, string command)
    {
        try
        {
            var kind = typeof(IPropertyStore).GUID;
            Marshal.ThrowExceptionForHR(SHGetPropertyStoreForWindow(window, ref kind, out var properties));
            Set(properties, s_app, 2, command);
            Set(properties, s_app, 3, icon);
            Set(properties, s_app, 4, name);
            Set(properties, s_app, 5, identity);
        }
        catch (Exception e) when (e is COMException or InvalidCastException) { Log.Write($"A window’s taskbar button: {e.Message}"); }
    }

    /// <summary>Puts a small picture on a window's taskbar button, or takes it off.</summary>
    /// <param name="pixels">Premultiplied BGRA, `side` × `side`.</param>
    public static void Badge(nint window, byte[]? pixels, int side, string text)
    {
        nint icon = 0;
        try
        {
            if (pixels is not null) icon = Icon(pixels, side);
            var taskbar = (ITaskbarList3)new TaskbarList();
            taskbar.HrInit();
            taskbar.SetOverlayIcon(window, icon, text);
        }
        catch (Exception e) when (e is COMException or InvalidCastException) { Log.Write($"A badge: {e.Message}"); }
        finally { if (icon != 0) DestroyIcon(icon); }
    }

    private static nint Icon(byte[] pixels, int side)
    {
        var (mask, color) = (CreateBitmap(side, side, 1, 1, new byte[(side + 15) / 16 * 2 * side]), CreateBitmap(side, side, 1, 32, pixels));
        var info = new IconInfo { IsIcon = 1, Mask = mask, Color = color };
        var icon = CreateIconIndirect(ref info);
        DeleteObject(mask);
        DeleteObject(color);
        return icon;
    }

    private static void Set(IPropertyStore properties, Guid format, uint id, string text)
    {
        var key = new PropertyKey { Format = format, Id = id };
        var value = new PropVariant { Kind = 31, Text = Marshal.StringToCoTaskMemUni(text) };
        try { properties.SetValue(ref key, ref value); }
        finally { Marshal.FreeCoTaskMem(value.Text); }
    }

    [StructLayout(LayoutKind.Sequential)] private struct IconInfo { public int IsIcon, X, Y; public nint Mask, Color; }
    [DllImport("shell32.dll")] private static extern int SHGetPropertyStoreForWindow(nint window, ref Guid kind, [MarshalAs(UnmanagedType.Interface)] out IPropertyStore properties);
    [DllImport("gdi32.dll")] private static extern nint CreateBitmap(int width, int height, uint planes, uint bits, byte[] data);
    [DllImport("gdi32.dll")] private static extern bool DeleteObject(nint thing);
    [DllImport("user32.dll")] private static extern nint CreateIconIndirect(ref IconInfo info);
    [DllImport("user32.dll")] private static extern bool DestroyIcon(nint icon);

    [ComImport, Guid("00021401-0000-0000-C000-000000000046")] private class ShellLink;
    [ComImport, Guid("56FDF344-FD6D-11d0-958A-006097C9A090")] private class TaskbarList;

    [StructLayout(LayoutKind.Sequential, Pack = 4)] internal struct PropertyKey { public Guid Format; public uint Id; }
    [StructLayout(LayoutKind.Sequential)] internal struct PropVariant { public ushort Kind, A, B, C; public nint Text, More; }

    [ComImport, Guid("ea1afb91-9e28-4b86-90e9-9e9f8a5eefaf"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    private interface ITaskbarList3
    {
        void HrInit();
        void AddTab(nint window);
        void DeleteTab(nint window);
        void ActivateTab(nint window);
        void SetActiveAlt(nint window);
        void MarkFullscreenWindow(nint window, bool on);
        void SetProgressValue(nint window, ulong done, ulong total);
        void SetProgressState(nint window, int state);
        void RegisterTab(nint tab, nint window);
        void UnregisterTab(nint tab);
        void SetTabOrder(nint tab, nint before);
        void SetTabActive(nint tab, nint window, uint reserved);
        void ThumbBarAddButtons(nint window, uint count, nint buttons);
        void ThumbBarUpdateButtons(nint window, uint count, nint buttons);
        void ThumbBarSetImageList(nint window, nint images);
        void SetOverlayIcon(nint window, nint icon, [MarshalAs(UnmanagedType.LPWStr)] string text);
    }

    [ComImport, Guid("000214F9-0000-0000-C000-000000000046"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    internal interface IShellLink
    {
        void GetPath(nint text, int length, nint found, uint flags);
        void GetIDList(out nint list);
        void SetIDList(nint list);
        void GetDescription(nint text, int length);
        void SetDescription([MarshalAs(UnmanagedType.LPWStr)] string text);
        void GetWorkingDirectory(nint text, int length);
        void SetWorkingDirectory([MarshalAs(UnmanagedType.LPWStr)] string path);
        void GetArguments(nint text, int length);
        void SetArguments([MarshalAs(UnmanagedType.LPWStr)] string arguments);
        void GetHotkey(out ushort key);
        void SetHotkey(ushort key);
        void GetShowCmd(out int show);
        void SetShowCmd(int show);
        void GetIconLocation(nint text, int length, out int index);
        void SetIconLocation([MarshalAs(UnmanagedType.LPWStr)] string path, int index);
        void SetRelativePath([MarshalAs(UnmanagedType.LPWStr)] string path, uint reserved);
        void Resolve(nint window, uint flags);
        void SetPath([MarshalAs(UnmanagedType.LPWStr)] string path);
    }

    [ComImport, Guid("886d8eeb-8cf2-4446-8d02-cdba1dbdcf99"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    internal interface IPropertyStore
    {
        void GetCount(out uint count);
        void GetAt(uint index, out PropertyKey key);
        void GetValue(ref PropertyKey key, out PropVariant value);
        void SetValue(ref PropertyKey key, ref PropVariant value);
        void Commit();
    }
}

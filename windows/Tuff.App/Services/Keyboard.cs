using System.Runtime.InteropServices;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;
using Tuff.Model;

namespace Tuff;

/// <summary>Finds shortcuts among the keys on their way to Tuff's windows. It watches this thread's own messages (never other
/// apps'), which with `AllowHostInputProcessing` include those meant for pages.
///
/// A page gets first go at a shortcut that isn't reserved: the key is let through, `PageScripts.Keys` says whether the page used it,
/// and the command runs if not. A page that can't answer (an error, a PDF, one that hangs) loses its go after a moment.</summary>
public static partial class Keyboard
{
    private const int WH_GETMESSAGE = 3, WM_KEYDOWN = 0x100, WM_SYSKEYDOWN = 0x104, WM_MBUTTONUP = 0x208, WM_POINTERUP = 0x247, WM_LBUTTONDOWN = 0x201, WM_POINTERDOWN = 0x246, WM_NULL = 0;
    private static readonly TimeSpan PageMayTake = TimeSpan.FromMilliseconds(250);

    [StructLayout(LayoutKind.Sequential)]
    private struct Message { public nint Window; public uint Id; public nint W, L; public uint Time; public int X, Y; }

    private delegate nint Hook(int code, nint w, nint l);
    [LibraryImport("user32.dll", EntryPoint = "SetWindowsHookExW")] private static partial nint SetWindowsHookEx(int kind, nint hook, nint module, uint thread);
    [LibraryImport("user32.dll")] private static partial nint CallNextHookEx(nint hook, int code, nint w, nint l);
    [LibraryImport("kernel32.dll")] private static partial uint GetCurrentThreadId();
    [LibraryImport("user32.dll")] private static partial short GetKeyState(int key);
    [LibraryImport("user32.dll")] private static partial nint GetActiveWindow();

    private static Hook? s_hook;  // Kept, or it'd be collected while Windows still calls it.
    private static (Command Command, MainWindow Window, DateTime At)? s_pending;
    private static DateTime s_middle;
    private static DispatcherTimer? s_wait;
    /// <summary>Tuff's windows that aren't for browsing, by their handles, and whether keys may close one now.</summary>
    private static readonly Dictionary<nint, (Window Window, Func<bool>? IsFree)> s_others = [];

    public static bool MiddleClickedJustNow => DateTime.UtcNow - s_middle < TimeSpan.FromMilliseconds(700);

    /// <summary>The last real key or click, in the window or a page.</summary>
    public static DateTime LastInput { get; private set; }

    public static void Start()
    {
        s_hook = Seen;
        if (SetWindowsHookEx(WH_GETMESSAGE, Marshal.GetFunctionPointerForDelegate(s_hook), 0, GetCurrentThreadId()) == 0) Log.Write("Shortcuts: the hook couldn’t be set");
        s_wait = new DispatcherTimer { Interval = PageMayTake };
        s_wait.Tick += (_, _) => PageAnswered(false);
    }

    /// <summary>Settings, say. While it's in front, its keys aren't the browser window's behind it.</summary>
    /// <param name="isFree">False while it has a question for the user.</param>
    public static void Watch(Window other, Func<bool>? isFree = null)
    {
        var handle = WinRT.Interop.WindowNative.GetWindowHandle(other);
        s_others[handle] = (other, isFree);
        other.Closed += (_, _) => s_others.Remove(handle);
    }

    private static unsafe nint Seen(int code, nint w, nint l)
    {
        // `w` is 1 when the message is being taken off the queue, not only looked at.
        if (code >= 0 && w == 1)
        {
            var message = (Message*)l;
            if (message->Id == WM_MBUTTONUP || message->Id == WM_POINTERUP && (message->W >> 16 & 0x40) != 0) s_middle = DateTime.UtcNow;
            if (message->Id is WM_KEYDOWN or WM_SYSKEYDOWN or WM_LBUTTONDOWN or WM_POINTERDOWN) LastInput = DateTime.UtcNow;
            if (message->Id is WM_KEYDOWN or WM_SYSKEYDOWN && Pressed((int)message->W, (message->L & 0x40000000) != 0)) message->Id = WM_NULL;
        }
        return CallNextHookEx(0, code, w, l);
    }

    /// <summary>True when the key was a shortcut and must go no further.</summary>
    private static bool Pressed(int key, bool isRepeat)
    {
        if (App.ActiveWindow is not { } window) return false;
        bool Down(int k) => (GetKeyState(k) & 0x8000) != 0;
        bool ctrl = Down(0x11), shift = Down(0x10), alt = Down(0x12);
        // AltGr is Ctrl+Alt, and types characters.
        if (ctrl && alt) return false;
        // Backspace is only for recording a shortcut, where it takes away the one there is.
        if ((key == 0x08 && !ctrl && !alt && window.Recorder is not null ? "Back" : Name(key)) is not { } name) return false;
        var keys = (ctrl ? "Ctrl+" : "") + (alt ? "Alt+" : "") + (shift ? "Shift+" : "") + name;
        if (window.Recorder is { } recorder) { recorder(keys); return true; }
        if (s_others.TryGetValue(GetActiveWindow(), out var other))
        {
            if (isRepeat || other.IsFree?.Invoke() == false || App.Shortcuts.Find(keys)?.Id is not { } id) return false;
            if (id is "closeTab" or "closeWindow") App.OnUi(other.Window.Close);
            else if (id is "newWindow" or "newIncognito" or "settings" or "extensions" or "shortcuts" or "taskManager" or "quit") App.OnUi(() => window.Run(id));
            else return false;
            return true;
        }
        if (!ctrl && !alt && window.FocusedPage?.Card is { Suggestions: { } list } card) return list.Key(name, card.CloseSuggestions);
        if (name == "Escape" && !ctrl && !alt && !shift && window.Prompts.Current is null && window.Editor is null && window.Browser.ClearMarks()) return true;
        if (!ctrl && !alt && !(name[0] == 'F' && name.Length > 1) && name is not ("Escape" or "BrowserBack" or "BrowserForward")) return false;
        if (window.Prompts.Current is not null || window.Editor is not null) return false;
        if (window.WebApp is { } app && window.Peeked is null && keys is AppBar.OpenKeys or AppBar.HomeKeys && window.WebApp is not null)
        {
            App.OnUi(() => { if (keys == AppBar.OpenKeys) AppBar.Leave(window); else AppBar.Home(window, window.WebApp); });
            return true;
        }
        if ((window.PeekCommand(keys) ?? App.Shortcuts.Find(keys)) is not { } command || window.WebApp is not null && !AppBar.Allows(command.Id)) return !isRepeat && App.ExtensionHost.Press(window, keys);
        if (isRepeat && command.Id is not ("nextTab" or "previousTab" or "zoomIn" or "zoomOut" or "findNext" or "findPrevious")) return true;

        var inPage = window.FocusedPage;
        if (command.IsReserved || inPage is null || inPage.IsInternal || inPage.Failed is not null || inPage.Core is null)
        {
            App.OnUi(() => window.Run(command.Id));
            return true;
        }
        s_pending = (command, window, DateTime.UtcNow);
        s_wait?.Stop();
        s_wait?.Start();
        return false;
    }

    /// <summary>The page has had the key; `taken` when it used it.</summary>
    public static void PageAnswered(bool taken)
    {
        s_wait?.Stop();
        if (s_pending is not { } pending) return;
        s_pending = null;
        if (!taken && DateTime.UtcNow - pending.At < TimeSpan.FromSeconds(2)) pending.Window.Run(pending.Command.Id);
    }

    /// <summary>A key's name as `Commands` writes it.</summary>
    private static string? Name(int key) => key switch
    {
        >= 0x30 and <= 0x39 or >= 0x41 and <= 0x5A => ((char)key).ToString(),
        >= 0x60 and <= 0x69 => $"NumPad{key - 0x60}",
        >= 0x70 and <= 0x7B => $"F{key - 0x6F}",
        0x09 => "Tab", 0x1B => "Escape", 0x2E => "Delete", 0x21 => "PageUp", 0x22 => "PageDown",
        0x25 => "Left", 0x26 => "Up", 0x27 => "Right", 0x28 => "Down", 0x0D => "Enter",
        0x6B => "Add", 0x6D => "Subtract", 0xA6 => "BrowserBack", 0xA7 => "BrowserForward",
        0xBB => "=", 0xBD => "-", 0xBC => ",", 0xBE => ".", 0xBF => "/", 0xDC => "\\", 0xDB => "[", 0xDD => "]", 0xBA => ";", 0xDE => "'", 0xC0 => "`",
        _ => null,
    };
}

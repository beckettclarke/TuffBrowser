using System.Runtime.InteropServices;
using Microsoft.Win32;

namespace Tuff;

/// <summary>Puts Tuff in Windows' list of browsers, for this user, so it can be chosen as the default. Only the user can choose it, in
/// Windows' own settings. Nothing is written until they ask.</summary>
public static partial class DefaultBrowser
{
#if DEBUG
    private const string Name = "Tuff (Debug)", Kind = "TuffDebugHTML";
#else
    private const string Name = "Tuff", Kind = "TuffHTML";
#endif
    private const string Client = @"Software\Clients\StartMenuInternet\" + Name, Class = @"Software\Classes\" + Kind, List = @"Software\RegisteredApplications";
    private static readonly string[] s_links = ["http", "https", "magnet"], s_files = [".htm", ".html", ".xhtml", ".pdf", ".torrent"];

    private static string Program => Environment.ProcessPath!;
    private static string Command => $"\"{Program}\" --open \"%1\"";

    public static bool IsDefault => Chosen("https") == Kind;

    private static string? Chosen(string link)
    {
        const string root = @"Software\Microsoft\Windows\Shell\Associations\UrlAssociations\";
        // Newer versions of Windows keep the choice in the first.
        using var latest = Registry.CurrentUser.OpenSubKey($@"{root}{link}\UserChoiceLatest\ProgId");
        using var older = Registry.CurrentUser.OpenSubKey($@"{root}{link}\UserChoice");
        return (latest ?? older)?.GetValue("ProgId") as string;
    }

    /// <summary>Registers Tuff, then opens Windows' page for it.</summary>
    public static async Task Choose()
    {
        try { Register(); }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException or System.Security.SecurityException) { Log.Write($"Default browser: {e.Message}"); }
        await Windows.System.Launcher.LaunchUriAsync(new Uri("ms-settings:defaultapps?registeredAppUser=" + Uri.EscapeDataString(Name)));
    }

    /// <summary>Tuff may have moved since it was registered: links would open nothing.</summary>
    public static void Refresh()
    {
        try
        {
            using var command = Registry.CurrentUser.OpenSubKey(Class + @"\shell\open\command");
            if (command?.GetValue(null) is string known && known != Command) Register();
        }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException or System.Security.SecurityException) { Log.Write($"Default browser: {e.Message}"); }
    }

    public static void Register()
    {
        var icon = $"{Program},0";
        void Set(string key, string? name, string value) { using var k = Registry.CurrentUser.CreateSubKey(key); k.SetValue(name, value); }

        Set(Class, null, "Tuff Document");
        Set(Class, "URL Protocol", "");
        Set(Class + @"\DefaultIcon", null, icon);
        Set(Class + @"\shell\open\command", null, Command);
        Set(Class + @"\Application", "ApplicationName", Name);
        Set(Class + @"\Application", "ApplicationIcon", icon);

        Set(Client, null, Name);
        Set(Client + @"\DefaultIcon", null, icon);
        Set(Client + @"\shell\open\command", null, $"\"{Program}\"");
        Set(Client + @"\Capabilities", "ApplicationName", Name);
        Set(Client + @"\Capabilities", "ApplicationDescription", "A fast, private web browser.");
        Set(Client + @"\Capabilities", "ApplicationIcon", icon);
        foreach (var link in s_links) Set(Client + @"\Capabilities\URLAssociations", link, Kind);
        foreach (var file in s_files) Set(Client + @"\Capabilities\FileAssociations", file, Kind);
        Set(List, Name, Client + @"\Capabilities");
        Tell();
    }

    /// <summary>This copy is being uninstalled. Another copy's registration stays.</summary>
    public static void Forget()
    {
        try
        {
            using var command = Registry.CurrentUser.OpenSubKey(Class + @"\shell\open\command");
            if (command?.GetValue(null) as string == Command) Unregister();
        }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException or System.Security.SecurityException) { }
    }

    public static void Unregister()
    {
        using (var list = Registry.CurrentUser.OpenSubKey(List, writable: true)) list?.DeleteValue(Name, throwOnMissingValue: false);
        Registry.CurrentUser.DeleteSubKeyTree(Client, throwOnMissingSubKey: false);
        Registry.CurrentUser.DeleteSubKeyTree(Class, throwOnMissingSubKey: false);
        Tell();
    }

    [LibraryImport("shell32.dll")] private static partial void SHChangeNotify(int what, uint flags, nint first, nint second);
    private static void Tell() => SHChangeNotify(0x08000000, 0, 0, 0);  // SHCNE_ASSOCCHANGED
}

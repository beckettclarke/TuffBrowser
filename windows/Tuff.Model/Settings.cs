using System.Text.Json;
using System.Text.Json.Nodes;
using System.Text.Json.Serialization;

namespace Tuff.Model;

// The Mac app's settings (desktop/TuffBrowser/Model/AppSettings.swift), group by group under the same names, so a settings
// export or a backup from either opens in the other. A field one of them doesn't know is left at its default.

public enum BackgroundStyle { Glass, Vibrancy, Solid, Seamless }
public enum TabLayout { Vertical, Horizontal }
public enum SidebarSide { Left, Right }
public enum AppearanceMode { Auto, Light, Dark }
public enum NewTabPosition { Top, Bottom }
public enum AfterClose { Below, Above, Recent }
public enum AutoplayPolicy { Allow, Muted, Never }
public enum AnimationSpeed { Relaxed, Normal, Snappy }
public enum AnimationBounce { Smooth, Normal, Bouncy }
/// <summary>`Safari` is the browser's own on both: WebKit's on the Mac, Edge's here. `MacSafari` is Windows' only.</summary>
public enum UserAgentMode { Safari, Chrome, Firefox, Custom, MacSafari }
public enum FolderStyle { Dropdown, Sideways }
public enum TabOverflow { Scroll, Shrink }
public enum LoadingBackdrop { Blank, Clear, Color, LogoGlow, LogoShimmer, LogoFill, LogoBreathe }
public enum LoadingIndicator { Spinner, Bar, Edge }
public enum TranslationFallback { Ask, Download, Google }

public sealed record ThemeSettings
{
    public BackgroundStyle Style { get; set; } = BackgroundStyle.Glass;
    public string TintHex { get; set; } = "#0E1A1C";
    public double TintOpacity { get; set; } = 0.74;
    public double BlurRadius { get; set; } = 36;
    public double Grain { get; set; } = 0.22;
    public double CardRadius { get; set; } = 12;
    public double CardInset { get; set; } = 8;
    /// <summary>Light or dark text on the window. `Auto` is what suits its colour.</summary>
    public AppearanceMode Appearance { get; set; } = AppearanceMode.Auto;
    /// <summary>Windows only: what websites are told. On the Mac they follow the system.</summary>
    public AppearanceMode PageAppearance { get; set; } = AppearanceMode.Auto;
    public bool UseSpaceColors { get; set; } = true;
    public double Sheen { get; set; } = 0.5;
    public bool IncognitoSeamless { get; set; }
    /// <summary>What a page shows before it has drawn anything.</summary>
    public LoadingBackdrop LoadingBackdrop { get; set; } = LoadingBackdrop.Clear;
    public string LoadingColorHex { get; set; } = "#1E2124";
    /// <summary>How a page already on screen shows it's loading.</summary>
    public LoadingIndicator LoadingIndicator { get; set; } = LoadingIndicator.Bar;

    public bool IsDark(Rgb tint) => Appearance switch { AppearanceMode.Light => false, AppearanceMode.Dark => true, _ => tint.IsDark };

    /// <summary>As it came. What a loading page shows is kept: that's on the Animations page.</summary>
    public ThemeSettings Fresh() => new() { LoadingBackdrop = LoadingBackdrop, LoadingColorHex = LoadingColorHex, LoadingIndicator = LoadingIndicator };

    /// <summary>The theme as a window of this kind shows it.</summary>
    public ThemeSettings ForWindow(bool incognito) => incognito && IncognitoSeamless ? this with { Style = BackgroundStyle.Seamless } : this;
}

public sealed record GeneralSettings
{
    public string SearchEngine { get; set; } = "google";
    public bool SearchSuggestions { get; set; } = true;
    /// <summary>Unload background tabs after this many minutes. 0 never does.</summary>
    public int SleepAfterMinutes { get; set; } = 30;
    public double SidebarWidth { get; set; } = 256;
    public double SidePanelWidth { get; set; } = 360;
    public bool RestoreSession { get; set; } = true;
    public bool ReduceMotion { get; set; }
    public AnimationSpeed AnimationSpeed { get; set; } = AnimationSpeed.Normal;
    public AnimationBounce AnimationBounce { get; set; } = AnimationBounce.Normal;
    public bool AutoUpdateExtensions { get; set; } = true;
}

public sealed record BehaviorSettings
{
    public bool ConfirmQuit { get; set; }
    public bool PeekSidebarOnEdge { get; set; } = true;
    /// <summary>Windows only: the bar at the top slides in when the pointer is there.</summary>
    public bool HideTopBar { get; set; }
    public bool NativeContextMenu { get; set; }
}

public sealed record TabSettings
{
    public TabLayout Layout { get; set; } = TabLayout.Vertical;
    public TabLayout IncognitoLayout { get; set; } = TabLayout.Vertical;
    public SidebarSide SidebarSide { get; set; } = SidebarSide.Left;
    public NewTabPosition NewTabPosition { get; set; } = NewTabPosition.Top;
    public AfterClose AfterClose { get; set; } = AfterClose.Below;
    public bool ForegroundLinks { get; set; }
    /// <summary>Archive open tabs not looked at for this many hours. 0 never does.</summary>
    public int CloseIdleAfterHours { get; set; }
    public bool AlwaysShowCloseButton { get; set; }
    public bool CompactRows { get; set; }
    public bool AutoPictureInPicture { get; set; } = true;
    public bool ShowBookmarksBar { get; set; }
    /// <summary>How folders open in the tab strip: down as a menu, or sideways in the strip.</summary>
    public FolderStyle HorizontalFolderStyle { get; set; } = FolderStyle.Dropdown;
    public TabOverflow HorizontalTabOverflow { get; set; } = TabOverflow.Scroll;
    /// <summary>No pinned section of its own: folders and tabs mix in one list.</summary>
    public bool UnifiedTabArea { get; set; }
    public bool NewTabPageHorizontal { get; set; } = true;
    public bool NewTabPageVertical { get; set; }
}

public sealed record SearchSettings
{
    public string CustomTemplate { get; set; } = "";
    public bool HistorySuggestions { get; set; } = true;
    public bool OpenTabSuggestions { get; set; } = true;
    public bool BookmarkSuggestions { get; set; } = true;
}

public sealed record ModSettings
{
    public bool Bangs { get; set; } = true;
    public bool StripTrackingParams { get; set; } = true;
    public bool HideCookieBanners { get; set; }
    public bool MediaPlayer { get; set; } = true;
    public bool MediaPlayerVisualizer { get; set; } = true;
    public bool MediaPlayerProgress { get; set; } = true;
    public bool MediaPlayerOnItsTab { get; set; } = true;
    public bool MediaPlayerTint { get; set; } = true;
    public bool MediaPlayerGlass { get; set; }
}

public sealed record PrivacySettings
{
    public bool SaveHistory { get; set; } = true;
    public bool ClearHistoryOnQuit { get; set; }
    public bool JavaScript { get; set; } = true;
    public bool BlockPopups { get; set; } = true;
    public bool BlockCrossSiteCookies { get; set; } = true;
    [JsonPropertyName("upgradeToHTTPS")] public bool UpgradeToHttps { get; set; } = true;
    [JsonPropertyName("httpsOnly")] public bool HttpsOnly { get; set; }
    public bool Passwords { get; set; } = true;
    public bool ContactAutofill { get; set; }
    public TranslationFallback TranslationFallback { get; set; } = TranslationFallback.Ask;
    public bool FraudWarnings { get; set; } = true;
    public AutoplayPolicy Autoplay { get; set; } = AutoplayPolicy.Allow;
    public bool RememberMediaPermissions { get; set; } = true;
    public bool BlockLocationRequests { get; set; }
    /// <summary>Which microphone speech to text listens with: the first one connected.</summary>
    public List<SpeechMicrophone> SpeechMicrophones { get; set; } = [];
    public bool BlockAds { get; set; } = true;
    public List<string> AdBlockAllowlist { get; set; } = [];
    public bool AllowsAds(string? host) => host is not null && AdBlockAllowlist.Any(site => host == site || host.EndsWith("." + site, StringComparison.OrdinalIgnoreCase));
    public List<string> RegionalFilterLists { get; set; } = [];
    public bool GlobalPrivacyControl { get; set; }
    public bool ShareUsageStats { get; set; } = true;
}

public sealed record DownloadSettings
{
    /// <summary>Empty means the user's Downloads folder.</summary>
    public string FolderPath { get; set; } = "";
    public bool AskWhereToSave { get; set; }
    public bool ShowPanelOnStart { get; set; } = true;
    public bool OpenSafeFiles { get; set; }
}

public sealed record AdvancedSettings
{
    public double DefaultZoom { get; set; } = 1;
    public bool TextOnlyZoom { get; set; }
    public double MinimumFontSize { get; set; }
    public UserAgentMode UserAgent { get; set; } = UserAgentMode.Safari;
    public string CustomUserAgent { get; set; } = "";
    public bool SwipeNavigation { get; set; } = true;
    public bool LinkPreviews { get; set; } = true;
    public bool WebInspector { get; set; } = true;
    /// <summary>The developer tools are under the page, not beside it.</summary>
    public bool InspectorBelow { get; set; }
    /// <summary>The part of the page's card that they take.</summary>
    public double InspectorShare { get; set; } = 0.42;
}

/// <summary>How the viewers for pictures and PDFs were left.</summary>
public sealed record ViewerSettings
{
    public bool ImageInfo { get; set; }
    public bool TransparencyGrid { get; set; }
    public bool PdfSidebar { get; set; }
    /// <summary>Highlight, Underline or StrikeOut, as PDFs call them.</summary>
    public string MarkupStyle { get; set; } = "Highlight";
    /// <summary>yellow, green, blue, pink or purple.</summary>
    public string MarkupColor { get; set; } = "yellow";
}

public sealed record AppSettings
{
    public ThemeSettings Theme { get; set; } = new();
    public GeneralSettings General { get; set; } = new();
    public BehaviorSettings Behavior { get; set; } = new();
    public TabSettings Tabs { get; set; } = new();
    public SearchSettings Search { get; set; } = new();
    public PrivacySettings Privacy { get; set; } = new();
    public DownloadSettings Downloads { get; set; } = new();
    public AdvancedSettings Advanced { get; set; } = new();
    public ModSettings Mods { get; set; } = new();
    public ViewerSettings Viewers { get; set; } = new();
    /// <summary>The user's keyboard shortcuts on Windows: command ID → keys ("Ctrl+Shift+K"), or "" for none. Not the Mac's
    /// "shortcuts", which name other keys and commands.</summary>
    public Dictionary<string, string> WindowsShortcuts { get; set; } = [];
    /// <summary>Groups only the Mac knows, kept so an export goes back as it came.</summary>
    [JsonExtensionData] public Dictionary<string, JsonElement>? Others { get; set; }
}

/// <summary>Settings on disk, and telling the app when they change.</summary>
public sealed class SettingsStore
{
    private readonly string _file;
    public AppSettings Current { get; private set; }
    public event Action? Changed;

    public SettingsStore(string folder)
    {
        _file = Path.Combine(folder, "settings.json");
        Current = JsonFile.Load(_file, ModelJson.Default.AppSettings) ?? new AppSettings();
        // This was what websites are told, before it was the window's text as on the Mac.
        if (Current.Theme.Appearance != AppearanceMode.Auto && !Mentions("pageAppearance")) (Current.Theme.PageAppearance, Current.Theme.Appearance) = (Current.Theme.Appearance, AppearanceMode.Auto);
        // Before there was a choice of user agents, typing one was enough.
        if (Current.Advanced is { UserAgent: UserAgentMode.Safari, CustomUserAgent.Length: > 0 } && !Mentions("userAgent")) Current.Advanced.UserAgent = UserAgentMode.Custom;
    }

    private bool Mentions(string name)
    {
        try { return File.ReadAllText(_file).Contains($"\"{name}\""); }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException) { return true; }
    }

    public void Update(Action<AppSettings> change)
    {
        change(Current);
        Save();
        Changed?.Invoke();
    }

    public void Replace(AppSettings settings)
    {
        Current = settings;
        Save();
        Changed?.Invoke();
    }

    /// <summary>Every setting as it came. Other groups, which only the Mac knows, stay.</summary>
    public void Reset() => Replace(new AppSettings { Others = Current.Others });

    private void Save() => JsonFile.Save(_file, Current, ModelJson.Default.AppSettings);

    public string Export() => Text(Current);
    public static string Text(AppSettings settings) => JsonSerializer.Serialize(settings, ModelJson.Default.AppSettings);

    /// <summary>Takes a settings export from this or the Mac app: what it has replaces what's here, and the rest stays. False when it isn't one.</summary>
    public bool Import(string json)
    {
        if (Merged(Current, json) is not { } settings) return false;
        Replace(settings);
        return true;
    }

    public static AppSettings? Merged(AppSettings current, string json)
    {
        try
        {
            if (JsonNode.Parse(json) is not JsonObject given || given["theme"] is not JsonObject) return null;
            var merged = JsonNode.Parse(Text(current))!.AsObject();
            foreach (var (name, value) in given.ToList())
                if (value is JsonObject group && name != "windowsShortcuts" && merged[name] is JsonObject mine) foreach (var (key, one) in group.ToList()) mine[key] = one?.DeepClone();
                else merged[name] = value?.DeepClone();
            return merged.Deserialize(ModelJson.Default.AppSettings);
        }
        // The last two: a group or a setting given twice, or of another kind than it is.
        catch (Exception e) when (e is JsonException or ArgumentException or InvalidOperationException) { return null; }
    }
}

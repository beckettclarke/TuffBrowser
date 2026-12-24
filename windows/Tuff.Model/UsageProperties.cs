using System.Text.Json.Nodes;

namespace Tuff.Model;

/// <summary>How the main settings are set, for the anonymous usage counts: the Mac's list, by its names (Support/Analytics.swift). Choices and
/// switches only, never anything typed in: a custom search address or user agent is just "custom".</summary>
public static class UsageProperties
{
    private static readonly (string Name, string Group, string Key)[] s_all =
    [
        ("tab_layout", "tabs", "layout"), ("incognito_tab_layout", "tabs", "incognitoLayout"), ("background_style", "theme", "style"), ("appearance", "theme", "appearance"), ("space_colors", "theme", "useSpaceColors"),
        ("search_engine", "general", "searchEngine"), ("search_suggestions", "general", "searchSuggestions"), ("restore_session", "general", "restoreSession"), ("tab_sleep_minutes", "general", "sleepAfterMinutes"),
        ("reduce_motion", "general", "reduceMotion"), ("new_tab_position", "tabs", "newTabPosition"), ("bookmarks_bar", "tabs", "showBookmarksBar"), ("horizontal_folders", "tabs", "horizontalFolderStyle"),
        ("unified_tab_area", "tabs", "unifiedTabArea"), ("compact_rows", "tabs", "compactRows"), ("close_idle_tabs_hours", "tabs", "closeIdleAfterHours"), ("block_ads", "privacy", "blockAds"), ("save_history", "privacy", "saveHistory"),
        ("https_only", "privacy", "httpsOnly"), ("passwords", "privacy", "passwords"), ("translation_fallback", "privacy", "translationFallback"), ("user_agent", "advanced", "userAgent"), ("bangs", "mods", "bangs"),
    ];

    /// <param name="settings">The settings as they're written for a backup, which has the Mac's names and values.</param>
    public static JsonObject From(JsonObject settings)
    {
        var all = new JsonObject();
        foreach (var (name, group, key) in s_all) if (settings[group]?[key] is JsonValue value) all[name] = value.DeepClone();
        var isHorizontal = settings["tabs"]?["layout"]?.GetValue<string>() == "horizontal";
        if (settings["tabs"]?[isHorizontal ? "newTabPageHorizontal" : "newTabPageVertical"] is JsonValue page) all["new_tab_page"] = page.DeepClone();
        return all;
    }
}

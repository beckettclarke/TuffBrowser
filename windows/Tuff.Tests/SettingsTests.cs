using Tuff.Model;
using Xunit;

namespace Tuff.Tests;

public sealed class SettingsTests : IDisposable
{
    private readonly List<string> _folders = [];
    public void Dispose() { foreach (var folder in _folders) Directory.Delete(folder, recursive: true); }

    private string Folder(string? settings = null)
    {
        var folder = Directory.CreateTempSubdirectory("tuff-settings").FullName;
        _folders.Add(folder);
        if (settings is not null) File.WriteAllText(Path.Combine(folder, "settings.json"), settings);
        return folder;
    }

    [Fact]
    public void WhatWebsitesWereToldMovesToItsOwnSetting()
    {
        var before = new SettingsStore(Folder("""{"theme":{"appearance":"light"}}""")).Current.Theme;
        Assert.Equal((AppearanceMode.Light, AppearanceMode.Auto), (before.PageAppearance, before.Appearance));
        // Once it has its own, light text is what it says.
        var after = new SettingsStore(Folder("""{"theme":{"appearance":"light","pageAppearance":"dark"}}""")).Current.Theme;
        Assert.Equal((AppearanceMode.Dark, AppearanceMode.Light), (after.PageAppearance, after.Appearance));
    }

    [Fact]
    public void ResettingTheThemeKeepsHowPagesLoad()
    {
        var theme = new ThemeSettings { Grain = 1, LoadingIndicator = LoadingIndicator.Edge, LoadingBackdrop = LoadingBackdrop.LogoFill }.Fresh();
        Assert.Equal((new ThemeSettings().Grain, LoadingIndicator.Edge, LoadingBackdrop.LogoFill), (theme.Grain, theme.LoadingIndicator, theme.LoadingBackdrop));
    }

    [Fact]
    public void AnExportComesBackAfterAReset()
    {
        var store = new SettingsStore(Folder());
        store.Update(s => { s.Theme.Grain = 0.9; s.Tabs.Layout = TabLayout.Horizontal; });
        var export = store.Export();
        store.Reset();
        Assert.Equal(TabLayout.Vertical, store.Current.Tabs.Layout);
        Assert.True(store.Import(export));
        Assert.Equal((0.9, TabLayout.Horizontal), (store.Current.Theme.Grain, store.Current.Tabs.Layout));
        Assert.False(store.Import("""{"something":"else"}"""));
    }

    [Fact]
    public void ASearchFindsSettingsByOtherWords()
    {
        Assert.Equal(("animations", "Speed"), SettingsIndex.Best("animation speed"));
        Assert.Contains(SettingsIndex.Find("pip"), e => e.Title.StartsWith("Picture in Picture"));
        // Either spelling.
        Assert.Equal(SettingsIndex.Find("loading color").Select(e => e.Title), SettingsIndex.Find("loading colour").Select(e => e.Title));
        Assert.Equal(("privacy", (string?)null), SettingsIndex.Best("privacy"));
        Assert.Null(SettingsIndex.Best("no such thing"));
    }

    [Fact]
    public void EverySettingIsOnAPage()
    {
        Assert.All(SettingsIndex.Entries, e => Assert.True(SettingsIndex.Has(e.Page), e.Title));
        Assert.Empty(SettingsIndex.Entries.GroupBy(e => (e.Page, e.Title)).Where(g => g.Count() > 1).Select(g => g.Key));
    }

    [Theory]
    [InlineData("rgb(34, 68, 102)", "#224466")]
    [InlineData("rgba(255, 0, 0, 0.9)", "#FF0000")]
    [InlineData("#102030", "#102030")]
    [InlineData("oklch(0.5 0.1 20)", null)]
    [InlineData("", null)]
    public void ReadsColoursAsPagesGiveThem(string css, string? hex) => Assert.Equal(hex, Rgb.FromCss(css)?.ToString());
}

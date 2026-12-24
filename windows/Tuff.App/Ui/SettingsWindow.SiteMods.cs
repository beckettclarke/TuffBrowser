using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Tuff.Model;

namespace Tuff;

/// <summary>Settings → Mods → Per-Site Mods and Link Routing.</summary>
public sealed partial class SettingsWindow
{
    private void SiteModRows()
    {
        var all = App.SiteMods.All;
        Group(null, [
            Row("Site mods", all.Count == 0 ? "No site mods yet." : $"{all.Count} {(all.Count == 1 ? "site" : "sites")} customized.", Button("Add Site Mod…", () => _ = EditSiteMod(null))),
            .. all.Select(mod => Row(mod.Host, Summary(mod), Views.Row(6, [
                Button(mod.Enabled ? "Pause" : "Enable", () => { App.SiteMods.Toggle(mod); Again(); }),
                Button("Edit…", () => _ = EditSiteMod(mod)),
                .. mod.ZappedSelectors.Count == 0 ? Array.Empty<FrameworkElement>() : [Button("Unzap", () => { App.SiteMods.UnhideAll(mod); Again(); })],
                Button("Remove", () => { App.SiteMods.Remove(mod); Again(); }, danger: true)])))]);
        Footer("Inject custom CSS or JavaScript only on the sites you choose. Other pages pay nothing. Use “Hide an Element on This Site” in the page menu to click any element and hide it for good. A script’s changes show when the page is next loaded.");

        static string Summary(SiteMod mod)
        {
            List<string> parts = [];
            if (mod.ZappedSelectors.Count > 0) parts.Add($"{mod.ZappedSelectors.Count} zapped");
            if (mod.Css.Trim().Length > 0) parts.Add("CSS");
            if (mod.Js.Trim().Length > 0) parts.Add("JS");
            var what = parts.Count == 0 ? "Empty" : string.Join(" · ", parts);
            return mod.Enabled ? what : "Paused · " + what;
        }
    }

    private async Task EditSiteMod(SiteMod? mod)
    {
        var result = await _prompts.Ask(new Prompt
        {
            Symbol = "paintbrush", Title = mod is null ? "Add Site Mod" : $"Edit Mod for {mod.Host}", Message = "CSS and JS run only on matching sites, where the page can’t see them.", Confirm = mod is null ? "Add" : "Save",
            Fields = [new("Site (e.g. news.ycombinator.com)", mod?.Host ?? ""), new("Custom CSS (optional)", mod?.Css ?? "", Lines: 7), new("Custom JS (optional)", mod?.Js ?? "", Lines: 7)],
        });
        if (!result.Confirmed) return;
        App.SiteMods.Upsert(result.Fields[0], result.Fields[1], result.Fields[2], mod);
        Again();
    }

    private LinkRoute _newRoute = new();
    private Guid? _editedRoute;
    private (string App, string Url) _testedRoute = ("", "");
    private List<(string Name, bool IsRunning)>? _routeApps;

    private static List<Space> AllSpaces => [.. App.Windows.Where(w => !w.Browser.IsPrivate).SelectMany(w => w.Browser.Spaces).DistinctBy(s => s.Id)];

    private async void LinkRouteRows()
    {
        var section = _section;
        if (_routeApps is null) { _routeApps = await Task.Run(LinkRoutes.Apps); if (_section != section) return; }
        var spaces = AllSpaces;
        if (spaces.All(s => s.Id != _newRoute.SpaceId)) _newRoute = _newRoute with { SpaceId = App.MainBrowser.CurrentSpace.Id };

        PlainButton add = null!;
        void Adding(LinkRoute rule) { _newRoute = rule; add.IsEnabled = !rule.IsEmpty; add.Opacity = rule.IsEmpty ? 0.4 : 1; }
        add = Button("Add Rule", () => { App.LinkRoutes.Put(_newRoute); _newRoute = new() { SpaceId = _newRoute.SpaceId }; Again(); });
        Group("New rule", [.. RuleFields(() => _newRoute, Adding, spaces, add)]);
        Adding(_newRoute);
        Footer("Match by app, by website, or both. Domains like figma.com match subdomains too; add a path like github.com/org/* to narrow further.");

        var rules = App.LinkRoutes.All;
        Group("Rules", rules.Count == 0 ? [Row("No routing rules yet", "Add a rule above to send links from apps like Slack or Outlook, or sites like figma.com, straight to a space.", new Border(), "arrow.triangle.branch")] : [.. rules.SelectMany((r, i) => RuleRows(r, i, spaces))]);
        if (rules.Count == 0) return;
        Footer("Checked from top to bottom: the first matching rule that’s on wins. Windows can’t always tell which app sent a link; then only rules by website apply.");

        var outcome = Views.Text("", 12.5, _theme.Ink(0.7), wrap: true);
        void Test()
        {
            var (app, typed) = _testedRoute;
            var url = typed.Trim().Length == 0 ? "https://example.com/" : typed.Contains("://") ? typed.Trim() : "https://" + typed.Trim();
            var found = LinkRoute.For(rules, url, app.Length == 0 ? [] : [app]);
            outcome.Text = typed.Trim().Length == 0 && app.Length == 0 ? "Choose an app or type a link to see where it goes."
                : found is null ? "No rule matches. It opens in your current space."
                : $"Matches rule {rules.ToList().IndexOf(found) + 1}: it opens in {spaces.FirstOrDefault(s => s.Id == found.SpaceId)?.Name ?? "your current space, as the rule’s space isn’t open"}.";
        }
        var link = Fields.Box(_theme, "https://figma.com/file/123", 13, _testedRoute.Url);
        link.FontFamily = Views.Mono;
        link.TextChanged += (_, _) => { _testedRoute.Url = link.Text; Test(); };
        var line = Views.Column(9, Views.Columns("auto,*", AppPicker(_testedRoute.App, app => { _testedRoute.App = app; Test(); }), Fields.Framed(_theme, link).At(left: 8)), outcome);
        line.Padding = new Thickness(14, 11, 14, 11);
        line.Tag = "Test a link";
        Group("Test a link", line);
        Test();
    }

    private IEnumerable<FrameworkElement> RuleFields(Func<LinkRoute> now, Action<LinkRoute> change, List<Space> spaces, FrameworkElement? beside)
    {
        yield return Row("From app", "Which app the link is opened from.", AppPicker(now().SourceApp, app => change(now() with { SourceApp = app })));
        var pattern = Fields.Box(_theme, "figma.com or github.com/org/*", 13, now().HostPattern);
        pattern.FontFamily = Views.Mono;
        pattern.TextChanged += (_, _) => change(now() with { HostPattern = pattern.Text });
        var frame = Fields.Framed(_theme, pattern);
        frame.Width = 250;
        yield return Row("Link matches", "Host or path. Leave it blank for any link.", frame);
        var box = new ComboBox { MinWidth = 150, FontSize = 13, CornerRadius = new CornerRadius(8) };
        foreach (var space in spaces) box.Items.Add(space.Name);
        box.SelectedIndex = spaces.FindIndex(s => s.Id == now().SpaceId);
        box.SelectionChanged += (_, _) => { if (box.SelectedIndex >= 0) change(now() with { SpaceId = spaces[box.SelectedIndex].Id }); };
        Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(box, "Open in space");
        yield return Row("Open in space", null, beside is null ? box : Views.Row(8, box, beside));
    }

    private IEnumerable<FrameworkElement> RuleRows(LinkRoute rule, int at, List<Space> spaces)
    {
        var space = spaces.FirstOrDefault(s => s.Id == rule.SpaceId);
        var what = string.Join(" · ", new[] { rule.SourceApp, rule.HostPattern.Length > 0 ? rule.HostPattern : "any link" }.Where(w => w.Length > 0));
        var buttons = Views.Row(4);
        if (App.LinkRoutes.All.Count > 1)
        {
            var (up, down) = (Views.IconButton(_theme, "chevron.up", "Move Up", () => { App.LinkRoutes.Move(rule, -1); Again(); }, 24, 10), Views.IconButton(_theme, "chevron.down", "Move Down", () => { App.LinkRoutes.Move(rule, 1); Again(); }, 24, 10));
            (up.IsEnabled, down.IsEnabled) = (at > 0, at < App.LinkRoutes.All.Count - 1);
            (up.Opacity, down.Opacity) = (up.IsEnabled ? 1 : 0.3, down.IsEnabled ? 1 : 0.3);
            buttons.Children.Add(up);
            buttons.Children.Add(down);
        }
        var toggle = new ToggleSwitch { IsOn = rule.Enabled, OnContent = null, OffContent = null, MinWidth = 0 };
        toggle.Toggled += (_, _) => { App.LinkRoutes.Put(rule with { Enabled = toggle.IsOn }); Again(); };
        Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(toggle, what);
        buttons.Children.Add(toggle);
        var isEdited = _editedRoute == rule.Id;
        buttons.Children.Add(Button(isEdited ? "Cancel" : "Edit", () => { _editedRoute = isEdited ? null : rule.Id; Again(); }));
        yield return Row(what, "→ " + (space?.Name ?? "A space that isn’t open") + (rule.Enabled ? "" : " · Paused"), buttons, rule.SourceApp.Length > 0 ? "app.dashed" : "globe");
        if (!isEdited) yield break;
        var draft = rule;
        foreach (var field in RuleFields(() => draft, changed => draft = changed, spaces, null)) yield return field.At(left: 22);
        yield return Row("", null, Views.Row(6,
            Button("Delete", () => { _editedRoute = null; App.LinkRoutes.Remove(rule); Again(); }, danger: true),
            Button("Save", () => { if (draft.IsEmpty) return; _editedRoute = null; App.LinkRoutes.Put(draft); Again(); })));
    }

    /// <summary>A button that says which app, and a menu of them.</summary>
    private PlainButton AppPicker(string now, Action<string> chosen)
    {
        var name = Views.Text("", 12.5, _theme.Ink());
        var button = new PlainButton { Content = Views.Row(7, name, new Icon("chevron.up.chevron.down", 9, _theme.Ink(0.5))).At(12, 0, 10, 1), Height = 28, MaxWidth = 230, CornerRadius = new CornerRadius(14), Rest = _theme.Ink(0.1), Hover = _theme.Ink(0.17), HorizontalAlignment = HorizontalAlignment.Left };
        void Say() { name.Text = now.Length == 0 ? "Any app" : now; Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(button, "From app: " + name.Text); }
        void Choose(string app) { now = app; Say(); chosen(app); }
        Say();
        button.Click += (_, _) =>
        {
            var menu = new Menu(_theme);
            menu.Item("Any app", "app.dashed", () => Choose("")).Line();
            foreach (var (app, isRunning) in _routeApps ?? []) if (isRunning) menu.Item(app, null, () => Choose(app), ticked: app == now);
            menu.Line().Sub("Applications", null, sub => { foreach (var (app, _) in _routeApps ?? []) sub.Item(app, null, () => Choose(app)); }).Line()
                .Item("Choose App…", "folder", async () => { if (await Pickers.Open(this, ".exe") is { } file) Choose(LinkRoutes.NameOf(file)); })
                .Item("Type App Name…", "pencil", async () =>
                {
                    var typed = await _prompts.Ask(new Prompt { Symbol = "app.dashed", Title = "From which app?", Message = "Its name, or part of it, as Task Manager shows it.", Confirm = "Choose", Fields = [new("App name", now)] });
                    if (typed.Confirmed) Choose(typed.Fields[0].Trim());
                });
            menu.Show(button);
        };
        return button;
    }
}

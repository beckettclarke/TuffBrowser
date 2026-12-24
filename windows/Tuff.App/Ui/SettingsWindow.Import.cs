using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Tuff.Model;

namespace Tuff;

/// <summary>Settings → Import.</summary>
public sealed partial class SettingsWindow
{
    private Importer.Outcome? _imported;
    private bool _isImporting;

    private async void Import()
    {
        var place = Views.Column(18);
        _page.Children.Add(place);
        place.Children.Add(Views.Text("Looking for other browsers…", 13, _theme.Ink(0.6)).At(left: 4));
        var sources = await Importer.Sources();
        if (place.Parent is null) return;
        _page.Children.Remove(place);

        var profiles = App.MainBrowser.Profiles;
        var into = App.MainBrowser.CurrentProfile;
        if (_imported is { } outcome)
            Group(null, Row(outcome.Worked ? "Done" : "Nothing was imported", outcome.Text, new Icon(outcome.Worked ? "checkmark.circle" : "exclamationmark.triangle", 18, outcome.Worked ? _theme.Ink(0.8) : _theme.Fixed(Theme.Red))));
        if (sources.Length > 0)
        {
            var source = sources[0];
            var (from, off) = (source.Profiles.FirstOrDefault().Id, new HashSet<string>());
            var rows = Views.Column(18);
            var importing = Button(_isImporting ? "Importing…" : "Import", async () => await Run(host => Importer.Run(source, from ?? "", [.. source.Kinds.Select(k => k.Id).Where(k => !off.Contains(k))], into, host)));
            importing.IsEnabled = !_isImporting;
            Group("From another browser", rows);
            Group(null, Row("Bring it over", "Nothing in the other browser changes, and importing twice doesn’t double anything.", importing));
            Fill();

            void Fill()
            {
                rows.Children.Clear();
                rows.Spacing = 0;
                rows.Children.Add(Pick("Browser", [.. sources.Select(s => s.Name)], Array.IndexOf(sources, source), i => { source = sources[i]; from = source.Profiles.FirstOrDefault().Id; Fill(); }));
                if (source.Profiles.Length > 1)
                    rows.Children.Add(Pick("Its profile", [.. source.Profiles.Select(p => p.Name)], Math.Max(0, Array.FindIndex(source.Profiles, p => p.Id == from)), i => from = source.Profiles[i].Id));
                if (profiles.Count > 1) rows.Children.Add(Pick("Into", [.. profiles.Select(p => p.Name)], profiles.IndexOf(into), i => into = profiles[i]));
                foreach (var kind in source.Kinds)
                {
                    var toggle = new ToggleSwitch { IsOn = !off.Contains(kind.Id), OnContent = null, OffContent = null, MinWidth = 0 };
                    toggle.Toggled += (_, _) => { if (toggle.IsOn) off.Remove(kind.Id); else off.Add(kind.Id); };
                    Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(toggle, kind.Title);
                    rows.Children.Add(Row(kind.Title, null, toggle));
                }
            }
        }
        else Group(null, Row("No other browsers found", "Tuff looks for Chrome, Edge, Firefox, Arc, Zen, Brave, Vivaldi, Opera and others.", new Border()));
        var choose = Button("Choose a File…", async () =>
        {
            if (await Pickers.Open(this, ".zip", ".csv", ".html", ".htm", ".json", ".txt") is { } file) await Run(_ => Importer.RunFile(file, into));
        });
        choose.IsEnabled = !_isImporting;
        Group("From a file", Row("A file another browser exported", "Passwords as CSV, bookmarks as HTML, cookies.txt, or the ZIP Safari makes. Chrome and Edge keep newer passwords locked to themselves: export those from their password settings.", choose));
        var exports = Pick("Export bookmarks", [.. profiles.Select(p => p.Name)], -1, i => _ = ExportBookmarks(profiles[i]), "An HTML file that other browsers can import.");
        Group("To a file", profiles.Count > 1 ? exports : Row("Export bookmarks", "An HTML file that other browsers can import.", Button("Export…", () => _ = ExportBookmarks(profiles[0]))));
    }

    private async Task ExportBookmarks(Profile profile)
    {
        if (await BookmarkActions.Export(this, profile.Id.ToString()) is not { } said) return;
        _imported = new(!said.StartsWith("Couldn’t"), said);
        if (s_open == this && _section == "import") Show("import");
    }

    private async Task Run(Func<PromptHost, Task<Importer.Outcome>> import)
    {
        if (_isImporting) return;
        (_isImporting, _imported) = (true, null);
        if (_section == "import") Show("import");
        try { _imported = await import(_prompts); }
        finally { _isImporting = false; }
        if (s_open == this && _section == "import") Show("import");
    }

    private Grid Pick(string title, string[] options, int now, Action<int> chosen, string? help = null, string? symbol = null)
    {
        var box = new ComboBox { MinWidth = 150, FontSize = 13, CornerRadius = new CornerRadius(8) };
        foreach (var option in options) box.Items.Add(option);
        box.SelectedIndex = now;
        box.SelectionChanged += (_, _) => { if (box.SelectedIndex >= 0 && box.SelectedIndex != now) { now = box.SelectedIndex; chosen(now); } };
        Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(box, title);
        return Row(title, help, box, symbol);
    }
}

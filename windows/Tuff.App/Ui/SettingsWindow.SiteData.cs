using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Tuff.Model;

namespace Tuff;

/// <summary>Settings → Privacy → Website data.</summary>
public sealed partial class SettingsWindow
{
    private void SiteData()
    {
        List<WebsiteData.Site>? sites = null;
        var query = "";
        var rows = Views.Column(0);
        TextBlock? words = null;
        var list = Views.Column(6);
        list.Padding = new Thickness(14, 10, 14, 12);
        list.Visibility = Visibility.Collapsed;
        var count = Row("Cookies and site data", "Counting…", Button("Remove All…", async () =>
        {
            if (!await _prompts.Present(new Prompt { Symbol = "trash", Title = "Remove all website data?", Message = "Every site’s cookies, storage and cached files are removed, in every profile. You’ll be signed out of most sites.", Confirm = "Remove All", Destructive = true })) return;
            await WebsiteData.RemoveAll();
            await Reload();
        }, danger: true));
        words = ((StackPanel)count.Children[0]).Children.OfType<TextBlock>().Last();
        var field = Fields.Box(_theme, "Search sites", 13);
        field.TextChanged += (_, _) => { query = field.Text.Trim(); Fill(); };
        list.Children.Add(Fields.Framed(_theme, field));
        list.Children.Add(rows);
        PlainButton show = null!;
        show = Button("Show Sites…", () =>
        {
            var isOpen = list.Visibility == Visibility.Visible;
            list.Visibility = isOpen ? Visibility.Collapsed : Visibility.Visible;
            show.Content = Views.Text(isOpen ? "Show Sites…" : "Hide", 12.5, _theme.Ink(), bold: true).At(14, 0, 14, 1);
        });
        PlainButton recent = null!;
        recent = Button("Remove…", () =>
        {
            var menu = new Menu(_theme);
            foreach (var (label, since) in WebsiteData.Ranges) menu.Item($"From {label}…", null, () => _ = RemoveSince(label, since));
            menu.Show(recent);
        });
        Group("Website data", count, Row("Remove recent data", "Cookies and site data stored or changed in that time.", recent), Row("Data by site", "See which sites keep data, and remove one site’s.", show), list,
            Row("Cache", "Copies of pages and images that make sites load faster.", Button("Empty Cache…", async () =>
            {
                if (!await _prompts.Present(new Prompt { Symbol = "trash", Title = "Empty the cache?", Message = "Sites may load slower the next time you open them. You stay signed in.", Confirm = "Empty" })) return;
                await WebsiteData.EmptyCache();
                App.ActiveWindow?.Toast("trash", "Cache emptied");
            })));
        _ = Reload();

        async Task RemoveSince(string label, DateTimeOffset since)
        {
            if (!await _prompts.Present(new Prompt { Symbol = "clock.arrow.circlepath", Title = $"Remove data from {label.ToLowerInvariant()}?", Message = "Cookies and site data stored or changed since then are removed in every profile. Sites you used in that time may sign you out.", Confirm = "Remove", Destructive = true })) return;
            await WebsiteData.Remove(since);
            await Reload();
        }

        async Task Reload()
        {
            sites = await WebsiteData.Sites();
            words!.Text = sites.Count == 1 ? "1 website stores data" : $"{sites.Count} websites store data";
            Fill();
        }

        void Fill()
        {
            rows.Children.Clear();
            var shown = (sites ?? []).Where(s => s.Name.Contains(query, StringComparison.OrdinalIgnoreCase)).ToList();
            if (shown.Count == 0) rows.Children.Add(Views.Text(sites is null ? "Looking…" : sites.Count == 0 ? "No website data." : "No sites match.", 12, _theme.Ink(0.5)).At(top: 6, bottom: 6));
            foreach (var site in shown.Take(200))
            {
                var names = Views.Column(1, Views.Text(site.Name, 12.5, _theme.Ink(), bold: true), Views.Text(string.Join(", ", site.Kinds), 11, _theme.Ink(0.5)));
                rows.Children.Add(Views.Columns("26,*,auto", new Icon("globe", 13, _theme.Ink(0.5)) { HorizontalAlignment = HorizontalAlignment.Left }, names, Views.IconButton(_theme, "trash", $"Remove {site.Name}’s data", async () =>
                {
                    if (!await _prompts.Present(new Prompt { Symbol = "trash", Title = $"Remove {site.Name}’s data?", Message = $"Its cookies and site storage are removed in every profile. You may be signed out of {site.Name}.", Confirm = "Remove", Destructive = true })) return;
                    await WebsiteData.Remove(site.Name);
                    await Reload();
                }, 26, 13)).At(top: 3, bottom: 3));
            }
            if (shown.Count > 200) rows.Children.Add(Views.Text($"{shown.Count - 200} more. Search to find them.", 11, _theme.Ink(0.5)));
        }
    }
}

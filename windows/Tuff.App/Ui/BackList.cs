using System.Text.Json.Nodes;
using Microsoft.UI.Xaml;
using Tuff.Model;

namespace Tuff;

/// <summary>Holding Back or Forward (or right-clicking it) lists the pages it goes past.</summary>
public static class BackList
{
    private const int Limit = 15;

    /// <summary>`way` is -1 for Back, 1 for Forward.</summary>
    public static void Add(MainWindow window, PlainButton button, int way)
    {
        var timer = new DispatcherTimer { Interval = TimeSpan.FromMilliseconds(400) };
        timer.Tick += (_, _) => { timer.Stop(); _ = Show(window, button, way); };
        button.AddHandler(UIElement.PointerPressedEvent, new Microsoft.UI.Xaml.Input.PointerEventHandler((_, e) => { if (e.GetCurrentPoint(button).Properties.IsLeftButtonPressed) timer.Start(); }), true);
        foreach (var end in new[] { UIElement.PointerReleasedEvent, UIElement.PointerCanceledEvent, UIElement.PointerCaptureLostEvent, UIElement.PointerExitedEvent })
            button.AddHandler(end, new Microsoft.UI.Xaml.Input.PointerEventHandler((_, _) => timer.Stop()), true);
        button.RightTapped += (_, e) => { e.Handled = true; _ = Show(window, button, way); };
    }

    public static async Task Show(MainWindow window, FrameworkElement at, int way)
    {
        if (window.SelectedPage is not { } page || JsonNode.Parse(await page.Devtools("Page.getNavigationHistory") ?? "null") is not JsonObject history) return;
        var (now, entries) = (history["currentIndex"]!.GetValue<int>(), history["entries"]!.AsArray().OfType<JsonObject>().ToList());
        var listed = way < 0 ? entries.Take(now).Reverse() : entries.Skip(now + 1);
        var menu = new Menu(window);
        foreach (var entry in listed.Take(Limit))
        {
            var (id, url) = (entry["id"]!.GetValue<int>(), entry["url"]?.GetValue<string>() ?? "");
            var title = entry["title"]?.GetValue<string>() is { Length: > 0 } text ? text : Addresses.DisplayHost(url);
            menu.Page(title, url, () => { if (Views.IsCtrlDown) window.Browser.NewTab(url, select: false, opener: page.Tab); else _ = page.Devtools("Page.navigateToHistoryEntry", $$"""{"entryId":{{id}}}"""); });
        }
        if (menu.IsEmpty) return;
        menu.Line().Command("history").Show(at);
    }
}

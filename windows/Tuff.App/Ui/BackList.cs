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
        if (window.SelectedPage is not { } page) return;
        await page.ReadHistory();
        if (window.SelectedPage != page) return;
        var (pages, now) = (page.Tab.History.Pages, page.Tab.History.Index);
        var listed = way < 0 ? Enumerable.Range(0, now).Reverse() : Enumerable.Range(now + 1, Math.Max(0, pages.Count - now - 1));
        var menu = new Menu(window);
        foreach (var index in listed.Take(Limit))
        {
            var (url, title) = (pages[index].Url, pages[index].Title);
            menu.Page(title.Length > 0 ? title : Addresses.DisplayHost(url), url, () =>
            {
                if (Views.IsCtrlDown) window.Browser.NewTab(url, select: false, opener: page.Tab);
                // The page may have moved on by itself while the list was open.
                else if (page.Tab.History.Pages.ElementAtOrDefault(index)?.Url == url) page.GoTo(index);
                else page.Navigate(url);
            });
        }
        if (menu.IsEmpty) return;
        menu.Line().Command("history").Show(at);
    }
}

using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Controls.Primitives;
using Microsoft.UI.Xaml.Markup;
using Microsoft.UI.Xaml.Media;
using Tuff.Model;
using Windows.Foundation;

namespace Tuff;

/// <summary>Tuff's menus, in its own colours. `new Menu(window).Item(…).Line().Show(element)`.</summary>
public sealed class Menu
{
    private readonly MainWindow? _window;
    private readonly Theme _theme;
    private readonly MenuFlyout _flyout;
    private readonly IList<MenuFlyoutItemBase> _items;

    public Menu(MainWindow window) : this(window.Theme) => _window = window;

    /// <summary>For a window that isn't a browser's: without commands.</summary>
    public Menu(Theme theme)
    {
        _theme = theme;
        _flyout = new MenuFlyout { AreOpenCloseAnimationsEnabled = !Motion.IsReduced };
        var style = new Style(typeof(MenuFlyoutPresenter));
        void Set(DependencyProperty property, object value) => style.Setters.Add(new Setter(property, value));
        Set(Control.BackgroundProperty, theme.Panel());
        Set(Control.BorderBrushProperty, theme.Ink(0.14));
        Set(Control.CornerRadiusProperty, new CornerRadius(12));
        Set(Control.PaddingProperty, new Thickness(4));
        Set(FrameworkElement.RequestedThemeProperty, theme.ElementTheme);
        _flyout.MenuFlyoutPresenterStyle = style;
        _items = _flyout.Items;
    }

    private Menu(MainWindow? window, Theme theme, MenuFlyoutSubItem parent) => (_window, _theme, _flyout, _items) = (window, theme, new MenuFlyout(), parent.Items);

    public bool IsEmpty => _items.Count == 0;
    public event Action? Closed;

    /// <summary>Menus are drawn in outlines, also what's filled elsewhere (a space's icon).</summary>
    private static PathIcon? Picture(string? symbol, bool filled = false) =>
        symbol is not null && !filled && IconData.All.TryGetValue(symbol.Replace(".fill", ""), out var outline) ? new PathIcon { Data = (Geometry)XamlBindingHelper.ConvertValue(typeof(Geometry), outline.Path) } :
        symbol is not null && IconData.All.TryGetValue(symbol, out var icon) ? new PathIcon { Data = (Geometry)XamlBindingHelper.ConvertValue(typeof(Geometry), icon.Path) } : null;

    public Menu Item(string title, string? symbol, Action run, string? keys = null, bool enabled = true, bool ticked = false, Rgb? color = null, ImageSource? image = null)
    {
        MenuFlyoutItem item = ticked ? new ToggleMenuFlyoutItem { IsChecked = true } : new MenuFlyoutItem();
        (item.Text, item.IsEnabled, item.FontFamily) = (title, enabled, Views.Font);
        item.Icon = image is null ? Picture(symbol, color is not null) : new ImageIcon { Source = image };
        if (keys is not null) item.KeyboardAcceleratorTextOverride = keys;
        if (color is { } c && item.Icon is { } icon) icon.Foreground = _theme.Fixed(c);
        item.Click += (_, _) => run();
        _items.Add(item);
        return this;
    }

    /// <summary>A tab, by its title and its site's icon.</summary>
    public Menu Tab(Tab tab, Action run, bool ticked = false)
    {
        Item(Short(tab.DisplayTitle), InternalPages.Name(tab.Url) is { } page ? InternalPages.All.FirstOrDefault(p => p.Name == page).Symbol ?? "gearshape" : "globe", run, ticked: ticked);
        if (tab.FaviconUrl is { Length: > 0 } url) _ = Load((MenuFlyoutItem)_items[^1], url);
        return this;
    }

    /// <summary>A page, by its title and its site's icon.</summary>
    public Menu Page(string title, string url, Action run)
    {
        Item(Short(title.Trim() is { Length: > 0 } text ? text : Addresses.DisplayHost(url)), "globe", run);
        if (Favicons.AddressForHost(url) is { } icon) _ = Load((MenuFlyoutItem)_items[^1], icon);
        return this;
    }

    private static async Task Load(MenuFlyoutItem item, string url) { if (await Favicons.Load(url, 32) is { } source) item.Icon = new ImageIcon { Source = source }; }

    public static string Short(string text) => text.Length > 48 ? text[..47].TrimEnd() + "…" : text;

    /// <summary>A command from the table, with the user's keys for it.</summary>
    public Menu Command(string id, string? title = null, bool enabled = true, bool ticked = false)
    {
        var command = Commands.Get(id);
        return Item(title ?? command.Title, command.Symbol, () => _window!.Run(id), App.Shortcuts.Keys(id), enabled, ticked);
    }

    public Menu Line()
    {
        if (_items.Count > 0 && _items[^1] is not MenuFlyoutSeparator) _items.Add(new MenuFlyoutSeparator());
        return this;
    }

    public Menu Sub(string title, string? symbol, Action<Menu> fill)
    {
        var sub = new MenuFlyoutSubItem { Text = title, FontFamily = Views.Font, Icon = Picture(symbol) };
        var menu = new Menu(_window, _theme, sub);
        fill(menu);
        if (!menu.IsEmpty) _items.Add(sub);
        return this;
    }

    public void Show(FrameworkElement at, Point? point = null, FlyoutPlacementMode placement = FlyoutPlacementMode.BottomEdgeAlignedLeft)
    {
        if (_items.Count > 0 && _items[^1] is MenuFlyoutSeparator) _items.RemoveAt(_items.Count - 1);
        _flyout.Closed += (_, _) => Closed?.Invoke();
        if (_window is not null) _window.OpenMenu = _flyout;
        if (point is { } p) _flyout.ShowAt(at, new FlyoutShowOptions { Position = p, Placement = FlyoutPlacementMode.BottomEdgeAlignedLeft });
        else _flyout.ShowAt(at, new FlyoutShowOptions { Placement = placement });
    }

    /// <summary>For debug scripts: what the menu says.</summary>
    public static IEnumerable<string> Titles(IEnumerable<MenuFlyoutItemBase> items) => items.Select(i => i switch
    {
        MenuFlyoutSeparator => "—",
        MenuFlyoutSubItem s => s.Text + " ▸",
        MenuFlyoutItem m => m.Text + (m.KeyboardAcceleratorTextOverride is { Length: > 0 } k ? $" [{k}]" : "") + (m.IsEnabled ? "" : " (off)"),
        _ => "?",
    });
}

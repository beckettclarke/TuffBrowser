using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;

namespace Tuff;

/// <summary>A small card by what was clicked, in windows other than a browser's (`MainWindow.ShowPopover` is those').</summary>
public static class Popover
{
    public static Flyout Make(Theme theme, FrameworkElement content)
    {
        var style = new Style(typeof(FlyoutPresenter));
        void Set(DependencyProperty property, object value) => style.Setters.Add(new Setter(property, value));
        Set(Control.BackgroundProperty, theme.Panel());
        Set(Control.BorderBrushProperty, theme.Ink(0.14));
        Set(Control.CornerRadiusProperty, new CornerRadius(12));
        Set(Control.PaddingProperty, new Thickness(16));
        Set(FrameworkElement.RequestedThemeProperty, theme.ElementTheme);
        Set(FrameworkElement.MinWidthProperty, 0.0);
        return new Flyout { Content = content, FlyoutPresenterStyle = style, AreOpenCloseAnimationsEnabled = !Motion.IsReduced };
    }
}

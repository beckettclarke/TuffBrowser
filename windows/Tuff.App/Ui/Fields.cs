using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;

namespace Tuff;

/// <summary>Text fields with none of Windows' own frame: what's around them draws it.</summary>
public static class Fields
{
    public static TextBox Box(Theme theme, string placeholder, double size, string text = "")
    {
        var box = new TextBox
        {
            PlaceholderText = placeholder, Text = text, FontSize = size, FontFamily = Views.Font, Foreground = theme.Ink(), PlaceholderForeground = theme.Ink(0.4),
            Background = Theme.Clear, BorderThickness = new Thickness(0), Padding = new Thickness(0, 2, 0, 2), MinHeight = 0, MinWidth = 0,
            VerticalAlignment = VerticalAlignment.Center, IsSpellCheckEnabled = false, SelectionHighlightColor = theme.Accent(0.6),
        };
        Bare(box.Resources, "TextControl", theme);
        return box;
    }

    public static PasswordBox Secret(Theme theme, string placeholder, double size, string text = "")
    {
        var box = new PasswordBox
        {
            PlaceholderText = placeholder, Password = text, FontSize = size, FontFamily = Views.Font, Foreground = theme.Ink(), Background = Theme.Clear,
            BorderThickness = new Thickness(0), Padding = new Thickness(0, 2, 0, 2), MinHeight = 0, MinWidth = 0, VerticalAlignment = VerticalAlignment.Center,
        };
        Bare(box.Resources, "TextControl", theme);
        return box;
    }

    private static void Bare(ResourceDictionary resources, string prefix, Theme theme)
    {
        foreach (var state in new[] { "", "PointerOver", "Focused", "Disabled" })
        {
            resources[$"{prefix}Background{state}"] = Theme.Clear;
            resources[$"{prefix}BorderBrush{state}"] = Theme.Clear;
            resources[$"{prefix}Foreground{state}"] = theme.Ink();
            resources[$"{prefix}PlaceholderForeground{state}"] = theme.Ink(0.4);
        }
        resources["TextControlBorderThemeThickness"] = resources["TextControlBorderThemeThicknessFocused"] = new Thickness(0);
    }

    /// <summary>A field in a frame of its own, as cards and settings show them.</summary>
    public static Border Framed(Theme theme, FrameworkElement field, double height = 32) => new()
    {
        Child = field, Height = height, Padding = new Thickness(10, 0, 10, 1), CornerRadius = new CornerRadius(9),
        Background = theme.Ink(0.08), BorderBrush = theme.Ink(0.12), BorderThickness = new Thickness(1),
    };
}

using Microsoft.UI.Input;
using Microsoft.UI.Text;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Hosting;
using Microsoft.UI.Xaml.Input;
using Microsoft.UI.Xaml.Markup;
using Microsoft.UI.Xaml.Media;
using Microsoft.UI.Xaml.Media.Animation;
using Microsoft.UI.Xaml.Media.Imaging;
using Tuff.Model;
using Windows.UI.Text;
using Path = Microsoft.UI.Xaml.Shapes.Path;

namespace Tuff;

/// <summary>One of `IconData`'s shapes, by its SF Symbol name.</summary>
public sealed partial class Icon : Grid
{
    private readonly Path _path = new();
    private readonly Canvas _canvas = new();
    private string _symbol = "";

    public Icon(string symbol, double size, Brush brush)
    {
        Width = Height = size;
        _path.Fill = brush;
        _canvas.Children.Add(_path);
        Children.Add(new Viewbox { Child = _canvas, Stretch = Stretch.Uniform });
        IsHitTestVisible = false;
        VerticalAlignment = VerticalAlignment.Center;
        Symbol = symbol;
    }

    public Brush Brush { get => _path.Fill; set => _path.Fill = value; }

    public string Symbol
    {
        get => _symbol;
        set
        {
            if (_symbol == value) return;
            _symbol = value;
            var (size, path) = IconData.All.TryGetValue(value, out var found) ? found : IconData.All["globe"];
            _canvas.Width = _canvas.Height = size;
            _path.Data = (Geometry)XamlBindingHelper.ConvertValue(typeof(Geometry), path);
        }
    }
}

/// <summary>A button that's only its content, with a plate behind it under the pointer. A real `Button`, so the keyboard and
/// screen readers know it.</summary>
public partial class PlainButton : Button
{
    private static ControlTemplate? s_template;
    private static ControlTemplate Shape => s_template ??= (ControlTemplate)XamlReader.Load("""
        <ControlTemplate xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation" TargetType="Button">
          <Border Background="{TemplateBinding Background}" BorderBrush="{TemplateBinding BorderBrush}" BorderThickness="{TemplateBinding BorderThickness}"
                  CornerRadius="{TemplateBinding CornerRadius}" Padding="{TemplateBinding Padding}">
            <ContentPresenter Content="{TemplateBinding Content}" HorizontalContentAlignment="{TemplateBinding HorizontalContentAlignment}"
                              VerticalContentAlignment="{TemplateBinding VerticalContentAlignment}"/>
          </Border>
        </ControlTemplate>
        """);

    private Brush _rest = Theme.Clear, _hover = Theme.Clear;
    private bool _isOver;

    public PlainButton()
    {
        Template = Shape;
        Padding = new Thickness(0);
        BorderThickness = new Thickness(0);
        MinWidth = MinHeight = 0;
        HorizontalContentAlignment = HorizontalAlignment.Stretch;
        VerticalContentAlignment = VerticalAlignment.Stretch;
        FocusVisualMargin = new Thickness(-1);
        Background = _rest;
    }

    public Brush Rest { get => _rest; set { _rest = value; Paint(); } }
    public Brush Hover { get => _hover; set { _hover = value; Paint(); } }
    public bool IsOver => _isOver;
    public event Action? OverChanged;

    private void Paint() => Background = _isOver && IsEnabled ? _hover : _rest;

    protected override void OnPointerEntered(PointerRoutedEventArgs e) { base.OnPointerEntered(e); SetOver(true); }
    protected override void OnPointerExited(PointerRoutedEventArgs e) { base.OnPointerExited(e); SetOver(false); }
    protected override void OnPointerCanceled(PointerRoutedEventArgs e) { base.OnPointerCanceled(e); SetOver(false); }

    private void SetOver(bool over)
    {
        if (_isOver == over) return;
        _isOver = over;
        Paint();
        OverChanged?.Invoke();
    }
}

public static class Views
{
    public static readonly FontFamily Font = new("Segoe UI Variable Text, Segoe UI");
    public static readonly FontFamily Mono = new("Cascadia Mono, Consolas");

    public static TextBlock Text(string text, double size, Brush brush, bool bold = false, bool wrap = false) => new()
    {
        Text = text, FontSize = size, Foreground = brush, FontFamily = Font,
        FontWeight = bold ? FontWeights.SemiBold : FontWeights.Normal,
        TextWrapping = wrap ? TextWrapping.Wrap : TextWrapping.NoWrap, TextTrimming = TextTrimming.CharacterEllipsis,
        VerticalAlignment = VerticalAlignment.Center,
    };

    /// <summary>A square button with an icon. `help` is its tooltip and its name for screen readers.</summary>
    public static PlainButton IconButton(Theme theme, string symbol, string help, Action action, double size = 28, double icon = 15, double opacity = 0.7)
    {
        var button = new PlainButton
        {
            Width = size, Height = size, CornerRadius = new CornerRadius(size * 0.28), Hover = theme.Ink(0.1),
            Content = new Icon(symbol, icon, theme.Ink(opacity)) { HorizontalAlignment = HorizontalAlignment.Center },
            // Focus stays in the page, as it does with the Mac's toolbar buttons.
            AllowFocusOnInteraction = false,
        };
        button.Click += (_, _) => action();
        Help(button, help);
        return button;
    }

    public static void Help(FrameworkElement element, string help)
    {
        ToolTipService.SetToolTip(element, help);
        AutomationProperties.SetName(element, help);
    }

    /// <summary>The keys of a button's shortcut, in a chip on it.</summary>
    public static Border KeyHint(string keys, Brush text, Brush fill) => new()
    {
        Child = new TextBlock { Text = keys, FontSize = 11, FontWeight = FontWeights.SemiBold, Foreground = text, FontFamily = Font, VerticalAlignment = VerticalAlignment.Center },
        Background = fill, CornerRadius = new CornerRadius(10), Height = 20, Padding = new Thickness(7, 0, 7, 1), VerticalAlignment = VerticalAlignment.Center,
    };

    public static StackPanel Row(double spacing, params UIElement[] children) => Stack(Orientation.Horizontal, spacing, children);
    public static StackPanel Column(double spacing, params UIElement[] children) => Stack(Orientation.Vertical, spacing, children);
    private static StackPanel Stack(Orientation orientation, double spacing, UIElement[] children)
    {
        var panel = new StackPanel { Orientation = orientation, Spacing = spacing };
        foreach (var child in children) panel.Children.Add(child);
        return panel;
    }

    /// <summary>Children in columns: "auto,*,auto".</summary>
    public static Grid Columns(string widths, params FrameworkElement[] children)
    {
        var grid = new Grid();
        foreach (var width in widths.Split(',')) grid.ColumnDefinitions.Add(new ColumnDefinition { Width = Length(width) });
        for (var i = 0; i < children.Length; i++) { Grid.SetColumn(children[i], i); grid.Children.Add(children[i]); }
        return grid;
    }

    public static Grid Rows(string heights, params FrameworkElement[] children)
    {
        var grid = new Grid();
        foreach (var height in heights.Split(',')) grid.RowDefinitions.Add(new RowDefinition { Height = Length(height) });
        for (var i = 0; i < children.Length; i++) { Grid.SetRow(children[i], i); grid.Children.Add(children[i]); }
        return grid;
    }

    private static GridLength Length(string text) => text.Trim() switch
    {
        "auto" => GridLength.Auto,
        "*" => new GridLength(1, GridUnitType.Star),
        var n => new GridLength(double.Parse(n, System.Globalization.CultureInfo.InvariantCulture)),
    };

    public static T At<T>(this T element, double left = 0, double top = 0, double right = 0, double bottom = 0) where T : FrameworkElement
    {
        element.Margin = new Thickness(left, top, right, bottom);
        return element;
    }

    public static bool IsCtrlDown => IsDown(Windows.System.VirtualKey.Control);
    public static bool IsShiftDown => IsDown(Windows.System.VirtualKey.Shift);
    private static bool IsDown(Windows.System.VirtualKey key) =>
        InputKeyboardSource.GetKeyStateForCurrentThread(key).HasFlag(Windows.UI.Core.CoreVirtualKeyStates.Down);

    /// <summary>Fades and slides a view in: the same short ease everywhere.</summary>
    public static void Appear(FrameworkElement element, double fromY = -8, double fromScale = 0.98, int milliseconds = 160)
    {
        if (Motion.IsReduced) return;
        var visual = ElementCompositionPreview.GetElementVisual(element);
        var compositor = visual.Compositor;
        ElementCompositionPreview.SetIsTranslationEnabled(element, true);
        var ease = compositor.CreateCubicBezierEasingFunction(new(0.16f, 1f), new(0.3f, 1f));
        var time = TimeSpan.FromMilliseconds(milliseconds / Motion.Speed);
        var fade = compositor.CreateScalarKeyFrameAnimation();
        fade.InsertKeyFrame(0, 0); fade.InsertKeyFrame(1, 1, ease); fade.Duration = time;
        var move = compositor.CreateVector3KeyFrameAnimation();
        move.InsertKeyFrame(0, new(0, (float)fromY, 0)); move.InsertKeyFrame(1, new(0, 0, 0), ease); move.Duration = time;
        visual.StartAnimation("Opacity", fade);
        visual.StartAnimation("Translation", move);
        if (fromScale != 1)
        {
            void Centre() => visual.CenterPoint = new((float)element.ActualWidth / 2, 0, 0);
            element.SizeChanged += (_, _) => Centre();
            Centre();
            var grow = compositor.CreateVector3KeyFrameAnimation();
            grow.InsertKeyFrame(0, new((float)fromScale, (float)fromScale, 1)); grow.InsertKeyFrame(1, new(1, 1, 1), ease); grow.Duration = time;
            visual.StartAnimation("Scale", grow);
        }
    }
}

/// <summary>Whether and how fast things move (Settings → Animations, and Windows' own setting).</summary>
public static class Motion
{
    private static readonly Windows.UI.ViewManagement.UISettings s_system = new();
    public static bool IsReduced => App.Settings.Current.General.ReduceMotion || !s_system.AnimationsEnabled;
    public static double Speed => App.Settings.Current.General.AnimationSpeed switch { AnimationSpeed.Slow => 0.6, AnimationSpeed.Fast => 1.6, _ => 1 };
}

/// <summary>A site's icon, or a symbol while there's none.</summary>
public sealed partial class SiteIcon : Grid
{
    private readonly Icon _symbol;
    private readonly Image _image = new() { Stretch = Stretch.Uniform };
    private string? _shown;

    public SiteIcon(Theme theme, double size)
    {
        Width = Height = size;
        VerticalAlignment = VerticalAlignment.Center;
        _symbol = new Icon("globe", size, theme.Ink(0.55));
        Children.Add(_symbol);
        Children.Add(_image);
    }

    public void Show(string? iconUrl, string? pageUrl, string fallback = "globe")
    {
        _symbol.Symbol = InternalPages.Name(pageUrl) is { } page ? InternalPages.All.FirstOrDefault(p => p.Name == page).Symbol ?? "gearshape" : fallback;
        if (_shown == iconUrl) return;
        _shown = iconUrl;
        _image.Source = null;
        _symbol.Visibility = Visibility.Visible;
        if (string.IsNullOrEmpty(iconUrl)) return;
        _ = Load(iconUrl);
    }

    private async Task Load(string url)
    {
        var source = await Favicons.Load(url, (int)Math.Ceiling(Width * 2));
        if (_shown != url || source is null) return;
        _image.Source = source;
        _symbol.Visibility = Visibility.Collapsed;
    }
}

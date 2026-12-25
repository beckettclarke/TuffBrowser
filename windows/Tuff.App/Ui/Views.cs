using System.Numerics;
using Microsoft.UI.Composition;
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

    /// <summary>What's added to the width of an outline's lines, which are 1 wide in a square of 20: they're thin on most screens.</summary>
    private const double Extra = 0.5;

    public Icon(string symbol, double size, Brush brush)
    {
        Width = Height = size;
        _path.Fill = _path.Stroke = brush;
        _path.StrokeLineJoin = PenLineJoin.Round;
        _canvas.Children.Add(_path);
        Children.Add(new Viewbox { Child = _canvas, Stretch = Stretch.Uniform });
        IsHitTestVisible = false;
        VerticalAlignment = VerticalAlignment.Center;
        Symbol = symbol;
    }

    public Brush Brush { get => _path.Fill; set => _path.Fill = _path.Stroke = value; }

    public string Symbol
    {
        get => _symbol;
        set
        {
            if (_symbol == value) return;
            _symbol = value;
            var (size, path) = IconData.All.TryGetValue(value, out var found) ? found : IconData.All["globe"];
            _canvas.Width = _canvas.Height = size;
            _path.StrokeThickness = IsFilled(value) ? 0 : Extra;
            _path.Data = Shape(size, path);
        }
    }

    private static bool IsFilled(string symbol) => symbol.Contains(".fill");

    /// <summary>The shape, with a line too short to see in two corners of its square. WinUI cuts a shape off at its bounds, rounded to whole pixels,
    /// which took the right and bottom edges off the icons: with those, the bounds are the square, and the edges well inside.</summary>
    private static Geometry Shape(int size, string path) => (Geometry)XamlBindingHelper.ConvertValue(typeof(Geometry), FormattableString.Invariant($"{path}M0 0h.001M{size} {size}h-.001"));

    /// <summary>The same icon for a menu, whose icons can't have a stroke: an outline is drawn four times, a little apart.</summary>
    public static PathIcon? ForMenu(string symbol)
    {
        if (!IconData.All.TryGetValue(symbol, out var icon)) return null;
        if (IsFilled(symbol)) return new PathIcon { Data = Shape(icon.Size, icon.Path) };
        var group = new GeometryGroup { FillRule = FillRule.Nonzero };
        foreach (var (x, y) in new[] { (-1, -1), (1, -1), (-1, 1), (1, 1) })
        {
            var copy = Shape(icon.Size, icon.Path);
            copy.Transform = new TranslateTransform { X = x * Extra / 2, Y = y * Extra / 2 };
            group.Children.Add(copy);
        }
        return new PathIcon { Data = group };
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

    /// <summary>A picture from a file, as it is now: the file may be written again.</summary>
    public static Image Picture(string file, double size)
    {
        var source = new Microsoft.UI.Xaml.Media.Imaging.BitmapImage();
        try { source.SetSource(new MemoryStream(File.ReadAllBytes(file)).AsRandomAccessStream()); } catch (IOException) { }
        return new Image { Source = source, Width = size, Height = size };
    }

    /// <summary>Tuff's icon, from the biggest picture in the .ico: XAML would take the smallest.</summary>
    public static Image AppIcon(double size)
    {
        var image = new Image { Width = size, Height = size };
        var file = File.ReadAllBytes(Paths.Beside("Tuff.ico"));
        var last = 6 + 16 * (BitConverter.ToUInt16(file, 4) - 1);
        var picture = new MemoryStream(file, BitConverter.ToInt32(file, last + 12), BitConverter.ToInt32(file, last + 8));
        var source = new BitmapImage { DecodePixelWidth = (int)(size * 2) };
        image.Source = source;
        _ = source.SetSourceAsync(picture.AsRandomAccessStream());
        return image;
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

    /// <summary>Cells of one size, so many to a row.</summary>
    public static Grid Cells(int columns, IEnumerable<FrameworkElement> cells, double spacing = 6)
    {
        var grid = new Grid { ColumnSpacing = spacing, RowSpacing = spacing };
        for (var i = 0; i < columns; i++) grid.ColumnDefinitions.Add(new ColumnDefinition());
        var n = 0;
        foreach (var cell in cells)
        {
            if (n % columns == 0) grid.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
            Grid.SetRow(cell, n / columns);
            Grid.SetColumn(cell, n++ % columns);
            grid.Children.Add(cell);
        }
        return grid;
    }

    private static GridLength Length(string text) => text.Trim() switch
    {
        "auto" => GridLength.Auto,
        "*" => new GridLength(1, GridUnitType.Star),
        var n when n.EndsWith('*') => new GridLength(double.Parse(n[..^1], System.Globalization.CultureInfo.InvariantCulture), GridUnitType.Star),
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
    /// <summary>Slides a view from one place beside its own to another, as the Mac's springs do (`response` in seconds), fading if asked.
    /// `done` runs when it's there, or at once without animations.</summary>
    public static void Slide(FrameworkElement element, Vector2 from, Vector2 to, double response = 0.27, double damping = 0.86, (float From, float To)? fade = null, Action? done = null)
    {
        ElementCompositionPreview.SetIsTranslationEnabled(element, true);
        var visual = ElementCompositionPreview.GetElementVisual(element);
        var compositor = visual.Compositor;
        if (IsReduced)
        {
            Put(element, to);
            done?.Invoke();
            return;
        }
        var batch = compositor.CreateScopedBatch(CompositionBatchTypes.Animation);
        var move = compositor.CreateSpringVector3Animation();
        // A spring's period here isn't a whole swing, as `response` is, but a radian of one.
        (move.InitialValue, move.FinalValue, move.DampingRatio, move.Period) = (new(from, 0), new(to, 0), (float)Damped(damping), TimeSpan.FromSeconds(response / (2 * Math.PI) / Speed));
        visual.StartAnimation("Translation", move);
        if (fade is { } f)
        {
            var dim = compositor.CreateScalarKeyFrameAnimation();
            dim.InsertKeyFrame(0, f.From);
            dim.InsertKeyFrame(1, f.To);
            dim.Duration = TimeSpan.FromSeconds(response * 0.8 / Speed);
            visual.StartAnimation("Opacity", dim);
        }
        batch.Completed += (_, _) => done?.Invoke();
        batch.End();
    }

    /// <summary>Puts a view that slid back in its own place.</summary>
    public static void Rest(FrameworkElement element) => Put(element, default);

    /// <summary>By an animation as well, only a very short one: setting the place itself doesn't always win from one that was running.</summary>
    public static void Put(FrameworkElement element, Vector2 at)
    {
        ElementCompositionPreview.SetIsTranslationEnabled(element, true);
        var visual = ElementCompositionPreview.GetElementVisual(element);
        var move = visual.Compositor.CreateVector3KeyFrameAnimation();
        move.InsertKeyFrame(0, new(at, 0));
        move.InsertKeyFrame(1, new(at, 0));
        move.Duration = TimeSpan.FromMilliseconds(1);
        visual.StartAnimation("Translation", move);
    }

    /// <summary>How much a spring holds back, with the user's choice of bounce (Settings → Animations).</summary>
    public static double Damped(double damping) => App.Settings.Current.General.AnimationBounce switch { AnimationBounce.Smooth => 1, AnimationBounce.Bouncy => Math.Max(0.4, damping - 0.24), _ => damping };

    private static readonly Windows.UI.ViewManagement.UISettings s_system = new();
    public static bool IsReduced => App.Settings.Current.General.ReduceMotion || !s_system.AnimationsEnabled;
    public static double Speed => App.Settings.Current.General.AnimationSpeed switch { AnimationSpeed.Relaxed => 1 / 1.4, AnimationSpeed.Snappy => 1 / 0.7, _ => 1 };
}

/// <summary>A number that moves to where it's sent like the Mac's springs, for what's drawn again at each step.</summary>
public sealed class Spring(double response, double damping, Action<double> changed)
{
    private double _target, _speed;
    private long _last;
    private bool _isMoving;
    public double Value { get; private set; }

    public void Jump(double to)
    {
        Stop();
        (Value, _target, _speed) = (to, to, 0);
    }

    public void Go(double to)
    {
        if (_target == to) return;
        if (Motion.IsReduced) { Jump(to); changed(to); return; }
        _target = to;
        if (_isMoving) return;
        _isMoving = true;
        _last = System.Diagnostics.Stopwatch.GetTimestamp();
        CompositionTarget.Rendering += Step;
    }

    private void Stop()
    {
        if (_isMoving) CompositionTarget.Rendering -= Step;
        _isMoving = false;
    }

    private void Step(object? sender, object e)
    {
        var now = System.Diagnostics.Stopwatch.GetTimestamp();
        var time = Math.Min(0.05, System.Diagnostics.Stopwatch.GetElapsedTime(_last, now).TotalSeconds) * Motion.Speed;
        _last = now;
        var (pull, hold) = (2 * Math.PI / response, Motion.Damped(damping));
        for (; time > 0; time -= 0.001)
        {
            _speed += (pull * pull * (_target - Value) - 2 * hold * pull * _speed) * Math.Min(time, 0.001);
            Value += _speed * Math.Min(time, 0.001);
        }
        if (Math.Abs(_target - Value) < 0.002 && Math.Abs(_speed) < 0.02) { Stop(); (Value, _speed) = (_target, 0); }
        changed(Value);
    }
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
        _symbol.Symbol = InternalPages.Name(pageUrl) is { } page ? InternalPages.All.FirstOrDefault(p => p.Name == page).Symbol ?? "gearshape" : Viewer.Symbol(pageUrl) ?? fallback;
        if (_shown == iconUrl) return;
        _shown = iconUrl;
        _image.Source = null;
        _symbol.Visibility = Visibility.Visible;
        if (string.IsNullOrEmpty(iconUrl)) return;
        _ = Load(iconUrl);
    }

    /// <summary>A picture that's already here.</summary>
    public void Show(ImageSource picture)
    {
        if (_image.Source == picture) return;
        (_shown, _image.Source, _symbol.Visibility) = ("", picture, Visibility.Collapsed);
    }

    private async Task Load(string url)
    {
        var source = await Favicons.Load(url, (int)Math.Ceiling(Width * 2));
        if (_shown != url || source is null) return;
        _image.Source = source;
        _symbol.Visibility = Visibility.Collapsed;
    }
}

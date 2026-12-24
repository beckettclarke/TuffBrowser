using Microsoft.UI;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Markup;
using Microsoft.UI.Xaml.Media;
using Microsoft.UI.Xaml.Media.Animation;
using Tuff.Model;
using Windows.Foundation;
using Windows.UI;
using Path = Microsoft.UI.Xaml.Shapes.Path;
using Rectangle = Microsoft.UI.Xaml.Shapes.Rectangle;

namespace Tuff;

/// <summary>Tuff's mark: the Mac's `TuffLogoShape`.</summary>
public static class Logo
{
    public const double Width = 175, Height = 158;
    private const string Shape = "M174.69,41.6091 C175.073,42.8919 174.113,44.1818 172.774,44.1818 L113.122,44.1818 C112.394,44.1818 111.725,44.5766 111.372,45.2128 L49.4915,156.938 C48.6347,158.485 46.3393,158.24 45.8275,156.548 L29.4942,102.522 C29.3373,102.003 29.3978,101.443 29.6617,100.969 L59.6587,47.1556 C60.4018,45.8225 59.438,44.1818 57.9118,44.1818 L13.7204,44.1818 C12.8315,44.1818 12.0492,43.5952 11.8003,42.7418 L0.0806519,2.56 C-0.292681,1.28 0.667318,0 2.00065,0 L160.765,0 C161.649,0 162.428,0.580327 162.681,1.42729 Z";
    /// <summary>Once round its edge.</summary>
    public const double Around = 612;

    public static Path Path() => new() { Data = (Geometry)XamlBindingHelper.ConvertValue(typeof(Geometry), Shape) };

    /// <summary>The faded mark of an empty tab.</summary>
    public static Viewbox Faded(Theme theme, double width = 120)
    {
        var path = Path();
        path.Fill = theme.Ink(0.07);
        return Sized(width, path);
    }

    public static Viewbox Sized(double width, params UIElement[] parts)
    {
        var canvas = new Canvas { Width = Width, Height = Height };
        foreach (var part in parts) canvas.Children.Add(part);
        return new Viewbox { Child = canvas, Width = width, HorizontalAlignment = HorizontalAlignment.Center, VerticalAlignment = VerticalAlignment.Center };
    }
}

/// <summary>What a page's card shows before the page has drawn anything: a colour, the window showing through, or Tuff's mark
/// moving. The Mac's LoadingBackdropView and shared/TuffKit/Web/LoadingBackdrop.swift.</summary>
public sealed partial class LoadingBackdropView : Grid
{
    private readonly bool _preview;
    private TranslateTransform? _level;
    private readonly List<Storyboard> _running = [];

    public LoadingBackdropView(Theme theme, LoadingBackdrop backdrop, string colorHex, double logoWidth = 120, bool preview = false)
    {
        _preview = preview;
        IsHitTestVisible = false;
        Background = backdrop switch
        {
            LoadingBackdrop.Color => theme.Fixed(Rgb.Parse(colorHex)),
            LoadingBackdrop.Blank => theme.Page,
            _ => theme.Ink(0.05),
        };
        var (accent, moves) = (theme.Accent().Color, !Motion.IsReduced);
        Color Tinted(double alpha) => Color.FromArgb((byte)(alpha * 255), accent.R, accent.G, accent.B);
        // Drawn for a mark 120 wide, and no thinner than a hairline on a smaller one.
        double Scaled(double value) => Math.Max(value * logoWidth / 120, Math.Min(value, 0.75)) * Logo.Width / logoWidth;
        switch (backdrop)
        {
            case LoadingBackdrop.LogoGlow:
                var edge = Logo.Path();
                (edge.Stroke, edge.StrokeThickness, edge.StrokeLineJoin) = (theme.Ink(0.16), Scaled(1.5), PenLineJoin.Round);
                List<UIElement> parts = [edge];
                foreach (var (width, alpha) in new[] { (9.0, 0.16), (5.0, 0.3), (2.0, 1.0) })
                {
                    var light = Logo.Path();
                    var thick = Scaled(width);
                    (light.Stroke, light.StrokeThickness, light.StrokeLineJoin, light.StrokeDashCap) = (new SolidColorBrush(Tinted(alpha)), thick, PenLineJoin.Round, PenLineCap.Round);
                    light.StrokeDashArray = [Logo.Around * 0.2 / thick, Logo.Around * 0.8 / thick];
                    if (moves) Run(light, "StrokeDashOffset", 0, -Logo.Around / thick, 2.2);
                    parts.Add(light);
                }
                Children.Add(Logo.Sized(logoWidth, [.. parts]));
                break;
            case LoadingBackdrop.LogoShimmer:
                var mark = Logo.Path();
                var slide = new TranslateTransform { X = moves ? -0.85 : 0 };
                var stops = new GradientStopCollection();
                foreach (var (at, alpha) in new[] { (-0.05, 0.14), (0.5, 0.55), (1.05, 0.14) }) stops.Add(new GradientStop { Offset = at, Color = Tinted(alpha) });
                mark.Fill = new LinearGradientBrush { StartPoint = new(0, 0.35), EndPoint = new(1, 0.65), GradientStops = stops, RelativeTransform = slide };
                if (moves) Run(slide, "X", -0.85, 0.85, 1.6, new CubicEase { EasingMode = EasingMode.EaseInOut });
                Children.Add(Logo.Sized(logoWidth, mark));
                break;
            case LoadingBackdrop.LogoFill:
                var (empty, full) = (Logo.Path(), Logo.Path());
                empty.Fill = theme.Ink(0.08);
                var colours = new GradientStopCollection { new GradientStop { Offset = 0, Color = Tinted(0.55) }, new GradientStop { Offset = 1, Color = Tinted(1) } };
                full.Fill = new LinearGradientBrush { StartPoint = new(0, 0), EndPoint = new(0, 1), GradientStops = colours };
                _level = new TranslateTransform { Y = Logo.Height * 0.94 };
                full.Clip = new RectangleGeometry { Rect = new Rect(0, 0, Logo.Width, Logo.Height), Transform = _level };
                if (preview && !moves) _level.Y = Logo.Height * 0.4;
                else if (preview)
                {
                    var rise = new DoubleAnimationUsingKeyFrames { EnableDependentAnimation = true, RepeatBehavior = RepeatBehavior.Forever };
                    foreach (var (at, level) in new[] { (0.0, 0.94), (0.6, 0.62), (1.35, 0.4), (1.95, 0.12), (2.4, 0), (3, 0) })
                        rise.KeyFrames.Add(new LinearDoubleKeyFrame { KeyTime = TimeSpan.FromSeconds(at), Value = level * Logo.Height });
                    Begin(rise, _level, "Y");
                }
                Children.Add(Logo.Sized(logoWidth, empty, full));
                break;
            case LoadingBackdrop.LogoBreathe:
                var breathing = Logo.Path();
                (breathing.Fill, breathing.Opacity) = (theme.Ink(), 0.07);
                var grow = new ScaleTransform { CenterX = Logo.Width / 2, CenterY = Logo.Height / 2 };
                breathing.RenderTransform = grow;
                if (moves)
                {
                    Run(breathing, "Opacity", 0.07, 0.2, 0.9, new SineEase { EasingMode = EasingMode.EaseInOut }, back: true);
                    Run(grow, "ScaleX", 0.97, 1, 0.9, new SineEase { EasingMode = EasingMode.EaseInOut }, back: true);
                    Run(grow, "ScaleY", 0.97, 1, 0.9, new SineEase { EasingMode = EasingMode.EaseInOut }, back: true);
                }
                Children.Add(Logo.Sized(logoWidth, breathing));
                break;
        }
    }

    private void Run(DependencyObject target, string property, double from, double to, double seconds, EasingFunctionBase? ease = null, bool back = false) =>
        Begin(new DoubleAnimation { From = from, To = to, Duration = TimeSpan.FromSeconds(seconds), RepeatBehavior = RepeatBehavior.Forever, AutoReverse = back, EasingFunction = ease, EnableDependentAnimation = true }, target, property);

    private void Begin(Timeline animation, DependencyObject target, string property)
    {
        Storyboard.SetTarget(animation, target);
        Storyboard.SetTargetProperty(animation, property);
        var board = new Storyboard { Children = { animation } };
        _running.Add(board);
        board.Begin();
    }

    /// <summary>How far the page has loaded, for the mark that fills.</summary>
    public void Progress(double to)
    {
        if (_level is null || _preview) return;
        var level = (1 - Math.Clamp(to, 0.06, 1)) * Logo.Height;
        if (Motion.IsReduced) { _level.Y = level; return; }
        Begin(new DoubleAnimation { To = level, Duration = TimeSpan.FromSeconds(0.35), EasingFunction = new CubicEase(), EnableDependentAnimation = true }, _level, "Y");
    }

    /// <summary>Fades away as the page shows, and stops: nothing may go on drawing for a page that's there.</summary>
    public void Leave(Action done)
    {
        void End() { foreach (var board in _running) board.Stop(); _running.Clear(); done(); }
        if (Motion.IsReduced) { End(); return; }
        var fade = new DoubleAnimation { To = 0, Duration = TimeSpan.FromSeconds(0.25 / Motion.Speed), EasingFunction = new CubicEase() };
        fade.Completed += (_, _) => End();
        Begin(fade, this, "Opacity");
    }
}

/// <summary>How a page that's already there shows it's loading: a line across its top, or light running round its edge
/// (Settings → Animations). The Mac's PageLoadIndicator.</summary>
public sealed partial class LoadingIndicatorView : Grid
{
    private readonly Theme _theme;
    private readonly LoadingIndicator _style;
    private readonly double _radius;
    private readonly bool _preview;
    private readonly ScaleTransform _bar = new() { ScaleX = 0.04 };
    private readonly List<Storyboard> _running = [];
    private Storyboard? _growing;

    public LoadingIndicatorView(Theme theme, LoadingIndicator style, double radius, bool preview = false)
    {
        (_theme, _style, _radius, _preview) = (theme, style, radius, preview);
        IsHitTestVisible = false;
        if (style == LoadingIndicator.Bar) MakeBar();
        // The edge's length has to be known first.
        else if (style == LoadingIndicator.Edge) SizeChanged += (_, _) => MakeEdge();
    }

    private const double Thick = 2.5;

    private void MakeBar()
    {
        VerticalAlignment = _preview ? VerticalAlignment.Stretch : VerticalAlignment.Top;
        var line = new Grid { Height = Thick * 2.4, VerticalAlignment = VerticalAlignment.Top, RenderTransform = _bar };
        line.Children.Add(new Border { Background = _theme.Accent(0.25), CornerRadius = new CornerRadius(0, Thick, Thick, 0) });
        line.Children.Add(new Border { Background = _theme.Accent(), CornerRadius = new CornerRadius(0, Thick / 2, Thick / 2, 0), Height = Thick, VerticalAlignment = VerticalAlignment.Top });
        Children.Add(line);
        if (!_preview) return;
        if (Motion.IsReduced) { _bar.ScaleX = 0.6; return; }
        Begin(Frames((0, 0.05), (0.52, 0.35), (1.3, 0.6), (1.82, 1), (2.4, 1), (2.6, 0.05)), _bar, "ScaleX");
        Begin(Frames((0, 1), (1.87, 1), (2.34, 0), (2.6, 0)), line, "Opacity");
    }

    private static DoubleAnimationUsingKeyFrames Frames(params (double At, double Value)[] frames)
    {
        var animation = new DoubleAnimationUsingKeyFrames { RepeatBehavior = RepeatBehavior.Forever, EnableDependentAnimation = true };
        foreach (var (at, value) in frames) animation.KeyFrames.Add(new LinearDoubleKeyFrame { KeyTime = TimeSpan.FromSeconds(at / Motion.Speed), Value = value });
        return animation;
    }

    private void MakeEdge()
    {
        Stop();
        Children.Clear();
        if (ActualWidth < 4 || ActualHeight < 4) return;
        var around = 2 * (ActualWidth + ActualHeight);
        foreach (var (width, alpha) in new[] { (7.0, 0.22), (2.0, 1.0) })
        {
            var still = Motion.IsReduced;
            var line = new Rectangle { StrokeThickness = width, Stroke = _theme.Accent(still ? alpha / 2 : alpha), RadiusX = _radius, RadiusY = _radius, StrokeDashCap = PenLineCap.Round };
            Children.Add(line);
            if (still) continue;
            line.StrokeDashArray = [around * 0.22 / width, around * 0.78 / width];
            Begin(new DoubleAnimation { From = 0, To = -around / width, Duration = TimeSpan.FromSeconds(1.8 / Motion.Speed), RepeatBehavior = RepeatBehavior.Forever, EnableDependentAnimation = true }, line, "StrokeDashOffset");
        }
    }

    private Storyboard Begin(Timeline animation, DependencyObject target, string property)
    {
        Storyboard.SetTarget(animation, target);
        Storyboard.SetTargetProperty(animation, property);
        var board = new Storyboard { Children = { animation } };
        _running.Add(board);
        board.Begin();
        return board;
    }

    private void Stop()
    {
        foreach (var board in _running) board.Stop();
        _running.Clear();
    }

    /// <summary>The bar goes there quickly and then on, ever slower: WebView2 only says when a load passes a few points.</summary>
    public void Progress(double to)
    {
        if (_style != LoadingIndicator.Bar || _preview) return;
        if (Motion.IsReduced) { _bar.ScaleX = to; return; }
        // Held where it is, or stopping the last animation would put it back at the start.
        var now = _bar.ScaleX;
        if (_growing is { } growing) { growing.Stop(); _running.Remove(growing); }
        _bar.ScaleX = now;
        var animation = new DoubleAnimationUsingKeyFrames { EnableDependentAnimation = true };
        animation.KeyFrames.Add(new EasingDoubleKeyFrame { KeyTime = TimeSpan.FromSeconds(0.3 / Motion.Speed), Value = to, EasingFunction = new CubicEase() });
        if (to < 1) animation.KeyFrames.Add(new EasingDoubleKeyFrame { KeyTime = TimeSpan.FromSeconds(8), Value = to + (1 - to) * 0.55, EasingFunction = new CubicEase() });
        _growing = Begin(animation, _bar, "ScaleX");
    }

    /// <summary>Finishes the bar, then fades.</summary>
    public void Leave(Action done)
    {
        void End() { Stop(); done(); }
        if (Motion.IsReduced) { End(); return; }
        Progress(1);
        var fade = new DoubleAnimation { To = 0, BeginTime = TimeSpan.FromSeconds(_style == LoadingIndicator.Bar ? 0.25 / Motion.Speed : 0), Duration = TimeSpan.FromSeconds(0.3 / Motion.Speed) };
        fade.Completed += (_, _) => End();
        Begin(fade, this, "Opacity");
    }
}

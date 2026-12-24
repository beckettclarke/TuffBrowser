using System.Numerics;
using Microsoft.UI.Composition;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Hosting;
using Microsoft.UI.Xaml.Media;
using Microsoft.UI.Xaml.Media.Animation;
using Microsoft.UI.Xaml.Media.Imaging;
using Tuff.Model;

namespace Tuff;

/// <summary>The card at the bottom of the sidebar with what's playing in another tab: a click goes to the tab, and pointing at it shows play and
/// pause, previous and next, and mute. The Mac's Sidebar/MediaMiniPlayer.swift, with its settings in Settings → Mods → Media Player.</summary>
public sealed partial class MediaCard : Grid
{
    private const double ControlsHeight = 34;
    private readonly MainWindow _window;
    private readonly Theme _theme;
    private readonly NowPlaying _playing = new();
    private readonly Image _cover = new() { Stretch = Stretch.UniformToFill };
    private readonly Border _plate = new(), _colors = new() { IsHitTestVisible = false };
    private readonly SiteIcon _site, _alone;
    private readonly Grid _artwork;
    private readonly TextBlock _title, _subtitle, _elapsed, _left;
    private readonly PlainButton _open, _mute, _dismiss, _previous, _play, _next;
    private readonly StackPanel _corner;
    private readonly Grid _bars, _controls;
    private readonly Border _line, _done;
    private readonly DispatcherTimer _forget = new() { Interval = TimeSpan.FromMinutes(10) };
    private readonly Dictionary<Tab, DateTime> _started = [];
    private Tab? _shown, _paused;
    private CoverColors? _drawn;
    private bool _isOver, _areBouncing;

    /// <summary>Its height with what's around it, or 0: the list leaves that free under a glass card.</summary>
    public event Action? Resized;

    public MediaCard(MainWindow window)
    {
        (_window, _theme) = (window, window.Theme);
        (Visibility, CornerRadius, BorderThickness, VerticalAlignment, Margin) = (Visibility.Collapsed, new CornerRadius(10), new Thickness(0.5), VerticalAlignment.Bottom, new Thickness(2, 0, 2, 6));

        _cover.Width = _cover.Height = 34;
        _site = new SiteIcon(_theme, 14) { HorizontalAlignment = HorizontalAlignment.Right, VerticalAlignment = VerticalAlignment.Bottom, Margin = new Thickness(0, 0, -3, -3) };
        _alone = new SiteIcon(_theme, 16);
        _artwork = new Grid { Width = 34, Height = 34, Children = { new Border { CornerRadius = new CornerRadius(6), Background = _theme.Ink(0.1), Child = new Icon("music.note", 15, _theme.Ink(0.4)) { HorizontalAlignment = HorizontalAlignment.Center } }, new Border { CornerRadius = new CornerRadius(6), Child = _cover }, _site } };
        _title = Views.Text("", 12.5, _theme.Ink(0.92));
        _subtitle = Views.Text("", 11, _theme.Ink(0.5));
        var words = Views.Column(1, _title, _subtitle);
        words.VerticalAlignment = VerticalAlignment.Center;
        _open = new PlainButton { Content = Views.Columns("auto,*", new Grid { Children = { _artwork, _alone } }, words.At(left: 8)), Height = 34, HorizontalAlignment = HorizontalAlignment.Stretch, AllowFocusOnInteraction = false };
        _open.Click += (_, _) => { if (_shown is { } tab) _window.Browser.Select(tab); };

        _mute = Views.IconButton(_theme, "speaker.wave.2.fill", "Mute", () => { if (_shown is { Page: Page page } tab) { page.SetMuted(!tab.IsMuted); Draw(); } }, 24, 13);
        _dismiss = Views.IconButton(_theme, "xmark", "Dismiss", () => { _paused = null; Refresh(); }, 24, 11);
        _corner = Views.Row(0, _mute, _dismiss);
        _corner.HorizontalAlignment = HorizontalAlignment.Right;
        _bars = new Grid { Width = 12, Height = 12, HorizontalAlignment = HorizontalAlignment.Right, Margin = new Thickness(0, 0, 6, 0), IsHitTestVisible = false };
        foreach (var side in new[] { HorizontalAlignment.Left, HorizontalAlignment.Center, HorizontalAlignment.Right })
            _bars.Children.Add(new Border { Width = 2.5, Height = 12, CornerRadius = new CornerRadius(1), HorizontalAlignment = side });
        var top = Views.Columns("*,auto", _open, new Grid { Children = { _bars, _corner } }.At(left: 6));

        _elapsed = Views.Text("", 10.5, _theme.Ink(0.5));
        _left = Views.Text("", 10.5, _theme.Ink(0.5));
        _left.HorizontalAlignment = HorizontalAlignment.Right;
        _previous = Views.IconButton(_theme, "backward.fill", "Previous", () => { if (_playing.Previous is { } control) _ = _playing.Press(control); }, 26, 14);
        _play = Views.IconButton(_theme, "pause.fill", "Pause", Toggle, 30, 17);
        _next = Views.IconButton(_theme, "forward.fill", "Next", () => { if (_playing.Next is { } control) _ = _playing.Press(control); }, 26, 14);
        _controls = Views.Columns("*,auto,*", _elapsed, Views.Row(6, _previous, _play, _next), _left);
        _controls.Height = 0;
        _controls.Opacity = 0;

        _done = new Border { Background = _theme.Ink(0.75), HorizontalAlignment = HorizontalAlignment.Left };
        _line = new Border { Height = 3, Background = _theme.Ink(0.14), VerticalAlignment = VerticalAlignment.Bottom, Child = _done, IsHitTestVisible = false };
        _line.SizeChanged += (_, _) => DrawLine();

        var inside = new StackPanel { Children = { top, _controls }, Padding = new Thickness(10, 8, 10, 11) };
        Children.Add(_plate);
        Children.Add(_colors);
        Children.Add(inside);
        Children.Add(_line);

        PointerEntered += (_, _) => Over(true);
        PointerExited += (_, _) => Over(false);
        _playing.Changed += Refresh;
        _forget.Tick += (_, _) => { _forget.Stop(); if (_paused is { IsPlaying: false }) { _paused = null; Refresh(); } };
        SizeChanged += (_, _) => Resized?.Invoke();
        window.Closed += (_, _) => { _playing.Follow(null); _forget.Stop(); };
    }

    /// <summary>For the debug script.</summary>
    public void Try(string what)
    {
        switch (what)
        {
            case "over" or "out": Over(what == "over"); break;
            case "play": Toggle(); break;
            case "next": _ = _playing.Press(_playing.Next!); break;
            case "previous": _ = _playing.Press(_playing.Previous!); break;
            case "dismiss": _paused = null; Refresh(); break;
            case "open": _window.Browser.Select(_shown!); break;
        }
        Log.Write($"Media: {what}, {_title.Text} / {_subtitle.Text}, {_elapsed.Text} {_left.Text}, {Visibility}");
    }

    private static ModSettings Mods => App.Settings.Current.Mods;

    /// <summary>A tab began or stopped playing. One that stops stays on the card for a while, unless it only played a moment.</summary>
    public void PlaybackChanged(Tab tab)
    {
        if (tab.IsPlaying)
        {
            _started[tab] = DateTime.UtcNow;
            if (_paused == tab) _forget.Stop();
        }
        else if (_started.Remove(tab, out var since) && tab.IsAwake && (_paused == tab || DateTime.UtcNow - since > TimeSpan.FromSeconds(5)))
        {
            _paused = tab;
            _forget.Stop();
            _forget.Start();
        }
        Refresh();
    }

    /// <summary>A tab in the background that plays, else the one in front if it does, else the one paused last.</summary>
    private Tab? Candidate()
    {
        if (!Mods.MediaPlayer) return null;
        var (browser, front) = (_window.Browser, _window.Browser.SelectedTab);
        if (_started.Count == 0 && _paused is null) return null;
        var tabs = browser.AllTabs.ToHashSet();
        foreach (var gone in _started.Keys.Where(t => !tabs.Contains(t) || !t.IsPlaying).ToList()) _started.Remove(gone);
        if (_started.Keys.Where(t => t != front).OrderByDescending(t => _started[t]).FirstOrDefault() is { } behind) return behind;
        if (Mods.MediaPlayerOnItsTab && front?.IsPlaying == true) return front;
        return _paused is { IsAwake: true } paused && tabs.Contains(paused) && (Mods.MediaPlayerOnItsTab || paused != front) ? paused : null;
    }

    public void Refresh()
    {
        var tab = Candidate();
        if (_playing.Tab != tab) _playing.Follow(tab);
        // For the tab in front, only when it's music, not a video.
        var shown = tab is not null && (tab != _window.Browser.SelectedTab || _playing.IsMusic) ? tab : null;
        var appears = shown is not null && Visibility == Visibility.Collapsed;
        _shown = shown;
        Visibility = shown is null ? Visibility.Collapsed : Visibility.Visible;
        if (shown is null) { Bounce(false); Resized?.Invoke(); return; }
        Draw();
        if (appears) Views.Appear(this, fromY: 20, fromScale: 1);
    }

    private void Draw()
    {
        if (_shown is not { } tab) return;
        var info = _playing.Info;
        (_title.Text, _subtitle.Text) = info is null ? (tab.DisplayTitle, tab.Url is { } url ? Addresses.DisplayHost(url) : "Playing") : (info.Title, info.Subtitle ?? "");
        _subtitle.Visibility = _subtitle.Text.Length > 0 ? Visibility.Visible : Visibility.Collapsed;
        (_artwork.Visibility, _alone.Visibility) = info is null ? (Visibility.Collapsed, Visibility.Visible) : (Visibility.Visible, Visibility.Collapsed);
        _cover.Source = _playing.Cover;
        (info is null ? _alone : _site).Show(tab.FaviconUrl, tab.Url);
        Views.Help(_open, $"Switch to {tab.DisplayTitle}");

        ((Icon)_mute.Content).Symbol = tab.IsMuted ? "speaker.slash.fill" : "speaker.wave.2.fill";
        Views.Help(_mute, tab.IsMuted ? "Unmute" : "Mute");
        ((Icon)_play.Content).Symbol = tab.IsPlaying ? "pause.fill" : "play.fill";
        Views.Help(_play, tab.IsPlaying ? "Pause" : "Play");
        Set(_previous, _playing.Previous, "backward.fill", "Previous", "gobackward.10", "Back 10 Seconds");
        Set(_next, _playing.Next, "forward.fill", "Next", "goforward.10", "Forward 10 Seconds");
        _dismiss.Visibility = tab.IsPlaying ? Visibility.Collapsed : Visibility.Visible;
        // What can be pressed shows when pointed at, where the bars are: the title keeps its width.
        ((FrameworkElement)_corner.Parent).Width = tab.IsPlaying ? 24 : 48;
        (_corner.Opacity, _corner.IsHitTestVisible) = (_isOver ? 1 : 0, _isOver);
        _bars.Visibility = !_isOver && Mods.MediaPlayerVisualizer ? Visibility.Visible : Visibility.Collapsed;
        Bounce(tab.IsPlaying && !tab.IsMuted && _bars.Visibility == Visibility.Visible);

        (_elapsed.Text, _left.Text) = _playing.Progress is { } at ? (Time(at.Elapsed), "-" + Time(Math.Max(0, at.Duration - at.Elapsed))) : ("", "");
        _line.Visibility = Mods.MediaPlayerProgress && _playing.Progress is not null ? Visibility.Visible : Visibility.Collapsed;
        DrawLine();

        var isGlass = Mods.MediaPlayerGlass;
        _plate.Background = isGlass ? new AcrylicBrush { TintColor = _theme.Panel().Color, TintOpacity = _isOver ? 0.45 : 0.35, FallbackColor = _theme.Panel().Color } : _theme.Ink(_isOver ? 0.12 : 0.08);
        var colors = Mods.MediaPlayerTint ? _playing.Colors : null;
        BorderBrush = colors is { } own ? _theme.Fixed(own.Leading, tab.IsPlaying ? 0.35 : 0.12) : _theme.Accent(tab.IsPlaying ? 0.35 : 0.12);
        _colors.Opacity = colors is null ? 0 : _isOver ? 0.42 : 0.34;
        if (colors is not null && colors != _drawn) { _drawn = colors; _colors.Background = new ImageBrush { ImageSource = Blend(colors.Grid), Stretch = Stretch.Fill }; }

        void Set(PlainButton button, NowPlaying.Control? control, string symbol, string help, string skip, string skips)
        {
            var isTrack = control?.Action is "previoustrack" or "nexttrack";
            ((Icon)button.Content).Symbol = isTrack ? symbol : skip;
            Views.Help(button, isTrack ? help : skips);
            (button.IsEnabled, button.Opacity) = (control is not null, control is null ? 0.35 : 1);
        }
    }

    private void DrawLine() => _done.Width = _playing.Progress is { } at ? _line.ActualWidth * at.Elapsed / at.Duration : 0;

    private static string Time(double seconds)
    {
        var time = TimeSpan.FromSeconds(Math.Floor(seconds));
        return time.TotalHours >= 1 ? $"{(int)time.TotalHours}:{time.Minutes:00}:{time.Seconds:00}" : $"{time.Minutes}:{time.Seconds:00}";
    }

    private void Toggle()
    {
        if (_shown is not { } tab) return;
        if (tab.IsPlaying) _paused = tab;
        _ = _playing.SetPlaying(!tab.IsPlaying);
    }

    /// <summary>Pointed at, it grows by its buttons.</summary>
    private void Over(bool isOver)
    {
        if (_isOver == isOver) return;
        _isOver = isOver;
        Draw();
        var (height, fade) = (isOver ? ControlsHeight : 0, isOver ? 1.0 : 0);
        if (Motion.IsReduced) { (_controls.Height, _controls.Opacity) = (height, fade); return; }
        var grow = new DoubleAnimation { To = height, Duration = TimeSpan.FromSeconds(0.2 / Motion.Speed), EnableDependentAnimation = true, EasingFunction = new CubicEase { EasingMode = EasingMode.EaseOut } };
        var show = new DoubleAnimation { To = fade, Duration = TimeSpan.FromSeconds(0.16 / Motion.Speed) };
        Storyboard.SetTarget(grow, _controls);
        Storyboard.SetTargetProperty(grow, "Height");
        Storyboard.SetTarget(show, _controls);
        Storyboard.SetTargetProperty(show, "Opacity");
        new Storyboard { Children = { grow, show } }.Begin();
    }

    // Each bar's own period and lowest point, so they never line up.
    private static readonly (double Period, float Low, float Still)[] s_rhythm = [(0.52, 0.3f, 0.35f), (0.38, 0.22f, 0.6f), (0.6, 0.35f, 0.45f)];

    /// <summary>Not the real sound, which isn't Tuff's to listen to. The compositor moves them, so nothing is drawn again meanwhile.</summary>
    private void Bounce(bool on)
    {
        on &= !Motion.IsReduced;
        for (var i = 0; i < s_rhythm.Length; i++)
        {
            var bar = (Border)_bars.Children[i];
            bar.Background = _theme.Ink(on ? 0.8 : 0.45);
            var visual = ElementCompositionPreview.GetElementVisual(bar);
            visual.CenterPoint = new Vector3(0, 12, 0);
            if (on == _areBouncing && visual.Scale.Y != 1) continue;
            visual.StopAnimation("Scale.Y");
            visual.Scale = new Vector3(1, on ? s_rhythm[i].Low : s_rhythm[i].Still, 1);
            if (!on) continue;
            var bounce = visual.Compositor.CreateScalarKeyFrameAnimation();
            bounce.InsertKeyFrame(0, s_rhythm[i].Low);
            bounce.InsertKeyFrame(1, 1, visual.Compositor.CreateCubicBezierEasingFunction(new(0.42f, 0), new(0.58f, 1)));
            (bounce.Duration, bounce.Direction, bounce.IterationBehavior) = (TimeSpan.FromSeconds(s_rhythm[i].Period), AnimationDirection.Alternate, AnimationIterationBehavior.Forever);
            bounce.DelayTime = TimeSpan.FromSeconds(s_rhythm[i].Period * i * 0.4);
            visual.StartAnimation("Scale.Y", bounce);
        }
        _areBouncing = on;
    }

    /// <summary>The nine colours, running into each other.</summary>
    private static WriteableBitmap Blend(Rgb[] grid)
    {
        const int Wide = 48, Tall = 18;
        var bitmap = new WriteableBitmap(Wide, Tall);
        var pixels = new byte[Wide * Tall * 4];
        for (var y = 0; y < Tall; y++)
            for (var x = 0; x < Wide; x++)
            {
                var (across, down) = (2.0 * x / (Wide - 1), 2.0 * y / (Tall - 1));
                var (column, row) = (Math.Min(1, (int)across), Math.Min(1, (int)down));
                var (h, v) = (Smooth(across - column), Smooth(down - row));
                var color = grid[row * 3 + column].Mix(grid[row * 3 + column + 1], h).Mix(grid[row * 3 + column + 3].Mix(grid[row * 3 + column + 4], h), v);
                (pixels[(y * Wide + x) * 4], pixels[(y * Wide + x) * 4 + 1], pixels[(y * Wide + x) * 4 + 2], pixels[(y * Wide + x) * 4 + 3]) = (color.B, color.G, color.R, 255);
            }
        using (var stream = System.Runtime.InteropServices.WindowsRuntime.WindowsRuntimeBufferExtensions.AsStream(bitmap.PixelBuffer)) stream.Write(pixels);
        bitmap.Invalidate();
        return bitmap;
        static double Smooth(double t) => t * t * (3 - 2 * t);
    }
}

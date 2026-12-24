using System.Text.Json.Nodes;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;
using Tuff.Model;
using Windows.System;

namespace Tuff;

/// <summary>The bar in the middle of the window: an address, a search, an open tab, a command.</summary>
public sealed partial class CommandBar : Grid
{
    private static readonly HttpClient s_http = new() { Timeout = TimeSpan.FromSeconds(3) };
    private readonly MainWindow _window;
    private readonly Browser _browser;
    private readonly Theme _theme;
    private readonly TextBox _field;
    private readonly TextBlock _mode, _chipText;
    private readonly Border _chip, _card, _line;
    private readonly StackPanel _list = new() { Spacing = 1, Padding = new Thickness(8) };
    private BarMode _barMode;
    private IReadOnlyList<Suggestion> _items = [];
    private Suggestions? _found;
    private string? _bang;
    /// <summary>The extension whose keyword was typed: the rest is for it.</summary>
    private ExtensionRecord? _extension;
    private int _selected, _asked;
    private bool _changing, _deleting;
    private string _typed = "";

    public CommandBar(MainWindow window)
    {
        (_window, _browser, _theme) = (window, window.Browser, window.Theme);
        Visibility = Visibility.Collapsed;
        Background = _theme.Fixed(default, 0.22);
        _field = Fields.Box(_theme, "Search or enter address…", 18);
        _chipText = Views.Text("", 13.5, _theme.Ink(), bold: true);
        _chip = new Border { Child = _chipText, Background = _theme.Accent(0.3), BorderBrush = _theme.Accent(0.6), BorderThickness = new Thickness(1), CornerRadius = new CornerRadius(13), Height = 26, Padding = new Thickness(10, 0, 10, 1), Visibility = Visibility.Collapsed, VerticalAlignment = VerticalAlignment.Center };
        _mode = Views.Text("", 11, _theme.Ink(0.6), bold: true);
        var row = Views.Columns("22,auto,*,auto", new Icon("magnifyingglass", 17, _theme.Ink(0.5)), _chip.At(left: 10), _field.At(left: 12, right: 12), new Border { Child = _mode, Background = _theme.Ink(0.08), CornerRadius = new CornerRadius(11), Padding = new Thickness(8, 3, 8, 4), VerticalAlignment = VerticalAlignment.Center });
        row.Height = 58;
        row.Padding = new Thickness(18, 0, 18, 0);
        _line = new Border { Height = 1, Background = _theme.Ink(0.1) };
        _card = new Border
        {
            Child = Views.Column(0, row, _line, _list), Width = 640, Background = _theme.Panel(0.98), BorderBrush = _theme.Ink(0.14), BorderThickness = new Thickness(1), CornerRadius = new CornerRadius(18),
            HorizontalAlignment = HorizontalAlignment.Center, VerticalAlignment = VerticalAlignment.Top, Margin = new Thickness(16, 120, 16, 0),
        };
        Children.Add(_card);
        _card.PointerPressed += (_, e) => e.Handled = true;
        PointerPressed += (_, _) => Close();
        _field.TextChanged += (_, _) => { if (!_changing) _ = Typed(); };
        _field.PreviewKeyDown += Pressed;
        SizeChanged += (_, e) => { _card.Width = Math.Min(640, Math.Max(300, e.NewSize.Width - 32)); _card.Margin = new Thickness(16, Math.Min(120, Math.Max(24, e.NewSize.Height * 0.16)), 16, 0); };
    }

    /// <summary>For debug scripts.</summary>
    public string Says => string.Join(" | ", _items.Select(i => $"{i.Kind}: {i.Title} — {i.Subtitle}"));

    public void Open(BarMode mode)
    {
        var isOpen = Visibility == Visibility.Visible;
        // The same shortcut again closes it.
        if (isOpen && mode == _barMode) { Close(); return; }
        _barMode = mode;
        (_bang, _extension) = (null, null);
        _chip.Visibility = Visibility.Collapsed;
        _mode.Text = mode switch { BarMode.NewTab => "New Tab", BarMode.SplitTab => "Split View", _ => "Current Tab" };
        SetText(mode == BarMode.EditCurrent ? _browser.SelectedTab?.Url ?? "" : "");
        Visibility = Visibility.Visible;
        _window.DragAreaChanged();
        if (!isOpen) Views.Appear(_card);
        // The first one opens before the window has been drawn, when nothing can have the keyboard yet.
        if (_field.IsLoaded) Take(); else _field.Loaded += TakeOnce;
        App.Core.Tell("search.prepare");
        _ = Typed(isOpening: true);
    }

    private void Take()
    {
        if (Visibility == Visibility.Collapsed) return;
        _field.Focus(FocusState.Programmatic);
        _field.SelectAll();
    }

    private void TakeOnce(object sender, RoutedEventArgs e) { _field.Loaded -= TakeOnce; Take(); }

    public void Close()
    {
        if (Visibility == Visibility.Collapsed) return;
        LeaveExtension();
        Visibility = Visibility.Collapsed;
        _asked++;
        _list.Children.Clear();
        _items = [];
        _window.DragAreaChanged();
        _window.FocusPage();
    }

    private void LeaveExtension()
    {
        if (_extension is { } left) App.ExtensionHost.Tell(_window, left, "omnibox.onInputCancelled");
        _extension = null;
    }

    /// <summary>What an extension suggests for the words after its keyword; what was typed comes first.</summary>
    private void TypedForExtension(ExtensionRecord record, string text)
    {
        var name = record.Name;
        var first = new Suggestion(SuggestionKind.Extension, "keyword:", text.Length == 0 ? name : text, App.ExtensionHost.Suggestion(_window, record)?.Replace("%s", text) ?? (text.Length == 0 ? "" : name), "puzzlepiece.extension") { Value = text };
        Show([first]);
        var ticket = _asked;
        App.ExtensionHost.Typed(_window, record, text, found =>
        {
            if (ticket != _asked || _extension != record) return;
            Show([first, .. found.Take(7).Select(f => new Suggestion(SuggestionKind.Extension, "keyword:" + f.Content, f.Description, f.Description == f.Content ? "" : f.Content, "puzzlepiece.extension") { Value = f.Content })], keepSelected: true);
        });
    }

    private void SetText(string text)
    {
        _changing = true;
        _field.Text = _typed = text;
        _changing = false;
    }

    private async Task Typed(bool isOpening = false)
    {
        var ticket = ++_asked;
        var text = _field.Text;
        // Completing over a deletion would put back what was just taken out.
        _deleting = !isOpening && text.Length < _typed.Length;
        _typed = text;
        if (_extension is null && _bang is null && !isOpening && _barMode != BarMode.SplitTab && App.ExtensionHost.Keyword(_window, text) is { } match)
        {
            _extension = match.Record;
            _chipText.Text = match.Record.Name;
            _chip.Visibility = Visibility.Visible;
            SetText(text = match.Text);
            App.ExtensionHost.Tell(_window, match.Record, "omnibox.onInputStarted");
        }
        if (_extension is { } extension) { TypedForExtension(extension, text); return; }
        var settings = App.Settings.Current;
        // The page's own address was only put there to be changed: nothing has been typed yet.
        var query = isOpening && _barMode == BarMode.EditCurrent ? "" : text;
        if (_bang is null && settings.Mods.Bangs && query.EndsWith(' ') && query.StartsWith('!')
            && await App.Core.Try("search.leadingBang", new() { ["text"] = query }) is JsonObject bang && ticket == _asked)
        {
            _bang = bang["trigger"]?.GetValue<string>();
            _chipText.Text = bang["name"]?.GetValue<string>() ?? "";
            _chip.Visibility = Visibility.Visible;
            SetText(bang["rest"]?.GetValue<string>() ?? "");
            query = _field.Text;
        }
        var ask = new JsonObject
        {
            ["text"] = query, ["profile"] = _browser.CurrentProfile.Id.ToString(), ["engine"] = settings.General.SearchEngine, ["template"] = settings.Search.CustomTemplate, ["bangs"] = settings.Mods.Bangs,
            ["history"] = settings.Search.HistorySuggestions && !_browser.IsPrivate, ["bookmarks"] = settings.Search.BookmarkSuggestions, ["completes"] = !_deleting && _field.SelectionStart == query.Length,
        };
        if (_bang is not null) ask["chip"] = _bang;
        var core = await App.Core.Try("search.suggest", ask) as JsonObject ?? Alone(query);
        if (ticket != _asked) return;
        _found = SuggestionMixer.Mix(core, query, _barMode, _browser, settings, App.Shortcuts);
        Show(_found.Items);
        if (_found.Completion is { } completion && completion.StartsWith(text, StringComparison.OrdinalIgnoreCase) && completion.Length > text.Length)
        {
            _changing = true;
            _field.Text = text + completion[text.Length..];
            _field.Select(text.Length, completion.Length - text.Length);
            _changing = false;
        }
        if (_found.SuggestUrl is { } url && !_browser.IsPrivate && _bang is null)
        {
            await Task.Delay(80);
            if (ticket != _asked) return;
            try
            {
                var remote = SuggestionMixer.ParseRemote(await s_http.GetStringAsync(url));
                if (ticket != _asked) return;
                var engine = _found.Items.FirstOrDefault(i => i.Kind == SuggestionKind.Search)?.Subtitle.Replace("Search ", "") ?? "the web";
                Show(SuggestionMixer.WithRemote(_found.Items, remote, _found.Query, engine), keepSelected: true);
            }
            catch (Exception e) when (e is HttpRequestException or TaskCanceledException or InvalidOperationException) { }
        }
    }

    /// <summary>What there is to show when the core can't answer.</summary>
    private static JsonObject Alone(string query) => new()
    {
        ["query"] = query.Trim(), ["first"] = 1,
        ["items"] = query.Trim().Length == 0 ? [] : new JsonArray(new JsonObject { ["kind"] = "search", ["id"] = "search:" + query, ["title"] = query.Trim(), ["subtitle"] = "Search or open", ["value"] = query.Trim() }),
    };

    private void Show(IReadOnlyList<Suggestion> items, bool keepSelected = false)
    {
        _items = items;
        _selected = keepSelected ? Math.Clamp(_selected, 0, Math.Max(0, items.Count - 1)) : 0;
        _list.Children.Clear();
        for (var i = 0; i < items.Count; i++) _list.Children.Add(Row(items[i], i));
        _list.Visibility = _line.Visibility = items.Count > 0 ? Visibility.Visible : Visibility.Collapsed;
        Mark();
    }

    private PlainButton Row(Suggestion item, int index)
    {
        FrameworkElement icon = new Icon(item.Symbol, 15, _theme.Ink(0.65)) { HorizontalAlignment = HorizontalAlignment.Center };
        var iconUrl = item.Icon ?? (item.Url is { } page && item.Kind is SuggestionKind.History or SuggestionKind.Bookmark or SuggestionKind.Go or SuggestionKind.Archived ? Favicons.AddressForHost(item.Url!) : null);
        if (iconUrl is not null || item.Kind == SuggestionKind.Tab)
        {
            var site = new SiteIcon(_theme, 16) { HorizontalAlignment = HorizontalAlignment.Center };
            site.Show(iconUrl, item.Url, item.Symbol);
            icon = site;
        }
        var words = Views.Columns("auto,*", Views.Text(item.Title, 14, _theme.Ink()), Views.Text(item.Subtitle.Length > 0 ? $"— {item.Subtitle}" : "", 13, _theme.Ink(0.5)).At(left: 8));
        words.ColumnDefinitions[0].Width = new GridLength(1, GridUnitType.Auto);
        words.ColumnDefinitions[0].MaxWidth = 430;
        FrameworkElement end = item.Keys is { } keys ? Views.KeyHint(keys, _theme.Ink(0.7), _theme.Ink(0.1)) : new Icon("return", 13, _theme.Ink(0.5)) { Opacity = 0 };
        var row = new PlainButton
        {
            Content = Views.Columns("22,*,auto", icon, words.At(left: 10), end), Height = 38, CornerRadius = new CornerRadius(10), Padding = new Thickness(10, 0, 10, 0),
            HorizontalAlignment = HorizontalAlignment.Stretch, IsTabStop = false, Tag = end,
        };
        // Moving over it selects it; the list appearing under a still pointer doesn't.
        row.PointerMoved += (_, e) => { var at = e.GetCurrentPoint(this).Position; if (_pointer is { } was && was != at && _selected != index) { _selected = index; Mark(); } _pointer = at; };
        row.Click += (_, _) => { _selected = index; Accept(Views.IsCtrlDown); };
        Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(row, $"{item.Title}, {item.Subtitle}");
        return row;
    }

    private global::Windows.Foundation.Point? _pointer;

    private void Mark()
    {
        for (var i = 0; i < _list.Children.Count; i++)
            if (_list.Children[i] is PlainButton row)
            {
                row.Rest = row.Hover = i == _selected ? _theme.Accent(0.28) : Theme.Clear;
                if (row.Tag is Icon enter) enter.Opacity = i == _selected ? 1 : 0;
            }
    }

    private void Pressed(object sender, KeyRoutedEventArgs e)
    {
        switch (e.Key)
        {
            case VirtualKey.Down or VirtualKey.Up or VirtualKey.Tab when _items.Count > 0:
                var back = e.Key == VirtualKey.Up || e.Key == VirtualKey.Tab && Views.IsShiftDown;
                _selected = (_selected + (back ? -1 : 1) + _items.Count) % _items.Count;
                Mark();
                e.Handled = true;
                break;
            case VirtualKey.Enter: e.Handled = true; Accept(Views.IsCtrlDown); break;
            case VirtualKey.Escape: e.Handled = true; Close(); break;
            case VirtualKey.Back when (_bang is not null || _extension is not null) && _field.SelectionStart == 0 && _field.SelectionLength == 0:
                _bang = null;
                LeaveExtension();
                _chip.Visibility = Visibility.Collapsed;
                e.Handled = true;
                _ = Typed();
                break;
        }
    }

    /// <summary>Opens the selected row; with Ctrl, in a tab behind.</summary>
    private async void Accept(bool behind)
    {
        var (mode, text) = (_barMode, _field.Text.Trim());
        if (_extension is { } extension)
        {
            var chosen = _selected > 0 ? _items.ElementAtOrDefault(_selected)?.Value ?? text : _field.Text;
            _extension = null;
            Close();
            App.ExtensionHost.Tell(_window, extension, "omnibox.onInputEntered", chosen, behind ? "newBackgroundTab" : mode == BarMode.NewTab ? "newForegroundTab" : "currentTab");
            return;
        }
        // Enter can beat the answer for the last letters typed: then what was typed counts, not an old row.
        var item = _found is { } found && (_selected > 0 || found.Query == _typed.Trim() || _bang is not null || mode == BarMode.EditCurrent && _typed == _browser.SelectedTab?.Url && _selected > 0) ? _items.ElementAtOrDefault(_selected) : null;
        if (item is null && text.Length == 0) return;
        var tab = _browser.SelectedTab;
        Close();
        switch (item?.Kind)
        {
            case SuggestionKind.Command: _window.Run(item.Value!); return;
            case SuggestionKind.Setting: SettingsWindow.Open(item.Value!, item.Anchor); return;
            case SuggestionKind.Bookmark when BookmarkActions.IsScript(item.Url): BookmarkActions.Open(_window, item.Url!, mode == BarMode.NewTab); return;
            case SuggestionKind.Copy: PageMenu.Copy(item.Value ?? item.Title); _window.Toast("doc.on.doc", "Copied"); return;
            case SuggestionKind.Space: if (_browser.Spaces.FindIndex(s => s.Id.ToString() == item.Value) is >= 0 and var i) _browser.SwitchSpace(i); return;
            case SuggestionKind.Tab: if (mode == BarMode.SplitTab) _browser.SplitWith(item.Tab!); else _browser.Select(item.Tab!); return;
            case SuggestionKind.Archived: if (_browser.ArchivedTabs.FirstOrDefault(t => t.Id.ToString() == item.Value) is { } archived) { _browser.ReopenArchived(archived); return; } break;
        }
        var url = item?.Url ?? await SearchFor(item?.Value ?? text);
        if (mode == BarMode.SplitTab) _window.OpenBeside(url);
        else if ((mode == BarMode.EditCurrent && tab is not null || tab is { IsBlank: true, Page: null }) && !behind) _window.Navigate(tab, url);
        else _browser.NewTab(url, select: !behind);
    }

    /// <summary>Rows from the search engine have only their words; typed text may be an address.</summary>
    private static Task<string> SearchFor(string text) => MainWindow.Resolve(text);
}

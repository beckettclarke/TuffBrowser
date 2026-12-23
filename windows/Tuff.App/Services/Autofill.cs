using System.Text.Json.Nodes;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Tuff.Model;

namespace Tuff;

/// <summary>Saved passwords in pages: the list under a sign-in field, and the offer to save what was just typed. Which site is
/// asking is the browser's word (`Shield.Message.Origin`), and the core gives a password only for that site.</summary>
public static class Autofill
{
    private sealed record Pending(string Origin, string Username, string Password);
    private static readonly Dictionary<Tab, Pending> s_pending = [];
    private static readonly HashSet<Tab> s_asking = [];

    public static void Start() => App.Shield.Said += message => { if (message.Kind == "passwords" && App.Settings.Current.Privacy.Passwords) _ = Passwords(message); };

    private static async Task Passwords(Shield.Message message)
    {
        var card = message.Page.Card;
        switch (message.Body["type"]?.GetValue<string>())
        {
            case "focus":
                // Only after a real key or click: a page can put the keyboard in a field by itself.
                if (DateTime.UtcNow - Keyboard.LastInput > TimeSpan.FromSeconds(1)) return;
                var field = message.Body["field"]?.GetValue<string>() ?? "";
                var found = await App.Core.Try("passwords.matches", new() { ["field"] = field, ["origin"] = message.Origin }) as JsonObject;
                if (found is null) { card.CloseSuggestions(); return; }
                card.ShowSuggestions(new PasswordList(message, field, found), message.IsMainFrame ? message.Body["rect"] as JsonArray : null);
                break;
            case "blur":
                // A click on the list takes the keyboard from the page too; that's no reason to close it.
                await Task.Delay(180);
                if (card.Suggestions is PasswordList { IsPointerOver: false } list && list.From.Document == message.Document) card.CloseSuggestions();
                break;
            case "submit":
                if (message.Body["password"]?.GetValue<string>() is not { Length: > 0 } password) return;
                await Captured(message.Page, new(message.Origin, (message.Body["username"]?.GetValue<string>() ?? "").Trim(), password));
                break;
        }
    }

    public static async Task Fill(Shield.Message to, string? login, string? strong, bool isCode)
    {
        to.Page.Card.CloseSuggestions();
        to.Page.View.Focus(FocusState.Programmatic);
        if (strong is not null) { await App.Shield.Call(to, "passwords", "fill", to.Origin, "", strong, true); return; }
        if (await App.Core.Try("passwords.fill", new() { ["id"] = login, ["origin"] = to.Origin }) is not JsonObject found) return;
        if (isCode) await App.Shield.Call(to, "passwords", "fillCode", to.Origin, found["code"]?.DeepClone());
        else await App.Shield.Call(to, "passwords", "fill", to.Origin, found["username"]?.DeepClone(), found["password"]?.DeepClone(), false);
    }

    /// <summary>The page sent a sign-in. Saving it is offered once the page has moved on, unless it still asks for a password: then
    /// the sign-in failed.</summary>
    private static async Task Captured(Page page, Pending login)
    {
        if (s_pending.TryGetValue(page.Tab, out var was) && was == login) return;
        if (await App.Core.Try("passwords.offer", new() { ["origin"] = login.Origin, ["username"] = login.Username, ["password"] = login.Password }) is not JsonObject offer) return;
        s_pending[page.Tab] = login;
        await Task.Delay(2500);
        if (!s_pending.TryGetValue(page.Tab, out var now) || now != login || !s_asking.Add(page.Tab)) return;
        try
        {
            if (page.Tab.Page is Page current && (await App.Shield.Call(current, "passwords", "asksForPassword"))?.GetValue<bool>() == true) return;
            await Offer(page, login, offer["update"]?.GetValue<bool>() == true);
        }
        finally { s_pending.Remove(page.Tab); s_asking.Remove(page.Tab); }
    }

    private static async Task Offer(Page page, Pending login, bool isUpdate)
    {
        var host = Addresses.DisplayHost(login.Origin);
        var result = await page.Window.Prompts.Ask(new Prompt
        {
            Symbol = "key.fill", IconUrl = page.Tab.FaviconUrl, Title = isUpdate ? $"Update password for {host}?" : $"Save password for {host}?",
            Message = isUpdate ? $"Replace the password saved for {(login.Username.Length > 0 ? login.Username : "this site")} with the one you just used." : "Tuff fills it in next time you sign in.",
            Note = login.Origin.StartsWith("http://") ? "This site doesn’t use a secure connection, so the password could be seen by others on the network." : null,
            Confirm = isUpdate ? "Update" : "Save", Cancel = "Not Now",
            Fields = isUpdate ? [] : [new("Username", login.Username), new("Password", login.Password, Secure: true)], Checkbox = isUpdate ? null : "Never for this site",
        });
        if (result.Confirmed)
        {
            var (username, password) = isUpdate ? (login.Username, login.Password) : (result.Fields[0].Trim(), result.Fields[1]);
            if (password.Length == 0) return;
            if (await App.Core.Try("passwords.save", new() { ["origin"] = login.Origin, ["username"] = username, ["password"] = password }) is not null)
                page.Window.Toast("key.fill", isUpdate ? "Password updated" : "Password saved");
        }
        else if (result.Checked) App.Core.Tell("passwords.never", new() { ["origin"] = login.Origin });
    }
}

/// <summary>A list under a field in a page. The arrows and Enter work it while the page keeps the keyboard.</summary>
public abstract partial class SuggestionList : Grid
{
    protected readonly Theme Theme;
    protected readonly StackPanel Rows = new() { Spacing = 2 };
    private readonly List<(PlainButton Button, Action Run)> _choices = [];
    private int _at = -1;
    /// <summary>A page could slide a field under the pointer as it's clicked: the list takes nothing in its first moment.</summary>
    private DateTime _ready = DateTime.UtcNow.AddMilliseconds(400);
    public bool IsPointerOver { get; private set; }

    protected SuggestionList(Theme theme)
    {
        Theme = theme;
        (Width, Padding, CornerRadius, BorderThickness) = (280, new Thickness(5), new CornerRadius(11), new Thickness(1));
        (Background, BorderBrush) = (theme.Panel(), theme.Ink(0.14));
        Children.Add(Rows);
        (HorizontalAlignment, VerticalAlignment) = (HorizontalAlignment.Left, VerticalAlignment.Top);
        PointerEntered += (_, _) => IsPointerOver = true;
        PointerExited += (_, _) => IsPointerOver = false;
    }

    protected void Clear() { Rows.Children.Clear(); _choices.Clear(); _at = -1; _ready = DateTime.UtcNow.AddMilliseconds(400); }

    protected void Choice(string symbol, string title, string detail, Action run)
    {
        var words = Views.Column(1, Views.Text(title, 12.5, Theme.Ink(), bold: true), Views.Text(detail, 11, Theme.Ink(0.55)));
        words.VerticalAlignment = VerticalAlignment.Center;
        var plate = new Border { Width = 24, Height = 24, CornerRadius = new CornerRadius(6), Background = Theme.Accent(0.18), Child = new Icon(symbol, 13, Theme.Accent()) { HorizontalAlignment = HorizontalAlignment.Center } };
        var button = new PlainButton { Content = Views.Columns("24,*", plate, words.At(left: 9)), Padding = new Thickness(6, 5, 6, 5), CornerRadius = new CornerRadius(7), Hover = Theme.Ink(0.09), HorizontalAlignment = HorizontalAlignment.Stretch, IsTabStop = false };
        void Once() { if (DateTime.UtcNow >= _ready) run(); }
        button.Click += (_, _) => Once();
        _choices.Add((button, Once));
        Rows.Children.Add(button);
    }

    protected void Small(string title, Action run)
    {
        var button = new PlainButton { Content = Views.Text(title, 12, Theme.Ink(0.65)), Padding = new Thickness(8, 5, 8, 6), CornerRadius = new CornerRadius(7), Hover = Theme.Ink(0.09), HorizontalAlignment = HorizontalAlignment.Stretch, IsTabStop = false };
        button.Click += (_, _) => { if (DateTime.UtcNow >= _ready) run(); };
        Rows.Children.Add(button);
    }

    protected void Line() => Rows.Children.Add(new Border { Height = 1, Background = Theme.Ink(0.1), Margin = new Thickness(0, 2, 0, 2) });

    /// <summary>Whether the key was the list's.</summary>
    public bool Key(string name, Action close)
    {
        switch (name)
        {
            case "Down" or "Up" when _choices.Count > 0:
                var step = name == "Down" ? 1 : -1;
                _at = ((_at < 0 ? step > 0 ? -1 : _choices.Count : _at) + step + _choices.Count) % _choices.Count;
                for (var i = 0; i < _choices.Count; i++) _choices[i].Button.Rest = i == _at ? Theme.Accent(0.3) : Tuff.Theme.Clear;
                return true;
            case "Enter" when _at >= 0: _choices[_at].Run(); return true;
            case "Escape": close(); return true;
            case "Tab": close(); return false;
            default: return false;
        }
    }
}

public sealed partial class PasswordList : SuggestionList
{
    public Shield.Message From { get; }

    public PasswordList(Shield.Message from, string field, JsonObject found) : base(from.Page.Window.Theme)
    {
        From = from;
        Fill(field, found, showRelated: false);
    }

    private void Fill(string field, JsonObject found, bool showRelated)
    {
        Clear();
        var isCode = field == "one-time-code";
        string Text(JsonNode? login, string key) => login?[key]?.GetValue<string>() ?? "";
        var exact = found["exact"]?.AsArray() ?? [];
        var related = found["related"]?.AsArray() ?? [];
        foreach (var login in showRelated ? exact.Concat(related) : exact)
        {
            var (name, id, host) = (Text(login, "username"), Text(login, "id"), Text(login, "host"));
            if (isCode) Choice("number.square.fill", "One-Time Code", name.Length > 0 ? name : host, () => _ = Autofill.Fill(From, id, null, isCode: true));
            else Choice("key.fill", name.Length > 0 ? name : "No username", Text(login, "origin") == From.Origin ? "••••••••" : host, () => _ = Autofill.Fill(From, id, null, isCode: false));
        }
        if (related.Count > 0 && !showRelated) Small($"Show {related.Count} from related {(related.Count == 1 ? "site" : "sites")}…", () => Fill(field, found, showRelated: true));
        if (found["strong"]?.GetValue<string>() is { } strong) Choice("key.fill", "Use Strong Password", strong, () => _ = Autofill.Fill(From, null, strong, isCode: false));
        Line();
        Small("Manage Passwords…", () => { From.Page.Card.CloseSuggestions(); SettingsWindow.Open("passwords"); });
    }
}

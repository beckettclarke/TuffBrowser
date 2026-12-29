namespace Tuff.Model;

/// <summary>A page in a tab's Back and Forward list.</summary>
public sealed record VisitedPage(string Url, string Title);

/// <summary>That list on disk. The page showing has no address in it: it's the tab's.</summary>
public sealed record HistorySnapshot
{
    public int Index { get; set; }
    public List<VisitedPage> Pages { get; set; } = [];
}

/// <summary>A tab's Back and Forward list. A web view knows only the pages it has shown itself and can't be given others, so what there was
/// before it (the tab was unloaded, or Tuff was closed) is kept here, on both sides of its own.</summary>
public sealed class TabHistory
{
    /// <summary>As many as the browser keeps.</summary>
    public const int Limit = 50;
    private const int LongestUrl = 4096;

    private List<VisitedPage> _before = [], _after = [];
    private List<(int Id, VisitedPage Page)> _own = [];
    private int _at;
    /// <summary>`_own` is what a web view says it has. Otherwise it's the page showing, alone.</summary>
    private bool _isLive;

    /// <summary>How many there are that the web view doesn't have, on both sides of its own.</summary>
    public int Before => _before.Count;
    public int After => _after.Count;
    public bool HasBefore => Before > 0;
    public bool HasAfter => After > 0;
    public IReadOnlyList<VisitedPage> Pages => [.. _before, .. _own.Select(o => o.Page), .. _after];
    /// <summary>The page showing, in `Pages`.</summary>
    public int Index => _before.Count + _at;

    /// <summary>What the browser says its web view has now.</summary>
    public void Update(int index, IReadOnlyList<(int Id, string Url, string Title)> own)
    {
        if (index < 0 || index >= own.Count) return;
        // A web view starts out empty, which is no page to go back to.
        static bool IsEmpty(string url) => url is "" or "about:blank";
        if (!_isLive && own.Count == 1 && IsEmpty(own[0].Url)) return;
        var now = own.Where((p, i) => i == index || !IsEmpty(p.Url)).Select(p => (p.Id, new VisitedPage(p.Url, p.Title))).ToList();
        var at = now.FindIndex(p => p.Id == own[index].Id);
        // Going somewhere new leaves nothing to go forward to. A page that only took another's place doesn't.
        var isNew = _isLive
            ? _own.All(o => o.Id != now[^1].Id) && !(now.Count == _own.Count && at == now.Count - 1 && at == _at && own.Count < Limit)
            : now.Count > 1;
        if (isNew) _after.Clear();
        (_own, _at, _isLive) = (now, at, true);
        if (Pages.Count - Limit is > 0 and var extra) _before.RemoveRange(0, Math.Min(extra, _before.Count));
    }

    /// <summary>The web view is gone. What it had stays.</summary>
    public void Rest(string? title = null)
    {
        if (_own.Count == 0) return;
        if (!string.IsNullOrEmpty(title)) _own[_at] = (_own[_at].Id, _own[_at].Page with { Title = title });
        Set(Pages, Index);
    }

    /// <summary>The browser's number for a page of `Pages`, if it can go there itself.</summary>
    public int? IdAt(int index) => _isLive && index - _before.Count is >= 0 and var i && i < _own.Count ? _own[i].Id : null;

    /// <summary>Makes a page the web view doesn't have the one showing, for a new web view to load. Null when there's no such page.</summary>
    public VisitedPage? GoTo(int index)
    {
        var pages = Pages;
        if (index < 0 || index >= pages.Count || index == Index) return null;
        Set(pages, index);
        return pages[index];
    }

    /// <summary>The web view went to a page of `Pages` that it didn't have, by loading its address. What it has itself comes before that page for it,
    /// wherever it is in here, so it's made to forget the rest.</summary>
    public void Land(int index, int id, string url, string title)
    {
        var pages = Pages;
        if (index < 0 || index >= pages.Count) return;
        Set(pages, index);
        (_own, _isLive) = ([(id, new(url, title))], true);
    }

    /// <summary>The web view has nothing of its own before, or after, the page showing.</summary>
    public bool IsAtOwnStart => _isLive && _at == 0;
    public bool IsAtOwnEnd => _isLive && _at == _own.Count - 1;

    /// <summary>Another page is about to load in a new web view, as a link would.</summary>
    public void Leave()
    {
        if (_own.Count == 0) return;
        var pages = Pages;
        Set([.. pages.Take(Index + 1), new("", "")], Index + 1);
    }

    public void Clear() { _before = []; _after = []; _own = []; (_at, _isLive) = (0, false); }

    private void Set(IReadOnlyList<VisitedPage> pages, int index)
    {
        (_before, _after) = ([.. pages.Take(index)], [.. pages.Skip(index + 1)]);
        (_own, _at, _isLive) = ([(0, pages[index])], 0, false);
    }

    /// <summary>For the disk, or another tab. Null when there's nothing to go back or forward to.</summary>
    public HistorySnapshot? Take()
    {
        if (Pages.Count < 2) return null;
        var index = Index;
        // Some addresses are whole pictures.
        var kept = Pages.Select((page, i) => (Page: i == index ? page with { Url = "" } : page, IsNow: i == index)).Where(p => p.IsNow || p.Page.Url.Length <= LongestUrl).ToList();
        return kept.Count < 2 ? null : new() { Index = kept.FindIndex(p => p.IsNow), Pages = [.. kept.Select(p => p.Page)] };
    }

    public void Restore(HistorySnapshot? saved, string? url)
    {
        Clear();
        if (saved is null || saved.Index < 0 || saved.Index >= saved.Pages.Count || saved.Pages.Any(p => p?.Url is null)) return;
        Set([.. saved.Pages.Select((page, i) => i == saved.Index ? page with { Url = url ?? "" } : page)], saved.Index);
    }
}

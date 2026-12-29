using System.Diagnostics;
using System.Net;
using System.Net.Http.Headers;

namespace Tuff.Model;

/// <summary>How web downloads behave (Downloads page → Settings).</summary>
public sealed record HttpDownloadSettings
{
    /// <summary>Large downloads from servers that allow ranges use several connections.</summary>
    public bool Turbo { get; set; } = true;
    public int Connections { get; set; } = 8;
    /// <summary>How many web downloads run at once; the rest wait their turn.</summary>
    public int MaxActive { get; set; } = 5;
    /// <summary>Bytes a second for all of them together; 0 is no limit.</summary>
    public int SpeedLimit { get; set; }
    /// <summary>.torrent files downloaded from a page open in Tuff's torrent client.</summary>
    public bool OpenTorrents { get; set; } = true;
    /// <summary>The downloads page shows everything.</summary>
    public bool Advanced { get; set; }
}

/// <summary>A speed limit shared by many downloads: a bucket of bytes, topped up by elapsed time.</summary>
public sealed class SharedLimiter
{
    private readonly Lock _lock = new();
    private double _tokens;
    private long _last = Stopwatch.GetTimestamp();
    public int Limit { get; set { lock (_lock) { field = Math.Max(0, value); _tokens = Math.Min(_tokens, field); } } }

    /// <summary>Takes some bytes, and says how long to hold off before reading more.</summary>
    public TimeSpan Take(int bytes)
    {
        lock (_lock)
        {
            if (Limit == 0) return TimeSpan.Zero;
            _tokens = Math.Min(Limit, _tokens + Stopwatch.GetElapsedTime(_last).TotalSeconds * Limit) - bytes;
            _last = Stopwatch.GetTimestamp();
            return _tokens >= 0 ? TimeSpan.Zero : TimeSpan.FromSeconds(Math.Min(2, -_tokens / Limit));
        }
    }
}

/// <summary>One range of a download. `End` isn't included, and is the largest number while the size is unknown.</summary>
public sealed class TransferSegment
{
    public long Start { get; set; }
    public long Pos { get; set; }
    public long End { get; set; } = long.MaxValue;
    internal bool Done => Pos >= End;
}

/// <summary>All that's needed to carry on later. Cookies aren't kept: they're asked for again.</summary>
public sealed class TransferState
{
    public string Url { get; set; } = "";
    public long Total { get; set; } = -1;
    public List<TransferSegment> Segments { get; set; } = [];
    public string? ETag { get; set; }
    public string? LastModified { get; set; }
    public bool AcceptsRanges { get; set; }
    public string? PartPath { get; set; }
    public string? Destination { get; set; }
    public Dictionary<string, string> Headers { get; set; } = [];

    [System.Text.Json.Serialization.JsonIgnore] public long Received => Segments.Sum(s => s.Pos - s.Start);

    /// <summary>What's on the disk wins over what was written down, so a missing or shortened file never leaves holes.</summary>
    public void Reconcile(long fileSize)
    {
        if (Segments.Count == 0) Segments.Add(new());
        if (fileSize <= 0 && Segments.Any(s => s.Pos > s.Start)) { StartOver(); return; }
        foreach (var s in Segments) if (s.Pos > fileSize) s.Pos = Math.Max(s.Start, fileSize);
    }

    internal void StartOver() => (Segments, Total, ETag, LastModified) = ([new()], -1, null, null);

    internal TransferState Copy() => new()
    {
        Url = Url, Total = Total, Segments = [.. Segments.Select(s => new TransferSegment { Start = s.Start, Pos = s.Pos, End = s.End })], ETag = ETag, LastModified = LastModified,
        AcceptsRanges = AcceptsRanges, PartPath = PartPath, Destination = Destination, Headers = new(Headers),
    };
}

/// <summary>The Mac's multi-connection engine (shared/TuffKit/Downloads/HTTPTransfer.swift), on Windows' own network code. Several connections
/// each fetch a range; one that finishes takes the back half of the biggest range left. Ranges survive pausing and closing Tuff, and
/// If-Range makes sure the file on the server is still the same one.</summary>
public sealed class HttpTransfer
{
    private const long MinSplit = 1 << 20;
    private const int MaxRestarts = 3;
    private static readonly TimeSpan Patience = TimeSpan.FromSeconds(30);
    private static readonly HttpClient s_http = new(new SocketsHttpHandler
    {
        AllowAutoRedirect = false, UseCookies = false, AutomaticDecompression = DecompressionMethods.None, ConnectTimeout = Patience, PooledConnectionLifetime = TimeSpan.FromMinutes(5),
    }) { Timeout = Timeout.InfiniteTimeSpan };

    private sealed class Worker(int segment, long from)
    {
        public readonly CancellationTokenSource Stop = new();
        public int Segment = segment;
        /// <summary>Where its range stood when it started, to tell a connection that got somewhere.</summary>
        public long From = from;
        /// <summary>Bytes at the start of a whole-file answer that are already here.</summary>
        public long Skip;
        public bool IsValidated, IsRefused;
    }

    private readonly Lock _lock = new();
    private readonly TransferState _state;
    private readonly SharedLimiter? _limiter;
    private readonly List<Worker> _workers = [];
    private readonly Dictionary<int, int> _tries = [];
    private readonly SynchronizationContext? _home = SynchronizationContext.Current;
    private Microsoft.Win32.SafeHandles.SafeFileHandle? _file;
    private int _connections, _restarts;
    private bool _rangesSeen, _running, _isDeciding, _unconfirmed;

    /// <summary>The cookies for an address, as a Cookie header.</summary>
    public Func<string, Task<string?>>? Cookies { get; init; }
    /// <summary>Where the file goes, once the server has said its name and type. Null calls it off. Asked for only when it isn't known.</summary>
    public Func<string, string?, Task<string?>>? Decide { get; init; }
    /// <summary>Taking over from the browser, which waits meanwhile: the first answer must be a range of a file as big, or it fails at once.</summary>
    public bool MustConfirm { get; init; }
    public Action? Confirmed { get; init; }
    /// <summary>The end: null, or what went wrong.</summary>
    public Action<string?>? Finished { get; init; }

    public HttpTransfer(TransferState state, int connections, SharedLimiter? limiter = null) =>
        (_state, _connections, _limiter) = (state.Copy(), Math.Clamp(connections, 1, 32), limiter);

    public TransferState Snapshot() { lock (_lock) return _state.Copy(); }
    public (long Received, long Total, int Connections) Progress { get { lock (_lock) return (_state.Received, _state.Total, _workers.Count); } }

    public void Start()
    {
        lock (_lock)
        {
            if (_running) return;
            (_running, _unconfirmed) = (true, MustConfirm);
            if (_state.Segments.Count == 0) _state.Segments.Add(new());
            if (_state.PartPath is { } path)
            {
                if (!OpenFile(path)) return;
                _state.Reconcile(RandomAccess.GetLength(_file!));
            }
            // Without ranges there's no carrying on in the middle.
            if (!_state.AcceptsRanges && _state.Segments.Any(s => !s.Done && s.Pos > 0)) { _state.StartOver(); Truncate(); }
            for (var i = 0; i < _state.Segments.Count && _workers.Count < _connections; i++)
                if (!_state.Segments[i].Done) Spawn(i);
            if (_state.AcceptsRanges) Fill();
            if (_state.Total >= 0 && _state.Segments.All(s => s.Done)) Complete();
        }
    }

    /// <summary>Stops, keeping what there is.</summary>
    public TransferState Pause()
    {
        lock (_lock) { if (_running) Halt(); return _state.Copy(); }
    }

    /// <summary>Stops for good, and removes the unfinished file.</summary>
    public void Cancel()
    {
        lock (_lock) Halt();
        if (_state.PartPath is { } path) try { File.Delete(path); } catch (Exception e) when (e is IOException or UnauthorizedAccessException) { }
    }

    private void Halt()
    {
        _running = false;
        StopWorkers(null);
        if (_file is null) return;
        try { RandomAccess.FlushToDisk(_file); } catch (IOException) { }
        _file.Dispose();
        _file = null;
    }

    private void StopWorkers(Worker? but)
    {
        foreach (var w in _workers.Where(w => w != but).ToList()) { _workers.Remove(w); w.Stop.Cancel(); }
    }

    private void Post(Action? action)
    {
        if (action is null) return;
        if (_home is null) Task.Run(action); else _home.Post(_ => action(), null);
    }

    private void Fail(string why)
    {
        if (!_running) return;
        Halt();
        Post(() => Finished?.Invoke(why));
    }

    private void Truncate() { if (_file is not null) RandomAccess.SetLength(_file, 0); }

    private bool OpenFile(string path)
    {
        if (_file is not null) return true;
        try
        {
            Directory.CreateDirectory(Path.GetDirectoryName(path)!);
            _file = File.OpenHandle(path, FileMode.OpenOrCreate, FileAccess.ReadWrite, FileShare.Read);
            return true;
        }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException) { Fail($"Couldn’t write the file: {e.Message}"); return false; }
    }

    // Connections. All of this runs with the lock held, but for the waiting in `Run`.

    private void Spawn(int index)
    {
        var worker = new Worker(index, _state.Segments[index].Pos);
        _workers.Add(worker);
        _ = Task.Run(() => Run(worker));
    }

    /// <summary>Gives each idle connection a range nobody is on, or else the back half of the biggest.</summary>
    private void Fill()
    {
        if (!_state.AcceptsRanges || _state.Total <= 0) return;
        while (_workers.Count < _connections)
        {
            var idle = _state.Segments.FindIndex(s => !s.Done && !_workers.Any(w => _state.Segments[w.Segment] == s));
            if (idle >= 0) { Spawn(idle); continue; }
            if (_state.Segments.Where(s => !s.Done).MaxBy(s => s.End - s.Pos) is not { } biggest || biggest.End - biggest.Pos < MinSplit * 2) return;
            var middle = biggest.Pos + (biggest.End - biggest.Pos) / 2;
            _state.Segments.Add(new() { Start = middle, Pos = middle, End = biggest.End });
            biggest.End = middle;
            Spawn(_state.Segments.Count - 1);
        }
    }

    private async Task Run(Worker worker)
    {
        string? error = null;
        try { await Fetch(worker); }
        catch (OperationCanceledException) { error = "The connection dropped"; }
        catch (Exception e) when (e is HttpRequestException or IOException or UnauthorizedAccessException or InvalidOperationException or UriFormatException or FormatException) { error = e.InnerException?.Message ?? e.Message; }
        lock (_lock)
            if (_running && _workers.Remove(worker)) Ended(worker, error);
    }

    private async Task Fetch(Worker worker)
    {
        using var quiet = CancellationTokenSource.CreateLinkedTokenSource(worker.Stop.Token);
        quiet.CancelAfter(Patience);
        using var response = await Send(worker, quiet.Token);
        lock (_lock)
            if (!_running || !_workers.Contains(worker) || !Accept(worker, response)) return;
        // However long the user takes to choose a place.
        quiet.CancelAfter(Timeout.InfiniteTimeSpan);
        if (_state.PartPath is null && !await Place(response)) return;
        lock (_lock)
        {
            if (!_running || !_workers.Contains(worker)) return;
            Fill();
        }
        await using var body = await response.Content.ReadAsStreamAsync(quiet.Token);
        var buffer = new byte[128 * 1024];
        while (true)
        {
            quiet.CancelAfter(Patience);
            var read = await body.ReadAsync(buffer, quiet.Token);
            if (read == 0) break;
            lock (_lock)
            {
                if (!_running || _file is null || !_workers.Contains(worker)) return;
                var data = buffer.AsSpan(0, read);
                var drop = (int)Math.Min(worker.Skip, data.Length);
                worker.Skip -= drop;
                data = data[drop..];
                var segment = _state.Segments[worker.Segment];
                // Another connection may have taken the rest of this range.
                if (data.Length > segment.End - segment.Pos) data = data[..(int)Math.Max(0, segment.End - segment.Pos)];
                try { RandomAccess.Write(_file, data, segment.Pos); }
                catch (IOException e) { Fail($"Couldn’t write the file: {e.Message}"); return; }
                segment.Pos += data.Length;
                if (segment.Done) return;
            }
            if (_limiter?.Take(read) is { Ticks: > 0 } wait) { quiet.CancelAfter(Patience + wait); await Task.Delay(wait, worker.Stop.Token); }
        }
        // One of unknown length ends when the server stops sending.
        lock (_lock)
            if (_running && _workers.Contains(worker) && _state.Segments[worker.Segment] is { End: long.MaxValue } open) _state.Total = open.End = open.Pos;
    }

    private async Task<HttpResponseMessage> Send(Worker worker, CancellationToken stop)
    {
        string address;
        Dictionary<string, string> headers;
        RangeHeaderValue range;
        string? condition = null;
        lock (_lock)
        {
            var segment = _state.Segments[worker.Segment];
            (address, headers) = (_state.Url, new(_state.Headers));
            // Asked for even from the start: a 206 says the server can split.
            range = new(segment.Pos, segment.End == long.MaxValue ? null : segment.End - 1);
            if (segment.Pos > 0 || segment.End != long.MaxValue) condition = _state.ETag is { } tag && !tag.StartsWith("W/", StringComparison.Ordinal) ? tag : _state.LastModified;
        }
        for (var hop = 0; hop < 20; hop++)
        {
            using var request = new HttpRequestMessage(HttpMethod.Get, address) { Version = HttpVersion.Version11, VersionPolicy = HttpVersionPolicy.RequestVersionOrLower };
            foreach (var (name, value) in headers) request.Headers.TryAddWithoutValidation(name, value);
            request.Headers.TryAddWithoutValidation("Accept", "*/*");
            // Compressed bodies can't be fetched by range.
            request.Headers.TryAddWithoutValidation("Accept-Encoding", "identity");
            request.Headers.Range = range;
            if (condition is not null) request.Headers.TryAddWithoutValidation("If-Range", condition);
            if (Cookies is not null && await Cookies(address) is { Length: > 0 } cookies) request.Headers.TryAddWithoutValidation("Cookie", cookies);
            var response = await s_http.SendAsync(request, HttpCompletionOption.ResponseHeadersRead, stop);
            if ((int)response.StatusCode is not (301 or 302 or 303 or 307 or 308) || response.Headers.Location is not { } next) return response;
            response.Dispose();
            var to = new Uri(new Uri(address), next);
            if (to.Scheme is not ("http" or "https")) throw new HttpRequestException("The site sent the download somewhere it can’t go");
            address = to.AbsoluteUri;
            if (headers.Remove("Referer", out var from) && Referrer(from, address) is { } cut) headers["Referer"] = cut;
        }
        throw new HttpRequestException("The site keeps sending the download somewhere else");
    }

    private static string? Tag(HttpResponseMessage response) => response.Headers.NonValidated.TryGetValues("ETag", out var tag) ? tag.ToString() : null;
    private static string? Modified(HttpResponseMessage response) => response.Content.Headers.NonValidated.TryGetValues("Last-Modified", out var date) ? date.ToString() : null;

    private bool Matches(HttpResponseMessage response)
    {
        var (tag, modified) = (Tag(response), Modified(response));
        if (_state.ETag is not null && tag is not null && tag != _state.ETag) return false;
        return _state.ETag is not null || _state.LastModified is null || modified is null || modified == _state.LastModified;
    }

    /// <summary>Whether this connection's answer can be used. False leaves the rest to `Ended`, unless the download has failed or begun again.</summary>
    private bool Accept(Worker worker, HttpResponseMessage response)
    {
        var segment = _state.Segments[worker.Segment];
        var code = (int)response.StatusCode;
        var range = response.Content.Headers.ContentRange;
        if (_unconfirmed)
        {
            if (code != 206 || range?.From != segment.Pos || range.Length != _state.Total) { Fail($"The server said {code}"); return false; }
            _unconfirmed = false;
            Post(Confirmed);
        }
        switch (code)
        {
            case 206:
                if (range?.From != segment.Pos) return false;
                if (!Matches(response) || (_state.Total > 0 && range.Length > 0 && range.Length != _state.Total)) { Restart(); return false; }
                if (range.Length is { } total and > 0)
                {
                    _state.Total = total;
                    if (segment.End == long.MaxValue) segment.End = total;
                }
                _state.AcceptsRanges = _rangesSeen = true;
                break;
            case 200:
                var length = response.Content.Headers.ContentLength ?? -1;
                // The whole file again, though the rest was asked for (one server of several that ignores ranges, say): skip what's here.
                if (segment.Pos > 0 && _state.Segments.Count == 1 && _state.Total > 0 && length == _state.Total && SameFile(response)) { worker.Skip = segment.Pos; break; }
                var ranges = false;
                if (segment.Pos > 0 || _state.Segments.Count > 1)
                {
                    if (_state.AcceptsRanges && _state.Received > 0)
                    {
                        if (_restarts < MaxRestarts) { Restart(); return false; }
                        // It keeps happening: take this whole file, on the only connection.
                        Truncate();
                        (_state.ETag, _state.LastModified, _connections) = (null, null, 1);
                    }
                    // It has given ranges before, so they're still worth asking for after a dropped connection.
                    ranges = _rangesSeen;
                }
                (_state.AcceptsRanges, _state.Total, _state.Segments) = (ranges, length, [new() { End = length >= 0 ? length : long.MaxValue }]);
                _tries.Clear();
                (worker.Segment, worker.From) = (0, 0);
                StopWorkers(worker);
                break;
            case 416 when _state.Total > 0 && segment.Pos >= _state.Total: segment.Pos = segment.End; return false;
            case 429 or 408 or >= 500:
                // Busy, or limiting connections: keep those it accepted.
                if (_workers.Any(w => w != worker && w.IsValidated)) (worker.IsRefused, _connections) = (true, Math.Max(1, _workers.Count(w => w.IsValidated)));
                return false;
            default: Fail(code switch { 404 => "The file isn’t there any more (404)", 403 => "The server refused it (403)", _ => $"The server said {code}" }); return false;
        }
        _state.ETag ??= Tag(response);
        _state.LastModified ??= Modified(response);
        worker.IsValidated = true;
        return true;
    }

    private bool SameFile(HttpResponseMessage response)
    {
        if (_state.ETag is { } saved && !saved.StartsWith("W/", StringComparison.Ordinal)) return Tag(response) == saved;
        return _state.ETag is null && _state.LastModified is not null && Tag(response) is null && Modified(response) == _state.LastModified;
    }

    private void Restart()
    {
        StopWorkers(null);
        _tries.Clear();
        // Different servers behind one address answer differently, so in the end stop splitting across them.
        if (++_restarts >= MaxRestarts) _connections = 1;
        _state.StartOver();
        Truncate();
        Spawn(0);
    }

    /// <summary>The first answer to a download added by its address: its name and place.</summary>
    private async Task<bool> Place(HttpResponseMessage response)
    {
        lock (_lock) { if (_isDeciding) return false; _isDeciding = true; }
        var decided = new TaskCompletionSource<string?>(TaskCreationOptions.RunContinuationsAsynchronously);
        var name = FileName(response, _state.Url);
        Post(async () => { try { decided.TrySetResult(Decide is null ? null : await Decide(name, response.Content.Headers.ContentType?.MediaType)); } catch (Exception e) { decided.TrySetException(new IOException(e.Message)); } });
        string? to;
        try { to = await decided.Task; } catch (IOException e) { lock (_lock) Fail(e.Message); return false; }
        lock (_lock)
        {
            _isDeciding = false;
            if (!_running) return false;
            if (to is null) { Fail("Stopped"); return false; }
            (_state.Destination, _state.PartPath) = (to, PartFor(to));
            return OpenFile(_state.PartPath);
        }
    }

    private void Ended(Worker worker, string? error)
    {
        if (_unconfirmed) { Fail(error ?? "The connection dropped"); return; }
        if (worker.IsRefused) { Fill(); return; }
        var index = worker.Segment;
        var segment = _state.Segments[index];
        if (segment.Done)
        {
            _tries.Remove(index);
            if (_state.Segments.All(s => s.Done)) Complete(); else Fill();
            return;
        }
        if (!_state.AcceptsRanges && segment.Pos > 0) { Fail("The server can’t resume this download"); return; }
        // Cut short. One that brought something asks for the rest straight away; tries in a row that brought nothing wait longer and longer.
        var tries = segment.Pos > worker.From ? 0 : _tries.GetValueOrDefault(index) + 1;
        _tries[index] = tries;
        if (tries > 8) { if (_workers.Count == 0) Fail(error ?? "The connection dropped"); return; }
        _ = Again();
        async Task Again()
        {
            if (tries > 0) await Task.Delay(TimeSpan.FromSeconds(Math.Min(Math.Pow(2, tries - 1), 15)));
            lock (_lock)
                if (_running && _state.Segments.IndexOf(segment) is >= 0 and var now && !segment.Done && !_workers.Any(w => w.Segment == now)) Spawn(now);
        }
    }

    private void Complete()
    {
        if (_state is not { PartPath: { } part, Destination: { } destination }) { Fail("Nowhere to save"); return; }
        try
        {
            if (_state.Total >= 0) RandomAccess.SetLength(_file!, _state.Total);
            Halt();
            File.Move(part, destination, overwrite: true);
            Post(() => Finished?.Invoke(null));
        }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException) { Halt(); Post(() => Finished?.Invoke(e.Message)); }
    }

    // Names

    /// <summary>The unfinished file beside where it's going, by a name nobody has.</summary>
    public static string PartFor(string destination)
    {
        var part = destination + ".tuffpart";
        for (var n = 2; File.Exists(part); n++) part = $"{destination}.{n}.tuffpart";
        return part;
    }

    /// <summary>The name the server suggests, or else the address's last part.</summary>
    public static string FileName(HttpResponseMessage response, string url)
    {
        var disposition = response.Content.Headers.ContentDisposition;
        var name = disposition?.FileNameStar is { Length: > 0 } star ? star : disposition?.FileName?.Trim('"');
        if (string.IsNullOrWhiteSpace(name) && Uri.TryCreate(url, UriKind.Absolute, out var uri)) name = uri.Segments[^1].Trim('/') is { Length: > 0 } last ? Uri.UnescapeDataString(last) : uri.Host;
        return CleanName(name ?? "");
    }

    /// <summary>Without what Windows doesn't allow in a name, or anything that could lead to another folder.</summary>
    public static string CleanName(string name)
    {
        name = new string([.. name.Select(c => c < ' ' || "<>:\"/\\|?*".Contains(c) ? '_' : c)]).Trim().TrimStart('.').TrimEnd('.', ' ');
        // The names of devices, whatever comes after the first dot.
        if (name.Split('.')[0].TrimEnd().ToUpperInvariant() is "CON" or "PRN" or "AUX" or "NUL" or ['C', 'O', 'M', >= '0' and <= '9'] or ['L', 'P', 'T', >= '0' and <= '9']) name = "_" + name;
        if (name.Length > 200) name = name[..(200 - Math.Min(20, Path.GetExtension(name).Length))] + (Path.GetExtension(name) is { Length: <= 20 } type ? type : "");
        return name.Length == 0 ? "Download" : name;
    }

    /// <summary>The Referer from one page to an address, under the usual policy: whole on the same site, only the site across sites, and nothing from
    /// HTTPS to HTTP.</summary>
    public static string? Referrer(string? source, string target)
    {
        if (!Uri.TryCreate(source, UriKind.Absolute, out var from) || !Uri.TryCreate(target, UriKind.Absolute, out var to) || from.Scheme is not ("http" or "https")) return null;
        if (from.Scheme == "https" && to.Scheme != "https") return null;
        var same = from.Scheme == to.Scheme && from.Host == to.Host && from.Port == to.Port;
        return same ? from.GetComponents(UriComponents.HttpRequestUrl, UriFormat.UriEscaped) : from.GetComponents(UriComponents.SchemeAndServer, UriFormat.UriEscaped) + "/";
    }
}

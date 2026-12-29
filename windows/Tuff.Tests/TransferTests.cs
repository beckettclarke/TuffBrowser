using System.Net;
using System.Security.Cryptography;
using System.Text.Json;

/// <summary>The multi-connection engine against a server on this computer.</summary>
public sealed class TransferTests : IDisposable
{
    private readonly string _folder = Directory.CreateTempSubdirectory("tuff").FullName;
    private readonly HttpListener _server = new();
    private readonly string _url;
    private readonly byte[] _file = RandomNumberGenerator.GetBytes(9_000_000);
    private int _requests, _slow;
    private bool _ranges = true;
    private string _tag = "\"one\"", _seenCookie = "";

    public TransferTests()
    {
        using (var socket = new System.Net.Sockets.TcpListener(IPAddress.Loopback, 0)) { socket.Start(); _url = $"http://localhost:{((IPEndPoint)socket.LocalEndpoint).Port}/"; }
        _server.Prefixes.Add(_url);
        _server.Start();
        _ = Task.Run(async () => { while (_server.IsListening) { try { var c = await _server.GetContextAsync(); _ = Task.Run(() => Answer(c)); } catch (Exception) { return; } } });
    }

    public void Dispose() { _server.Close(); Directory.Delete(_folder, true); }

    private async Task Answer(HttpListenerContext context)
    {
        Interlocked.Increment(ref _requests);
        var response = context.Response;
        _seenCookie = context.Request.Headers["Cookie"] ?? "";
        try
        {
            if (context.Request.Url!.AbsolutePath == "/moved") { response.Redirect(_url + "file.bin"); response.Close(); return; }
            response.Headers["ETag"] = _tag;
            var (from, to) = (0, _file.Length - 1);
            if (_ranges && context.Request.Headers["Range"] is { } range && (context.Request.Headers["If-Range"] is not { } known || known == _tag))
            {
                var parts = range["bytes=".Length..].Split('-');
                from = int.Parse(parts[0]);
                if (parts[1].Length > 0) to = int.Parse(parts[1]);
                response.StatusCode = 206;
                response.Headers["Content-Range"] = $"bytes {from}-{to}/{_file.Length}";
            }
            response.ContentLength64 = to - from + 1;
            for (var at = from; at <= to; at += 65536)
            {
                await response.OutputStream.WriteAsync(_file.AsMemory(at, Math.Min(65536, to - at + 1)));
                if (_slow > 0) await Task.Delay(_slow);
            }
            response.Close();
        }
        catch (Exception) { response.Abort(); }
    }

    private (HttpTransfer Transfer, Task<string?> End) Make(TransferState state, bool mustConfirm = false, Action? confirmed = null)
    {
        var end = new TaskCompletionSource<string?>();
        var transfer = new HttpTransfer(state, 6)
        {
            Cookies = _ => Task.FromResult<string?>("a=b"), Decide = (name, _) => Task.FromResult<string?>(Path.Combine(_folder, name)),
            MustConfirm = mustConfirm, Confirmed = confirmed, Finished = why => end.TrySetResult(why),
        };
        return (transfer, end.Task.WaitAsync(TimeSpan.FromSeconds(30)));
    }

    private void Same(string name)
    {
        Assert.Equal(SHA256.HashData(_file), SHA256.HashData(File.ReadAllBytes(Path.Combine(_folder, name))));
        Assert.Empty(Directory.GetFiles(_folder, "*.tuffpart"));
    }

    [Fact]
    public async Task SeveralConnectionsBringOneFile()
    {
        var (transfer, end) = Make(new() { Url = _url + "moved" });
        transfer.Start();
        Assert.Null(await end);
        Same("moved");
        Assert.True(_requests > 3);
        Assert.Equal("a=b", _seenCookie);
    }

    [Fact]
    public async Task WithoutRangesOneConnectionDoes()
    {
        _ranges = false;
        var (transfer, end) = Make(new() { Url = _url + "file.bin" });
        transfer.Start();
        Assert.Null(await end);
        Same("file.bin");
        Assert.Equal(1, _requests);
    }

    [Theory, InlineData(false), InlineData(true)]
    public async Task APausedOneCarriesOnEvenFromSavedState(bool changed)
    {
        _slow = 20;
        var (transfer, _) = Make(new() { Url = _url + "file.bin" });
        transfer.Start();
        while (transfer.Progress.Received < 1_000_000) await Task.Delay(10);
        var state = transfer.Pause();
        Assert.InRange(state.Received, 1_000_000, _file.Length - 1);
        Assert.NotNull(state.PartPath);
        _slow = 0;
        // A new version of the file starts over instead of being mixed with the old one.
        if (changed) { RandomNumberGenerator.Fill(_file); _tag = "\"two\""; }
        var (again, end) = Make(JsonSerializer.Deserialize<TransferState>(JsonSerializer.Serialize(state))!);
        again.Start();
        Assert.Null(await end);
        Same("file.bin");
    }

    [Fact]
    public async Task TakingOverNeedsARangeOfTheSameFile()
    {
        var confirmed = false;
        var state = new TransferState { Url = _url + "file.bin", Total = 123, Destination = Path.Combine(_folder, "x"), PartPath = Path.Combine(_folder, "x.tuffpart") };
        var (wrong, end) = Make(state, true, () => confirmed = true);
        wrong.Start();
        Assert.NotNull(await end);
        Assert.False(confirmed);
        wrong.Cancel();
        state.Total = _file.Length;
        var (right, done) = Make(state, true, () => confirmed = true);
        right.Start();
        Assert.Null(await done);
        Assert.True(confirmed);
        Same("x");
    }

    [Theory]
    [InlineData("../../evil.exe", "_.._evil.exe"), InlineData("CON?.txt", "CON_.txt"), InlineData("  ..", "Download"), InlineData("ok.pdf", "ok.pdf"), InlineData("con.txt", "_con.txt"), InlineData("COM1", "_COM1"), InlineData("Computer.txt", "Computer.txt"), InlineData("a\nb:c", "a_b_c")]
    public void NamesAreSafe(string given, string expected) => Assert.Equal(expected, HttpTransfer.CleanName(given));

    [Fact]
    public void ReferrersFollowTheUsualPolicy()
    {
        Assert.Equal("https://a.example/x?y", HttpTransfer.Referrer("https://a.example/x?y#z", "https://a.example/f"));
        Assert.Equal("https://a.example/", HttpTransfer.Referrer("https://a.example/x?y", "https://b.example/f"));
        Assert.Null(HttpTransfer.Referrer("https://a.example/x", "http://a.example/f"));
        Assert.Null(HttpTransfer.Referrer("tuff://downloads", "http://a.example/f"));
    }
}

using System.Collections.Concurrent;
using System.Diagnostics;
using System.Text;
using System.Text.Json;
using System.Text.Json.Nodes;

namespace Tuff.Model;

public sealed class CoreException(string message) : Exception(message);

/// <summary>Talks to tuff-core over its pipes: a line of JSON each way (core/Sources/Tuff/Host/CoreServer.swift). If the core
/// stops, it is started again and what it was told about the app (`Replay`) is said again; questions that were waiting fail.</summary>
public sealed class CoreClient : IDisposable
{
    private readonly string _program, _dataFolder, _cacheFolder, _mode;
    private readonly Action<Action> _onUi;
    private readonly ConcurrentDictionary<int, TaskCompletionSource<JsonNode?>> _waiting = new();
    private readonly object _writing = new();
    private Process? _process;
    private int _nextId, _crashes;
    private DateTime _started;
    private volatile bool _closing;

    /// <summary>Something the core says by itself. On the UI thread.</summary>
    public event Action<string, JsonObject>? Event;
    /// <summary>The core was started again: it knows nothing of the app yet. On the UI thread.</summary>
    public event Action? Restarted;
    public event Action<string>? Log;
    public bool IsRunning => _process is { HasExited: false };
    /// <summary>0 when it isn't running.</summary>
    public int ProcessId => _process is { HasExited: false } process ? process.Id : 0;

    public CoreClient(string program, string dataFolder, string cacheFolder, Action<Action> onUi, string mode = "")
    {
        (_program, _dataFolder, _cacheFolder, _onUi, _mode) = (program, dataFolder, cacheFolder, onUi, mode);
    }

    public bool Start()
    {
        var info = new ProcessStartInfo(_program, _mode)
        {
            UseShellExecute = false, CreateNoWindow = true,
            RedirectStandardInput = true, RedirectStandardOutput = true, RedirectStandardError = true,
            StandardInputEncoding = new UTF8Encoding(false), StandardOutputEncoding = new UTF8Encoding(false), StandardErrorEncoding = new UTF8Encoding(false),
        };
        info.Environment["TUFF_DATA_DIR"] = _dataFolder;
        info.Environment["TUFF_CACHE_DIR"] = _cacheFolder;
        try { _process = Process.Start(info); }
        catch (Exception e) when (e is System.ComponentModel.Win32Exception or FileNotFoundException or InvalidOperationException)
        {
            Log?.Invoke($"tuff-core couldn’t start: {e.Message}");
            return false;
        }
        if (_process is not { } process) return false;
        _started = DateTime.UtcNow;
        new Thread(() => Read(process)) { IsBackground = true, Name = "tuff-core" }.Start();
        process.ErrorDataReceived += (_, e) => { if (e.Data is { Length: > 0 } line) Log?.Invoke(line); };
        process.BeginErrorReadLine();
        return true;
    }

    private void Read(Process process)
    {
        try
        {
            while (process.StandardOutput.ReadLine() is { } line) Receive(line);
        }
        catch (IOException) { }
        foreach (var id in _waiting.Keys)
            if (_waiting.TryRemove(id, out var waiting)) waiting.TrySetException(new CoreException("tuff-core stopped"));
        if (_closing) return;
        Log?.Invoke("tuff-core stopped");
        // One that keeps failing as it starts isn't started for ever.
        _crashes = DateTime.UtcNow - _started > TimeSpan.FromMinutes(1) ? 0 : _crashes + 1;
        if (_crashes >= 3) return;
        Thread.Sleep(200 * (_crashes + 1));
        if (!_closing && Start()) _onUi(() => Restarted?.Invoke());
    }

    private void Receive(string line)
    {
        JsonObject? message;
        try { message = JsonNode.Parse(line) as JsonObject; }
        catch (JsonException) { return; }
        if (message is null) return;
        if (message["event"]?.GetValue<string>() is { } name)
        {
            var data = message["data"] as JsonObject ?? [];
            _onUi(() => Event?.Invoke(name, data));
            return;
        }
        if (message["id"]?.GetValue<int>() is not { } id || !_waiting.TryRemove(id, out var waiting)) return;
        if (message["error"]?.GetValue<string>() is { } error) waiting.TrySetException(new CoreException(error));
        else waiting.TrySetResult(message["result"]);
    }

    /// <summary>Asks and waits for the answer. Throws `CoreException` when the core can't do it, or isn't there.</summary>
    public Task<JsonNode?> Ask(string method, JsonObject? parameters = null)
    {
        var id = Interlocked.Increment(ref _nextId);
        var waiting = new TaskCompletionSource<JsonNode?>(TaskCreationOptions.RunContinuationsAsynchronously);
        _waiting[id] = waiting;
        if (!Write(new JsonObject { ["id"] = id, ["method"] = method, ["params"] = parameters }) && _waiting.TryRemove(id, out _))
            waiting.TrySetException(new CoreException("tuff-core isn’t running"));
        return waiting.Task;
    }

    /// <summary>The answer, or null when there was none to be had.</summary>
    public async Task<JsonNode?> Try(string method, JsonObject? parameters = null)
    {
        try { return await Ask(method, parameters); }
        catch (CoreException e) { Log?.Invoke($"{method}: {e.Message}"); return null; }
    }

    /// <summary>Tells the core something, with no answer.</summary>
    public void Tell(string method, JsonObject? parameters = null) => Write(new JsonObject { ["method"] = method, ["params"] = parameters });

    private bool Write(JsonObject message)
    {
        if (_process is not { HasExited: false } process) return false;
        var line = message.ToJsonString();
        lock (_writing)
        {
            try
            {
                process.StandardInput.Write(line);
                process.StandardInput.Write('\n');
                process.StandardInput.Flush();
                return true;
            }
            catch (IOException) { return false; }
            catch (InvalidOperationException) { return false; }
        }
    }

    /// <summary>Closes the pipe, which has the core save and leave, and waits a moment for it.</summary>
    public void Dispose()
    {
        _closing = true;
        if (_process is not { } process) return;
        try
        {
            process.StandardInput.Close();
            if (!process.WaitForExit(3000)) process.Kill();
        }
        catch (Exception e) when (e is IOException or InvalidOperationException) { }
    }
}

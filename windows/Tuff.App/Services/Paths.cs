namespace Tuff;

/// <summary>Where Tuff keeps things. `TUFF_DATA_DIR` moves all of it, for tests and trying a build beside the real one.</summary>
public static class Paths
{
#if DEBUG
    private const string Name = "Tuff (Debug)";
#else
    private const string Name = "Tuff";
#endif
    private static readonly string? s_override = Environment.GetEnvironmentVariable("TUFF_DATA_DIR") is { Length: > 0 } dir ? Path.GetFullPath(dir) : null;
    private static string Local => Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), Name);

    public static string Data { get; } = Make(s_override ?? Path.Combine(Local, "Data"));
    public static string Cache { get; } = Make(s_override is { } dir ? Path.Combine(dir, "Cache") : Path.Combine(Local, "Cache"));
    /// <summary>WebView2's profiles: cookies, site storage, extensions.</summary>
    public static string Browser { get; } = Path.Combine(Data, "Browser");
    /// <summary>Copies made to open in another app. Emptied whenever Tuff starts.</summary>
    public static string Opened { get; } = Path.Combine(Cache, "Opened");
    public static string Log { get; } = Path.Combine(Cache, "tuff.log");
    public static string Beside(string file) => Path.Combine(AppContext.BaseDirectory, file);

    private static string Make(string path) { Directory.CreateDirectory(path); return path; }
}

/// <summary>Notes for finding out what went wrong: this run's and the one before's, in the cache folder, and to the console in debug scripts.</summary>
public static class Log
{
    private static readonly object s_lock = new();
    private static readonly StreamWriter? s_file = Open();

    private static StreamWriter? Open()
    {
        try
        {
            if (File.Exists(Paths.Log)) File.Move(Paths.Log, Path.ChangeExtension(Paths.Log, ".last.log"), overwrite: true);
            return new StreamWriter(Paths.Log, append: false) { AutoFlush = true };
        }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException) { return null; }
    }

    public static void Write(string message)
    {
        lock (s_lock) s_file?.WriteLine($"{DateTime.Now:HH:mm:ss.fff} {message}");
        System.Diagnostics.Debug.WriteLine(message);
    }
}

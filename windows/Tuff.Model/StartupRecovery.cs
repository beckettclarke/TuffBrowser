namespace Tuff.Model;

/// <summary>A mark that's there only while Tuff starts, so that it knows when it didn't get through that the last times. The Mac's
/// App/StartupRecovery.swift.</summary>
public sealed class StartupRecovery(string folder)
{
    private readonly string _mark = Path.Combine(folder, "startup-in-progress");

    /// <summary>How many starts in a row ended early.</summary>
    public int Interruptions { get; private set; }
    /// <summary>Tabs wait to be picked, and extensions stay off.</summary>
    public bool ShouldRecover => Interruptions >= 2;
    /// <summary>Even that didn't work, so the session isn't touched at all.</summary>
    public bool BypassesSession => Interruptions >= 3;

    public void Begin()
    {
        try { Interruptions = File.Exists(_mark) && File.ReadAllBytes(_mark) is [var count, ..] ? Math.Min(3, (int)count) : 0; }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException) { Interruptions = 0; }
        try { File.WriteAllBytes(_mark, [(byte)(Interruptions + 1)]); }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException) { }
    }

    /// <summary>Tuff is up, or was closed properly.</summary>
    public void Finish()
    {
        try { File.Delete(_mark); }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException) { }
    }
}

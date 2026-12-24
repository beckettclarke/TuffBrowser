using Microsoft.UI.Dispatching;
using Microsoft.UI.Xaml;
using Microsoft.Windows.AppLifecycle;
using Velopack;
using Windows.ApplicationModel.Activation;

namespace Tuff;

public static class Program
{
    /// <summary>Links and files Tuff was started with.</summary>
    public static string[] Opened { get; private set; } = [];

    [STAThread]
    public static void Main(string[] args)
    {
        // First of all: the installer runs Tuff to tell it what it did, and those runs end here.
        VelopackApp.Build().SetAutoApplyOnStartup(false).OnBeforeUninstallFastCallback(_ => { DefaultBrowser.Forget(); WebApps.RemoveShortcuts(); }).Run();
        // Started by the Tuff before this one, as it left: its windows, its core and its browser finish first.
        if (args is ["--after", var process, ..])
        {
            try { using var old = System.Diagnostics.Process.GetProcessById(int.Parse(process)); old.WaitForExit(30_000); }
            catch (Exception e) when (e is ArgumentException or FormatException or InvalidOperationException) { }
            args = args[2..];
        }
        Opened = args;
        AppDomain.CurrentDomain.UnhandledException += (_, e) => Log.Write($"Unhandled: {e.ExceptionObject}");
        WinRT.ComWrappersSupport.InitializeComWrappers();
        // One Tuff per data folder: a second start hands its links to the first.
        var instance = AppInstance.FindOrRegisterForKey("tuff:" + Paths.Data.ToLowerInvariant().Replace('\\', '/'));
        if (!instance.IsCurrent)
        {
            LinkRoutes.TellSender();
            var data = AppInstance.GetCurrent().GetActivatedEventArgs();
            Task.Run(() => instance.RedirectActivationToAsync(data).AsTask()).Wait();
            return;
        }
        instance.Activated += (_, e) => App.OnUi(() => App.Reactivate(Arguments(e)));
        Backups.ApplyPending();
        Application.Start(start =>
        {
            SynchronizationContext.SetSynchronizationContext(new UiContext(DispatcherQueue.GetForCurrentThread()));
            new App();
        });
    }

    /// <summary>Carries on what was waiting on the UI thread. WinUI's own ends Tuff when an `async void` method throws, with every tab; this notes it instead.</summary>
    private sealed class UiContext(DispatcherQueue queue) : SynchronizationContext
    {
        public override void Post(SendOrPostCallback call, object? state) => queue.TryEnqueue(() =>
        {
            SetSynchronizationContext(this);
            try { call(state); }
            catch (Exception e) { Log.Write($"Unhandled: {e}"); }
        });
        public override void Send(SendOrPostCallback call, object? state) => throw new NotSupportedException();
        public override SynchronizationContext CreateCopy() => this;
    }

    private static string[] Arguments(AppActivationArguments e) => e.Data switch
    {
        ILaunchActivatedEventArgs launch => Split(launch.Arguments),
        IProtocolActivatedEventArgs link => [link.Uri.AbsoluteUri],
        IFileActivatedEventArgs files => [.. files.Files.Select(f => f.Path)],
        _ => [],
    };

    /// <summary>A command line's parts, without the program's own path.</summary>
    private static string[] Split(string line)
    {
        List<string> parts = [];
        var part = new System.Text.StringBuilder();
        var quoted = false;
        foreach (var c in line + " ")
        {
            if (c == '"') quoted = !quoted;
            else if (c == ' ' && !quoted) { if (part.Length > 0) parts.Add(part.ToString()); part.Clear(); }
            else part.Append(c);
        }
        return [.. parts.Where(p => !p.EndsWith("Tuff.exe", StringComparison.OrdinalIgnoreCase) && !p.EndsWith("Tuff.dll", StringComparison.OrdinalIgnoreCase))];
    }
}

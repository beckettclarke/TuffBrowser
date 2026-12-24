using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Tuff.Model;

namespace Tuff;

// Backup & Restore: everything Tuff keeps, in one file the user chooses the contents of (Settings/BackupSettings.swift).
public sealed partial class SettingsWindow
{
    private readonly HashSet<BackupItem> _backUp = [.. BackupItems.All];
    private bool _protect = true, _packing;
    private (string Title, string Said, string? File)? _packed;

    private OpenedBackup? _backup;
    private string _backupName = "";
    private string? _restoreError;
    private HashSet<BackupItem> _restore = [];
    private readonly Dictionary<Guid, Guid> _profileChoices = [];

    private void BackupAndRestore()
    {
        AutomaticGroup();

        // Open tabs go with their spaces.
        FrameworkElement Item(BackupItem item, string detail, HashSet<BackupItem> chosen, Action<bool>? changed = null)
        {
            var blocked = item == BackupItem.Tabs && !chosen.Contains(BackupItem.Spaces);
            var row = Told(item.Title(), detail, chosen.Contains(item) && !blocked, on =>
            {
                if (on) chosen.Add(item); else chosen.Remove(item);
                if (!chosen.Contains(BackupItem.Spaces)) chosen.Remove(BackupItem.Tabs);
                changed?.Invoke(on);
                Again();
            });
            ((ToggleSwitch)row.Children[^1]).IsEnabled = !blocked;
            row.Opacity = blocked ? 0.5 : 1;
            return row;
        }

        var count = _backUp.Count(i => i != BackupItem.Tabs || _backUp.Contains(BackupItem.Spaces));
        var go = Button("Back Up…", () => _ = BackUp());
        go.IsEnabled = count > 0 && !_packing;
        Group("Back up",
            [Row("Include", $"{count} of {BackupItems.All.Length} selected", Views.Row(8, Button("All", () => { _backUp.UnionWith(BackupItems.All); Again(); }), Button("None", () => { _backUp.Clear(); Again(); }))),
            .. BackupItems.All.Select(item => Item(item, item.IsSensitive() ? item.Detail() + " Keep the file safe." : item.Detail(), _backUp, _ => _packed = null)),
            Told("Protect with a password", _backUp.Any(i => i.IsSensitive()) && !_protect ? "Passwords and cookies would be readable by anyone who gets the file." : "Encrypts the file. Without the password it can’t be opened.", _protect, on => { _protect = on; Again(); }),
            _packing ? Row("Backing up…", "Packing everything into one file.", new ProgressRing { Width = 18, Height = 18 })
                : _packed is { } done ? Row(done.Title, done.Said, done.File is { } file ? Views.Row(8, Button("Show in Folder", () => Downloads.Reveal(file)), Button("Back Up Again", () => { _packed = null; Again(); })) : Button("Try Again", () => { _packed = null; Again(); }))
                : Row("Ready to back up", count == 0 ? "Turn on something to back up." : null, go)]);
        Footer("Not included: downloaded files, what extensions keep inside pages (a password manager’s vault, say), site storage other than cookies, and your Sync sign-in.");

        if (_backup is not { } backup)
        {
            Group("Restore", Row("Restore from a backup", "Choose a .tuffbackup file, from Tuff on Windows or on a Mac.", Button("Choose File…", () => _ = ChooseBackup())));
            Footer(_restoreError ?? "Restoring replaces what you pick with what is in the backup, then restarts Tuff.");
            return;
        }
        var mapping = Backups.Missing(backup, _restore, _profileChoices);
        List<FrameworkElement> rows =
        [
            Row(_backupName, $"Made {When(backup.Manifest.Date)}{(backup.Manifest.AppVersion.Length > 0 ? $" with Tuff {backup.Manifest.AppVersion}" : "")}", Button("Close", CloseBackup)),
            .. backup.Manifest.Holds.Select(item => Item(item, backup.Manifest.Summaries.GetValueOrDefault(item.Id()) ?? item.Detail(), _restore, _ => { if (item == BackupItem.Spaces) _profileChoices.Clear(); })),
        ];
        if (mapping is not null)
        {
            rows.Add(Row(mapping.KeepsLocal ? "Keep data from this PC" : "Bring in data from the backup",
                mapping.KeepsLocal ? $"Choose which restored profiles will receive the {mapping.DataNames} you’re keeping on this PC." : $"Choose which profiles on this PC will receive the backup’s {mapping.DataNames}.", new Border()));
            foreach (var source in mapping.Sources)
            {
                var box = new ComboBox { MinWidth = 170, FontSize = 13, CornerRadius = new CornerRadius(8), PlaceholderText = "Choose a profile…" };
                foreach (var one in mapping.Destinations) box.Items.Add(ProfileMapping.Label(one, mapping.Destinations));
                box.SelectedIndex = mapping.Map.TryGetValue(source.Id, out var to) ? Array.FindIndex(mapping.Destinations, d => d.Id == to) : -1;
                box.SelectionChanged += (_, _) => { if (box.SelectedIndex >= 0) { _profileChoices[source.Id] = mapping.Destinations[box.SelectedIndex].Id; Again(); } };
                rows.Add(Row(ProfileMapping.Label(source, mapping.Sources), null, box));
            }
        }
        var restore = Button("Restore…", () => _ = Restore(backup, mapping), danger: true);
        restore.IsEnabled = _restore.Count > 0 && mapping?.IsComplete != false;
        rows.Add(Row("Ready to restore", _restore.Count == 0 ? "Turn on something to restore." : null, restore));
        Group("Restore", [.. rows]);
        if (_restoreError is { } error) Footer(error);
    }

    private void Footer(string text) => _page.Children.Add(Views.Text(text, 12, _theme.Ink(0.55), wrap: true).At(left: 4, top: -10));

    private void AutomaticGroup()
    {
        var backups = App.AutomaticBackups;
        var box = new ComboBox { MinWidth = 150, FontSize = 13, CornerRadius = new CornerRadius(8) };
        foreach (var one in Enum.GetValues<BackupFrequency>()) box.Items.Add(one.ToString());
        box.SelectedIndex = (int)backups.Frequency;
        box.SelectionChanged += (_, _) => { backups.Frequency = (BackupFrequency)box.SelectedIndex; Again(); };
        Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(box, "Schedule");
        var schedule = Row("Schedule", "Missed backups run the next time Tuff opens.", box);
        void Redraw() { if (_section == "backup") Again(); }
        schedule.Loaded += (_, _) => backups.Changed += Redraw;
        schedule.Unloaded += (_, _) => backups.Changed -= Redraw;
        var last = backups.Last;
        Group("Automatic backups", schedule,
            last is null && backups.Frequency == BackupFrequency.Off ? null : Row(backups.IsWorking ? "Backing up…" : "Last automatic backup", last is null ? "No copies yet" : When(last),
                last is null ? new Border() : Button("Show in Folder", () => Downloads.Reveal(AutomaticBackupFiles.Copies(AutomaticBackups.Folder)[0].Path))),
            backups.Failure is { } failure ? Row("Automatic backup failed", failure, Button("Retry", () => _ = backups.RunIfDue())) : null);
        Footer("While Tuff is open, it keeps the latest seven copies on this PC. These files are unencrypted and include settings, spaces, open tabs and bookmarks. Passwords, cookies and history are excluded.");
    }

    private static string When(DateTimeOffset? at) => at?.LocalDateTime is { } then ? $"{then:d MMM yyyy}, {then:t}" : "";

    private void CloseBackup()
    {
        _backup?.Discard();
        (_backup, _restoreError) = (null, null);
        if (_section == "backup") Again();
    }

    private async Task BackUp()
    {
        HashSet<BackupItem> items = [.. _backUp];
        if (await Pickers.Save(this, $"Tuff Backup {DateTime.Now:yyyy-MM-dd}.tuffbackup") is not { } path) return;
        string? password = null;
        if (!_protect && items.Any(i => i.IsSensitive()))
        {
            var answer = await _prompts.Ask(new Prompt
            {
                Symbol = "lock.open.fill", SymbolColor = Theme.Orange, Title = "Create an unencrypted backup?", Message = "Anyone who gets this file can read the credentials below and sign in to your accounts.",
                Items = [.. BackupItems.All.Where(i => items.Contains(i) && i.IsSensitive()).Select(i => (i.Symbol(), i.Title()))], Note = "Protecting the backup with a password encrypts the entire file with AES-256.",
                Confirm = "Set Password…", Alternate = "Back Up Unencrypted",
            });
            if (!answer.Confirmed && !answer.Alternate) return;
            _protect = answer.Confirmed;
        }
        if (_protect && (password = await NewPassword()) is null) return;
        await Pack(items, path, password);
    }

    /// <summary>Also for debug scripts, which can't use the file picker.</summary>
    public async Task Pack(HashSet<BackupItem> items, string path, string? password)
    {
        _packing = true;
        if (_section == "backup") Again();
        try
        {
            await Backups.Create(items, path, password);
            _packed = ("Backup saved", Path.GetFileName(path), path);
        }
        catch (Exception e) { Log.Write($"Backup: {e}"); _packed = ("Couldn’t back up", e.Message, null); }
        _packing = false;
        if (_section == "backup") Again();
    }

    private async Task<string?> NewPassword()
    {
        string? note = null;
        while (true)
        {
            var result = await _prompts.Ask(new Prompt
            {
                Symbol = "lock.fill", Title = "Protect the backup", Message = "Choose a password for the file. Tuff can’t recover it: without it, nobody can open the backup.", Note = note,
                Confirm = "Protect", Fields = [new("Password", Secure: true), new("Repeat password", Secure: true)],
            });
            if (!result.Confirmed) return null;
            if (result.Fields[0].Length == 0) note = "Type a password.";
            else if (result.Fields[0] != result.Fields[1]) note = "The two passwords don’t match.";
            else return result.Fields[0];
        }
    }

    private async Task ChooseBackup() { if (await Pickers.Open(this, ".tuffbackup", ".zip") is { } path) await OpenBackup(path); }

    /// <summary>Asks for its password if it has one, and shows what's in it.</summary>
    public async Task OpenBackup(string path)
    {
        try
        {
            var data = await File.ReadAllBytesAsync(path);
            string? password = null, note = null;
            while (true)
            {
                if (BackupCrypto.IsProtected(data))
                {
                    var result = await _prompts.Ask(new Prompt { Symbol = "lock.fill", Title = "Enter the password", Subtitle = Path.GetFileName(path), Note = note, Confirm = "Open", Fields = [new("Password", Secure: true)] });
                    if (!result.Confirmed) return;
                    password = result.Fields[0];
                }
                try
                {
                    var backup = await Task.Run(() => OpenedBackup.Open(data, password));
                    _backup?.Discard();
                    _profileChoices.Clear();
                    (_backup, _backupName, _restore, _restoreError) = (backup, Path.GetFileNameWithoutExtension(path), [.. backup.Manifest.Holds], null);
                    break;
                }
                catch (BackupException e) when (e.IsWrongPassword) { note = e.Message; }
            }
        }
        catch (Exception e) when (e is BackupException or IOException or UnauthorizedAccessException) { _restoreError = e.Message; }
        if (_section == "backup") Again();
    }

    private async Task Restore(OpenedBackup backup, ProfileMapping? mapping)
    {
        List<(string, string)> changes = [.. BackupItems.All.Where(_restore.Contains).Select(i => (i.Symbol(), i.Title()))];
        List<string> notes = [];
        if (mapping is not null)
        {
            notes.Add($"Tuff will move {mapping.DataNames} {(mapping.KeepsLocal ? "from this PC to the restored profiles" : "from the backup to this PC")}. Profiles sent to the same destination will share that data.");
            foreach (var source in mapping.Sources) changes.Add(("person.2", $"{ProfileMapping.Label(source, mapping.Sources)} → {mapping.DestinationLabel(mapping.Map[source.Id])}"));
        }
        if (_restore.Contains(BackupItem.Cookies)) notes.Add("Your current cookies are replaced and can’t be brought back.");
        if (!await _prompts.Present(new Prompt
        {
            Symbol = "arrow.counterclockwise", SymbolColor = Theme.Orange, Title = "Restore from this backup?", Subtitle = _backupName,
            Message = "Tuff replaces the following with what is in the backup, then restarts. Files it replaces are kept in a “Before Restore” folder in Tuff’s data folder until your next restore.",
            Items = [.. changes], Note = notes.Count > 0 ? string.Join(" ", notes) : null, Confirm = "Restore & Restart", Destructive = true,
        })) return;
        try
        {
            await Backups.Stage(backup, _restore, mapping);
            _backup = null;
            backup.Discard();
            Backups.Relaunch("to restore a backup");
        }
        catch (Exception e)
        {
            Log.Write($"Backup: {e}");
            _restoreError = $"Couldn’t prepare the restore: {e.Message}";
            Again();
        }
    }
}

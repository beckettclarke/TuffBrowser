namespace Tuff.Model;

public enum TaskKind { Tab, Extension, Browser }
public enum TaskColumn { Name, Memory, Cpu, Pid }

/// <summary>A row of the task manager. `Cpu` is of the whole PC, as Windows' own Task Manager counts.</summary>
public sealed record TaskEntry(string Id, TaskKind Kind, string Title, string Subtitle, int Pid, long Memory, double Cpu)
{
    public bool IsShared { get; init; }
    public bool IsPrivate { get; init; }
    public string? IconUrl { get; init; }
    public string Symbol { get; init; } = "globe";
}

/// <summary>What the task manager shows of what's running, and in what order (the Mac's TaskManagerModel).</summary>
public static class TaskList
{
    public static List<TaskEntry> Show(IEnumerable<TaskEntry> all, TaskKind? kind, string search, TaskColumn by, bool ascending)
    {
        var words = search.Trim();
        bool Has(string text) => text.Contains(words, StringComparison.CurrentCultureIgnoreCase);
        var shown = all.Where(t => (kind is null || t.Kind == kind) && (words.Length == 0 || Has(t.Title) || Has(t.Subtitle) || Has(t.Pid.ToString()))).ToList();
        int Name(TaskEntry a, TaskEntry b) => string.Compare(a.Title, b.Title, StringComparison.CurrentCultureIgnoreCase);
        // To a tenth, as it's shown: rows that look the same are then ordered by memory.
        double Cpu(TaskEntry t) => Math.Round(t.Cpu, 1);
        shown.Sort((a, b) =>
        {
            var order = by switch
            {
                TaskColumn.Name => Name(a, b),
                TaskColumn.Memory => a.Memory.CompareTo(b.Memory),
                TaskColumn.Cpu => Cpu(a) != Cpu(b) ? Cpu(a).CompareTo(Cpu(b)) : a.Memory.CompareTo(b.Memory),
                _ => a.Pid.CompareTo(b.Pid),
            };
            if (order == 0) order = Name(a, b);
            if (order == 0) order = string.CompareOrdinal(a.Id, b.Id);  // The same twice doesn't trade places.
            return ascending ? order : -order;
        });
        return shown;
    }

    /// <summary>A process several tabs share counts once.</summary>
    public static long Memory(IEnumerable<TaskEntry> all, TaskKind? kind = null) => all.Where(t => kind is null || t.Kind == kind).DistinctBy(t => t.Pid).Sum(t => t.Memory);
    public static double Cpu(IEnumerable<TaskEntry> all) => all.DistinctBy(t => t.Pid).Sum(t => t.Cpu);

    public static string Size(long bytes) => (bytes / 1048576.0) switch
    {
        >= 1024 and var mb => $"{mb / 1024:0.00} GB",
        >= 100 and var mb => $"{mb:0} MB",
        >= 1 and var mb => $"{mb:0.0} MB",
        _ => bytes == 0 ? "0 MB" : $"{bytes / 1024.0:0} KB",
    };
}

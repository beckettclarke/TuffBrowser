using Tuff.Model;

namespace Tuff.Tests;

public sealed class TaskTests
{
    private static readonly TaskEntry[] s_all =
    [
        new("browser", TaskKind.Browser, "Tuff Browser", "Main process", 10, 300 << 20, 1),
        new("tab:a", TaskKind.Tab, "News", "news.example · Home", 20, 200 << 20, 0.51),
        new("tab:b", TaskKind.Tab, "Aardvarks", "news.example · Home", 20, 200 << 20, 0.51),
        new("ext:30:x", TaskKind.Extension, "Dark Reader", "Extension", 30, 50 << 20, 0.52),
    ];

    private static string Titles(TaskKind? kind = null, string search = "", TaskColumn by = TaskColumn.Memory, bool ascending = false) => string.Join(", ", TaskList.Show(s_all, kind, search, by, ascending).Select(t => t.Title));

    [Fact]
    public void TasksAreFilteredAndSorted()
    {
        Assert.Equal("Tuff Browser, News, Aardvarks, Dark Reader", Titles());
        Assert.Equal("Aardvarks, Dark Reader, News, Tuff Browser", Titles(by: TaskColumn.Name, ascending: true));
        // What's shown as the same share of the processor is ordered by memory.
        Assert.Equal("Tuff Browser, News, Aardvarks, Dark Reader", Titles(by: TaskColumn.Cpu));
        Assert.Equal("News, Aardvarks", Titles(TaskKind.Tab, " NEWS.example "));
        Assert.Equal("Dark Reader", Titles(search: "30"));
    }

    [Fact]
    public void AProcessTabsShareCountsOnce()
    {
        Assert.Equal(550L << 20, TaskList.Memory(s_all));
        Assert.Equal(200L << 20, TaskList.Memory(s_all, TaskKind.Tab));
        Assert.Equal(2.03, TaskList.Cpu(s_all), 5);
        Assert.Equal(("0 MB", "12 KB", "1.5 MB", "300 MB", "2.00 GB"), (TaskList.Size(0), TaskList.Size(12 << 10), TaskList.Size(3 << 19), TaskList.Size(300 << 20), TaskList.Size(2L << 30)));
    }
}

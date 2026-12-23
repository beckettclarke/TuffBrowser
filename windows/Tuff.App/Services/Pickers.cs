using Windows.Storage.Pickers;

namespace Tuff;

/// <summary>Windows' own file pickers, which are the exception to Tuff drawing its own dialogs.</summary>
public static class Pickers
{
    private static T Owned<T>(T picker, MainWindow window)
    {
        WinRT.Interop.InitializeWithWindow.Initialize(picker, window.Handle);
        return picker;
    }

    public static async Task<string?> Save(MainWindow window, string name)
    {
        var type = Path.GetExtension(name) is { Length: > 1 } t ? t : ".bin";
        var picker = Owned(new FileSavePicker { SuggestedFileName = Path.GetFileNameWithoutExtension(name), SuggestedStartLocation = PickerLocationId.Downloads }, window);
        picker.FileTypeChoices.Add(type[1..].ToUpperInvariant(), [type]);
        return (await picker.PickSaveFileAsync())?.Path;
    }

    public static async Task<string?> Open(MainWindow window, params string[] types)
    {
        var picker = Owned(new FileOpenPicker(), window);
        foreach (var type in types.DefaultIfEmpty("*")) picker.FileTypeFilter.Add(type);
        return (await picker.PickSingleFileAsync())?.Path;
    }

    public static async Task<string?> Folder(MainWindow window)
    {
        var picker = Owned(new FolderPicker(), window);
        picker.FileTypeFilter.Add("*");
        return (await picker.PickSingleFolderAsync())?.Path;
    }
}

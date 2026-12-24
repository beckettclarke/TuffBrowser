using Windows.Storage.Pickers;

namespace Tuff;

/// <summary>Windows' own file pickers, which are the exception to Tuff drawing its own dialogs.</summary>
public static class Pickers
{
    private static T Owned<T>(T picker, Microsoft.UI.Xaml.Window window)
    {
        WinRT.Interop.InitializeWithWindow.Initialize(picker, WinRT.Interop.WindowNative.GetWindowHandle(window));
        return picker;
    }

    public static async Task<string?> Save(Microsoft.UI.Xaml.Window window, string name)
    {
        var type = Path.GetExtension(name) is { Length: > 1 } t ? t : ".bin";
        var picker = Owned(new FileSavePicker { SuggestedFileName = Path.GetFileNameWithoutExtension(name), SuggestedStartLocation = PickerLocationId.Downloads }, window);
        picker.FileTypeChoices.Add(type[1..].ToUpperInvariant(), [type]);
        return (await picker.PickSaveFileAsync())?.Path;
    }

    public static async Task<string?> Open(Microsoft.UI.Xaml.Window window, params string[] types)
    {
        var picker = Owned(new FileOpenPicker(), window);
        foreach (var type in types.DefaultIfEmpty("*")) picker.FileTypeFilter.Add(type);
        return (await picker.PickSingleFileAsync())?.Path;
    }

    public static async Task<List<string>> OpenAll(Microsoft.UI.Xaml.Window window, string type)
    {
        var picker = Owned(new FileOpenPicker(), window);
        picker.FileTypeFilter.Add(type);
        return [.. (await picker.PickMultipleFilesAsync()).Select(f => f.Path)];
    }

    public static async Task<string?> Folder(Microsoft.UI.Xaml.Window window)
    {
        var picker = Owned(new FolderPicker(), window);
        picker.FileTypeFilter.Add("*");
        return (await picker.PickSingleFolderAsync())?.Path;
    }
}

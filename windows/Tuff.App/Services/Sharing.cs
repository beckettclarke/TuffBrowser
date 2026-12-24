using System.Runtime.InteropServices;
using Tuff.Model;
using Windows.ApplicationModel.DataTransfer;
using WinRT;

namespace Tuff;

/// <summary>Windows' own share window, for the page showing.</summary>
public static class Sharing
{
    private static readonly Guid s_interop = new("3A3DCD6C-3EAB-43DC-BCDE-45671CE800C8"), s_manager = new("A5CAEE9B-8708-49D1-8D36-67D25A8DA00C");

    /// <summary>`DataTransferManager` for a window: the usual way in is only for apps with a CoreWindow. The two calls of
    /// `IDataTransferManagerInterop` are made by hand, which works however the app is published.</summary>
    public static unsafe void Show(MainWindow window, Tab tab)
    {
        var (url, title) = (new Uri(tab.Url!), tab.DisplayTitle);
        using var factory = ActivationFactory.Get("Windows.ApplicationModel.DataTransfer.DataTransferManager", s_interop);
        var interop = factory.ThisPtr;
        var calls = *(nint**)interop;
        nint found;
        var id = s_manager;
        Marshal.ThrowExceptionForHR(((delegate* unmanaged[Stdcall]<nint, nint, Guid*, nint*, int>)calls[3])(interop, window.Handle, &id, &found));
        var manager = MarshalInterface<DataTransferManager>.FromAbi(found);
        Marshal.Release(found);
        void Asked(DataTransferManager sender, DataRequestedEventArgs e)
        {
            manager.DataRequested -= Asked;
            e.Request.Data.Properties.Title = title;
            e.Request.Data.SetWebLink(url);
            e.Request.Data.SetText(url.AbsoluteUri);
        }
        manager.DataRequested += Asked;
        Marshal.ThrowExceptionForHR(((delegate* unmanaged[Stdcall]<nint, nint, int>)calls[4])(interop, window.Handle));
    }
}

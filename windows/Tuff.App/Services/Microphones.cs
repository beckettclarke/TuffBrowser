using System.Runtime.InteropServices;
using Tuff.Model;
using Windows.Devices.Enumeration;
using Windows.Media.Devices;

namespace Tuff;

/// <summary>The PC's microphones, and listening to one: 16,000 samples a second in one channel, which is what `Whisper` reads. It opens
/// the microphone plainly, so nothing else playing gets quieter.</summary>
public sealed class Microphones
{
    /// <summary>The ones connected, and the one Windows uses.</summary>
    public static async Task<(List<SpeechMicrophone> All, string? Usual)> Connected()
    {
        var all = (await DeviceInformation.FindAllAsync(DeviceClass.AudioCapture)).Where(d => d.IsEnabled).Select(d => new SpeechMicrophone(Endpoint(d.Id), d.Name)).ToList();
        var usual = MediaDevice.GetDefaultAudioCaptureId(AudioDeviceRole.Default);
        return (all, usual is { Length: > 0 } ? Endpoint(usual) : null);
    }

    /// <summary>`\\?\SWD#MMDEVAPI#{0.0.1.00000000}.{…}#{…}` is about the endpoint in its middle.</summary>
    private static string Endpoint(string id) => id.Split('#') is { Length: >= 3 } parts ? parts[2] : id;

    private volatile bool _stops;
    public void Stop() => _stops = true;

    /// <param name="hear">Each tenth of a second. Not on the interface's thread.</param>
    /// <param name="lost">It couldn't be opened, or was unplugged.</param>
    public void Start(string microphone, Action<float[]> hear, Action<Exception> lost) => new Thread(() =>
    {
        try { Listen(microphone, hear); }
        catch (Exception e) when (e is COMException or InvalidCastException or UnauthorizedAccessException or IOException or ArgumentException) { if (!_stops) lost(e); }
    }) { IsBackground = true, Name = "Microphone" }.Start();

    private unsafe void Listen(string microphone, Action<float[]> hear)
    {
        var devices = (IMMDeviceEnumerator)new MMDeviceEnumerator();
        devices.GetDevice(microphone, out var device);
        var kind = typeof(IAudioClient).GUID;
        device.Activate(ref kind, 23, 0, out var activated);
        var client = (IAudioClient)activated;
        const int rate = SpeechPhrases.Rate;
        var format = new WaveFormat { Tag = 3, Channels = 1, Rate = rate, Bytes = rate * 4, Block = 4, Bits = 32 };
        // Shared with other apps, and Windows makes this format of whatever the microphone gives.
        const uint convert = 0x80000000, well = 0x08000000;
        client.Initialize(0, convert | well, 5_000_000, 0, ref format, 0);
        kind = typeof(IAudioCaptureClient).GUID;
        client.GetService(ref kind, out var service);
        var capture = (IAudioCaptureClient)service;
        client.Start();
        try
        {
            var chunk = new List<float>(rate / 5);
            while (!_stops)
            {
                Thread.Sleep(30);
                for (capture.GetNextPacketSize(out var next); next > 0; capture.GetNextPacketSize(out next))
                {
                    capture.GetBuffer(out var data, out var frames, out var flags, out _, out _);
                    // 2: silence, whatever is in the buffer.
                    if ((flags & 2) != 0) chunk.AddRange(new float[frames]); else chunk.AddRange(new ReadOnlySpan<float>((void*)data, (int)frames));
                    capture.ReleaseBuffer(frames);
                }
                if (chunk.Count < rate / 10) continue;
                hear([.. chunk]);
                chunk.Clear();
            }
        }
        finally { try { client.Stop(); } catch (COMException) { } }
    }

    [StructLayout(LayoutKind.Sequential, Pack = 2)]
    private struct WaveFormat { public ushort Tag, Channels; public int Rate, Bytes; public ushort Block, Bits, Extra; }

    [ComImport, Guid("BCDE0395-E52F-467C-8E3D-C4579291692E")]
    private class MMDeviceEnumerator;

    [ComImport, Guid("A95664D2-9614-4F35-A746-DE8DB63617E6"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    private interface IMMDeviceEnumerator
    {
        void EnumAudioEndpoints(int flow, int state, out nint devices);
        void GetDefaultAudioEndpoint(int flow, int role, out IMMDevice device);
        void GetDevice([MarshalAs(UnmanagedType.LPWStr)] string id, out IMMDevice device);
    }

    [ComImport, Guid("D666063F-1587-4E43-81F1-B948E807363F"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    private interface IMMDevice { void Activate(ref Guid kind, int context, nint options, [MarshalAs(UnmanagedType.IUnknown)] out object made); }

    [ComImport, Guid("1CB9AD4C-DBFA-4C32-B178-C2F568A703B2"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    private interface IAudioClient
    {
        void Initialize(int share, uint flags, long buffer, long period, ref WaveFormat format, nint session);
        void GetBufferSize(out uint frames);
        void GetStreamLatency(out long latency);
        void GetCurrentPadding(out uint frames);
        void IsFormatSupported(int share, nint format, out nint closest);
        void GetMixFormat(out nint format);
        void GetDevicePeriod(out long usual, out long least);
        void Start();
        void Stop();
        void Reset();
        void SetEventHandle(nint handle);
        void GetService(ref Guid kind, [MarshalAs(UnmanagedType.IUnknown)] out object service);
    }

    [ComImport, Guid("C8ADBD64-E71E-48A0-A4DE-185C395CD317"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    private interface IAudioCaptureClient
    {
        void GetBuffer(out nint data, out uint frames, out uint flags, out ulong position, out ulong time);
        void ReleaseBuffer(uint frames);
        void GetNextPacketSize(out uint frames);
    }
}

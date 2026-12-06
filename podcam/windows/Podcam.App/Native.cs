using System.Runtime.InteropServices;

namespace Podcam.App;

/// <summary>
/// Ajustes de imagen que aplica la parte nativa al frame decodificado (misma disposicion que PcAdjust en native.h).
/// exp/con/sat/temp/tint: -100..100; vignette: 0..100; zoomPermille: 1000 = 1,0x; rotate: 0/90/180/270.
/// </summary>
[StructLayout(LayoutKind.Sequential)]
public struct PcAdjust
{
    public int Exp, Con, Sat, Temp, Tint, Vignette, ZoomPermille, Mirror, Rotate;

    public static PcAdjust Neutral => new() { ZoomPermille = 1000 };

    public readonly bool IsNeutral => Exp == 0 && Con == 0 && Sat == 0 && Temp == 0 && Tint == 0 && Vignette == 0
                                      && ZoomPermille <= 1000 && Mirror == 0 && Rotate == 0;

    /// <summary>Texto para guardar en los ajustes de la app.</summary>
    public readonly override string ToString() => string.Join(",", Exp, Con, Sat, Temp, Tint, Vignette, ZoomPermille, Mirror, Rotate);

    public static PcAdjust Parse(string? text)
    {
        var a = Neutral;
        var parts = (text ?? "").Split(',');
        if (parts.Length != 9) return a;
        var v = new int[9];
        for (int i = 0; i < 9; i++)
            if (!int.TryParse(parts[i].Trim(), System.Globalization.NumberStyles.Integer, System.Globalization.CultureInfo.InvariantCulture, out v[i])) return a;
        a.Exp = Math.Clamp(v[0], -100, 100); a.Con = Math.Clamp(v[1], -100, 100); a.Sat = Math.Clamp(v[2], -100, 100);
        a.Temp = Math.Clamp(v[3], -100, 100); a.Tint = Math.Clamp(v[4], -100, 100); a.Vignette = Math.Clamp(v[5], 0, 100);
        a.ZoomPermille = Math.Clamp(v[6], 1000, 4000); a.Mirror = v[7] != 0 ? 1 : 0; a.Rotate = ((v[8] % 360 + 360) % 360) / 90 * 90;
        return a;
    }
}

/// <summary>P/Invoke a podcam_native.dll (Media Foundation + camara virtual).</summary>
public static partial class Native
{
    const string Dll = "podcam_native.dll";
    public const string VirtualCameraClsid = "{7E1E4A6B-2B0C-4E43-9D61-3F5C2A9C4D10}";
    public const int FrameWidth = 1920, FrameHeight = 1080, Nv12Size = FrameWidth * FrameHeight * 3 / 2;

    [LibraryImport(Dll)] public static partial int pc_init();

    [LibraryImport(Dll)] public static partial IntPtr pc_vdec_create(int previewWidth, int previewHeight);
    [LibraryImport(Dll)] public static partial void pc_vdec_destroy(IntPtr dec);
    [LibraryImport(Dll)] public static unsafe partial int pc_vdec_decode(IntPtr dec, byte* annexB, int length, long ptsUs);
    [LibraryImport(Dll)] public static unsafe partial int pc_vdec_preview(IntPtr dec, byte* bgra, int stride);
    [LibraryImport(Dll)] public static unsafe partial int pc_vdec_nv12(IntPtr dec, byte* nv12);
    [LibraryImport(Dll)] public static partial void pc_vdec_source_size(IntPtr dec, out int width, out int height);
    [LibraryImport(Dll)] public static partial void pc_vdec_set_vcam_output(IntPtr dec, int enabled);
    [LibraryImport(Dll)] public static unsafe partial void pc_vdec_set_adjust(IntPtr dec, PcAdjust* adjust);

    [LibraryImport(Dll)] public static partial IntPtr pc_adec_create();
    [LibraryImport(Dll)] public static partial void pc_adec_destroy(IntPtr dec);
    [LibraryImport(Dll)] public static unsafe partial int pc_adec_decode(IntPtr dec, byte* aac, int length, int sampleRate, int channels, float* output, int maxSamplesPerChannel);

    [LibraryImport(Dll, StringMarshalling = StringMarshalling.Utf16)] public static partial int pc_vcam_start(string clsid);
    [LibraryImport(Dll)] public static partial void pc_vcam_stop();
    [LibraryImport(Dll)] public static partial int pc_vcam_supported();
    [LibraryImport(Dll)] public static partial int pc_vcam_in_use();
    [LibraryImport(Dll)] public static unsafe partial int pc_vcam_push_nv12(byte* nv12);
    [LibraryImport(Dll)] public static unsafe partial int pc_vcam_push_frame(byte* nv12, int width, int height);

    [LibraryImport(Dll)] public static unsafe partial int pc_test_list_cameras(char* buffer, int chars);
    [LibraryImport(Dll, StringMarshalling = StringMarshalling.Utf16)]
    public static partial int pc_test_capture(string name, int timeoutMs, out int width, out int height, out int centerY);

    [LibraryImport(Dll, StringMarshalling = StringMarshalling.Utf16)]
    public static partial int pc_test_capture_size(string name, int timeoutMs, int requestWidth, int requestHeight, out int width, out int height, out int centerY);

    public static string Hr(int hr) => $"0x{hr:X8}";
}

/// <summary>
/// Decodificador de video (H.264 -> NV12 1920x1080 + vista previa BGRA).
/// Decode y Dispose van en el hilo de la sesion; el resto se puede llamar desde la interfaz
/// (el candado evita usar el decodificador nativo mientras se destruye).
/// </summary>
public sealed class VideoDecoder : IDisposable
{
    IntPtr _h;
    readonly object _gate = new();
    public int PreviewWidth { get; }
    public int PreviewHeight { get; }

    public VideoDecoder(int previewWidth = 960, int previewHeight = 540)
    {
        PreviewWidth = previewWidth; PreviewHeight = previewHeight;
        _h = Native.pc_vdec_create(previewWidth, previewHeight);
        if (_h == IntPtr.Zero) throw new InvalidOperationException("No se pudo crear el decodificador H.264 de Windows (Media Foundation).");
    }

    public unsafe int Decode(byte[] annexB, long ptsUs)
    {
        if (_h == IntPtr.Zero) return 0;
        fixed (byte* p = annexB) return Native.pc_vdec_decode(_h, p, annexB.Length, ptsUs);
    }

    public unsafe bool Preview(IntPtr bgra, int stride)
    {
        lock (_gate) return _h != IntPtr.Zero && Native.pc_vdec_preview(_h, (byte*)bgra, stride) == 1;
    }

    public unsafe bool CopyNv12(byte[] dst)
    {
        lock (_gate)
        {
            if (_h == IntPtr.Zero) return false;
            fixed (byte* p = dst) return Native.pc_vdec_nv12(_h, p) == 1;
        }
    }

    public (int w, int h) SourceSize
    {
        get
        {
            lock (_gate)
            {
                if (_h == IntPtr.Zero) return (0, 0);
                Native.pc_vdec_source_size(_h, out var w, out var h);
                return (w, h);
            }
        }
    }

    public bool VirtualCameraOutput
    {
        set { lock (_gate) if (_h != IntPtr.Zero) Native.pc_vdec_set_vcam_output(_h, value ? 1 : 0); }
    }

    /// <summary>Ajustes de imagen; valen desde el frame siguiente.</summary>
    public unsafe void SetAdjust(PcAdjust adjust)
    {
        lock (_gate) if (_h != IntPtr.Zero) Native.pc_vdec_set_adjust(_h, &adjust);
    }

    public void Dispose()
    {
        lock (_gate)
        {
            if (_h != IntPtr.Zero) { Native.pc_vdec_destroy(_h); _h = IntPtr.Zero; }
        }
    }
}

/// <summary>Decodificador AAC -> float32 intercalado.</summary>
public sealed class AudioDecoder : IDisposable
{
    IntPtr _h = Native.pc_adec_create();
    readonly float[] _buf = new float[4096 * 2];

    public unsafe ReadOnlySpan<float> Decode(Podcam.Core.Adts.Frame f)
    {
        int n;
        fixed (byte* p = f.Payload) fixed (float* o = _buf)
            n = Native.pc_adec_decode(_h, p, f.Payload.Length, f.SampleRate, f.Channels, o, _buf.Length / f.Channels);
        return n > 0 ? _buf.AsSpan(0, n * f.Channels) : ReadOnlySpan<float>.Empty;
    }

    public void Dispose()
    {
        if (_h != IntPtr.Zero) { Native.pc_adec_destroy(_h); _h = IntPtr.Zero; }
    }
}

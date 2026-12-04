// Pruebas de la parte nativa en Windows (las usa CI):
//   probe decode <archivo.ts>   demux + decodificacion H.264/AAC con Media Foundation
//   probe vcam                  crea la camara virtual, le envia frames y la abre como una app cualquiera
using Podcam.App;
using Podcam.Core;

int hr = Native.pc_init();
if (hr < 0) { Console.WriteLine($"pc_init fallo {Native.Hr(hr)}"); return 2; }
return args.FirstOrDefault() switch
{
    "decode" when args.Length > 1 => Decode(args[1]),
    "vcam" => Vcam(),
    _ => Usage(),
};

static int Usage() { Console.WriteLine("uso: probe decode <ts> | probe vcam"); return 64; }

static int Decode(string path)
{
    using var video = new VideoDecoder();
    using var audio = new AudioDecoder();
    var demux = new TsDemuxer();
    int units = 0, frames = 0, errors = 0, samples = 0, audioFrames = 0;
    demux.Video += (au, pts, key) =>
    {
        units++;
        int n = video.Decode(au, pts);
        if (n < 0) { errors++; if (errors < 5) Console.WriteLine($"decode error {Native.Hr(n)} en AU {units}"); }
        else frames += n;
    };
    demux.Audio += (adts, _) =>
    {
        foreach (var f in Adts.Frames(adts)) { audioFrames++; samples += audio.Decode(f).Length / f.Channels; }
    };
    demux.Feed(File.ReadAllBytes(path));
    demux.Flush();

    var nv12 = new byte[Native.Nv12Size];
    bool have = video.CopyNv12(nv12);
    var (w, h) = video.SourceSize;
    int centerY = have ? nv12[Native.FrameHeight / 2 * Native.FrameWidth + Native.FrameWidth / 2] : -1;
    var preview = new byte[960 * 540 * 4];
    bool prev;
    unsafe { fixed (byte* p = preview) prev = video.Preview((IntPtr)p, 960 * 4); }
    Console.WriteLine($"video: {units} AU, {frames} frames, {errors} errores, origen {w}x{h}, Y central {centerY}, preview {prev}");
    Console.WriteLine($"audio: {audioFrames} frames AAC, {samples} muestras por canal");
    bool ok = units > 0 && frames >= units * 8 / 10 && errors == 0 && w > 0 && h > 0 && (audioFrames == 0 || samples >= audioFrames * 1000);
    Console.WriteLine(ok ? "OK" : "FALLO");
    return ok ? 0 : 1;
}

static unsafe int Vcam()
{
    Console.WriteLine($"camara virtual soportada: {Native.pc_vcam_supported()}");
    if (Native.pc_vcam_supported() == 0) { Console.WriteLine("SIN SOPORTE (requiere Windows 11 / Frame Server)"); return 3; }
    int hr = Native.pc_vcam_start(Native.VirtualCameraClsid);
    Console.WriteLine($"pc_vcam_start -> {Native.Hr(hr)}");
    if (hr < 0) return 1;
    try
    {
        var list = new char[8192];
        fixed (char* p = list) Native.pc_test_list_cameras(p, list.Length);
        Console.WriteLine("camaras: " + new string(list).TrimEnd('\0').Replace("\n", " | "));

        // Frame gris uniforme con Y=180 que la camara deberia devolver.
        var frame = new byte[Native.Nv12Size];
        Array.Fill(frame, (byte)180, 0, Native.FrameWidth * Native.FrameHeight);
        Array.Fill(frame, (byte)128, Native.FrameWidth * Native.FrameHeight, Native.FrameWidth * Native.FrameHeight / 2);
        using var cts = new CancellationTokenSource();
        var pusher = new Thread(() =>
        {
            while (!cts.IsCancellationRequested) { Push(frame); Thread.Sleep(33); }
        });
        pusher.Start();
        hr = Native.pc_test_capture("Podcam", 8000, out int w, out int h, out int y);
        cts.Cancel();
        pusher.Join();
        Console.WriteLine($"captura -> {hr} frames en 8 s ({hr / 8.0:0.#} fps) {w}x{h} Y central {y}");
        bool ok = hr is >= 150 and <= 300 && w == 1920 && h == 1080 && Math.Abs(y - 180) < 12;
        Console.WriteLine(ok ? "OK" : "FALLO");
        return ok ? 0 : 1;
    }
    finally { Native.pc_vcam_stop(); }
}

static unsafe void Push(byte[] frame) { fixed (byte* f = frame) Native.pc_vcam_push_nv12(f); }

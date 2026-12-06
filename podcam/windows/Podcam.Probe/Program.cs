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
    if (ok) ok = Adjustments(path, frames, nv12);
    Console.WriteLine(ok ? "OK" : "FALLO");
    return ok ? 0 : 1;
}

// Ajustes de imagen: se decodifica el mismo archivo con ajustes y se compara el ultimo frame con el neutro.
static bool Adjustments(string path, int neutralFrames, byte[] neutral)
{
    const int W = Native.FrameWidth, H = Native.FrameHeight;
    static double MeanY(byte[] f) { long sum = 0; for (int i = 0; i < W * H; i++) sum += f[i]; return (double)sum / (W * H); }
    static int Center(byte[] f) => f[H / 2 * W + W / 2];

    // Devuelve el ultimo frame; `exact` indica si es el mismo frame que el de la pasada neutra (mismo numero de frames).
    bool exact = true;
    byte[]? Run(PcAdjust a, string name)
    {
        using var video = new VideoDecoder();
        video.SetAdjust(a);
        var demux = new TsDemuxer();
        int frames = 0, errors = 0;
        demux.Video += (au, pts, _) => { int n = video.Decode(au, pts); if (n < 0) errors++; else frames += n; };
        demux.Feed(File.ReadAllBytes(path));
        demux.Flush();
        var f = new byte[Native.Nv12Size];
        bool have = video.CopyNv12(f);
        Console.WriteLine($"ajustes [{name}]: {frames} frames, {errors} errores, Y media {(have ? MeanY(f) : -1):0.0}, Y central {(have ? Center(f) : -1)}");
        exact = frames == neutralFrames;
        if (!exact) Console.WriteLine($"aviso: {frames} frames frente a {neutralFrames}; se omiten las comparaciones exactas");
        return have && errors == 0 && frames > 0 ? f : null;
    }

    double mean = MeanY(neutral);
    Console.WriteLine($"ajustes [neutro]: Y media {mean:0.0}, Y central {Center(neutral)}");
    bool ok = true;

    // Neutro explicito: debe salir identico al de sin ajustes.
    var same = Run(PcAdjust.Neutral, "neutro explicito");
    ok &= same != null && (!exact || same.AsSpan().SequenceEqual(neutral));

    // Exposicion +100: la imagen se aclara (si el centro ya era negro o blanco puro no puede subir).
    var a = PcAdjust.Neutral; a.Exp = 100;
    var bright = Run(a, "exposicion +100");
    bool canRise = mean > 20 && mean < 225;
    ok &= bright != null && (!canRise || MeanY(bright) > mean + 1);
    if (bright != null && exact && Center(neutral) > 20 && Center(neutral) < 225) ok &= Center(bright) > Center(neutral);

    // Espejo: cada fila queda invertida.
    a = PcAdjust.Neutral; a.Mirror = 1;
    var mirror = Run(a, "espejo");
    if (mirror != null && exact)
    {
        int diff = 0;
        for (int y = 0; y < H; y += 97)
            for (int x = 0; x < W; x += 53)
                if (mirror[y * W + x] != neutral[y * W + (W - 1 - x)]) diff++;
        ok &= diff == 0;
    }
    else if (mirror == null) ok = false;

    // Zoom, giro y todo lo demas a la vez: no debe fallar; con el giro quedan bandas negras a los lados.
    a = PcAdjust.Neutral; a.ZoomPermille = 2000;
    ok &= Run(a, "zoom 2x") != null;
    a = new PcAdjust { Exp = 10, Con = 20, Sat = -30, Temp = 40, Tint = -20, Vignette = 80, ZoomPermille = 1500, Mirror = 1, Rotate = 90 };
    var all = Run(a, "todo + giro 90");
    ok &= all != null && all[H / 2 * W + 4] == 16 && all[H / 2 * W + W - 5] == 16;
    a = PcAdjust.Neutral; a.Rotate = 270; a.Vignette = 100;
    ok &= Run(a, "giro 270 + vineta") != null;
    Console.WriteLine(ok ? "ajustes OK" : "ajustes FALLO");
    return ok;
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

        // Cada caso: la app envia un frame gris uniforme de (sw x sh) y un programa pide la camara a (rw x rh).
        // 0x0 = formato preferido de la camara (1080p).
        var cases = new (int sw, int sh, int rw, int rh, byte y)[]
        {
            (1920, 1080, 0, 0, 180),        // 1080p -> preferido
            (3840, 2160, 3840, 2160, 90),   // 4K -> 4K sin escalar
            (3840, 2160, 1280, 720, 140),   // 4K -> 720p (reduce)
            (2560, 1440, 2560, 1440, 60),   // 2K -> 2K
            (1280, 720, 1920, 1080, 200),   // 720p -> 1080p (amplia)
        };
        bool all = true;
        foreach (var c in cases)
        {
            var frame = new byte[c.sw * c.sh * 3 / 2];
            Array.Fill(frame, c.y, 0, c.sw * c.sh);
            Array.Fill(frame, (byte)128, c.sw * c.sh, c.sw * c.sh / 2);
            using var cts = new CancellationTokenSource();
            var pusher = new Thread(() =>
            {
                while (!cts.IsCancellationRequested) { Push(frame, c.sw, c.sh); Thread.Sleep(33); }
            });
            pusher.Start();
            hr = Native.pc_test_capture_size("Podcam", 4000, c.rw, c.rh, out int w, out int h, out int y);
            cts.Cancel();
            pusher.Join();
            int ew = c.rw == 0 ? 1920 : c.rw, eh = c.rh == 0 ? 1080 : c.rh;
            bool ok = hr is >= 75 and <= 150 && w == ew && h == eh && Math.Abs(y - c.y) < 12;
            Console.WriteLine($"envia {c.sw}x{c.sh} pide {(c.rw == 0 ? "preferido" : $"{c.rw}x{c.rh}")} -> {hr} frames en 4 s, {w}x{h}, Y central {y} (esperado {c.y}) {(ok ? "OK" : "FALLO")}");
            all &= ok;
        }
        Console.WriteLine(all ? "OK" : "FALLO");
        return all ? 0 : 1;
    }
    finally { Native.pc_vcam_stop(); }
}

static unsafe void Push(byte[] frame, int w, int h) { fixed (byte* f = frame) Native.pc_vcam_push_frame(f, w, h); }

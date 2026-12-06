using System.Globalization;
using System.Net.Sockets;
using System.Text;
using System.Text.Json;
using System.Text.Json.Serialization;

namespace Podcam.Core;

/// <summary>
/// Estado que el celular envia dentro del MPEG-TS (PID 0x0120): "PCS1" + longitud (2 bytes, big-endian) + JSON.
/// Las claves que falten quedan con su valor por defecto.
/// </summary>
public sealed class PhoneState
{
    public const int Pid = 0x0120;
    public const int MaxJsonBytes = 4096;

    [JsonPropertyName("v")] public int Version { get; set; }
    [JsonPropertyName("name")] public string Name { get; set; } = "";
    [JsonPropertyName("platform")] public string Platform { get; set; } = "";
    [JsonPropertyName("battery")] public double Battery { get; set; } = -1;
    [JsonPropertyName("camera")] public string Camera { get; set; } = "back";
    [JsonPropertyName("cameras")] public List<string> Cameras { get; set; } = new();
    [JsonPropertyName("zoom")] public double Zoom { get; set; } = 1;
    [JsonPropertyName("minZoom")] public double MinZoom { get; set; } = 1;
    [JsonPropertyName("maxZoom")] public double MaxZoom { get; set; } = 1;
    [JsonPropertyName("zooms")] public List<double> Zooms { get; set; } = new();
    [JsonPropertyName("torch")] public bool Torch { get; set; }
    [JsonPropertyName("hasTorch")] public bool HasTorch { get; set; }
    [JsonPropertyName("mic")] public bool Mic { get; set; } = true;
    [JsonPropertyName("paused")] public bool Paused { get; set; }
    [JsonPropertyName("focus")] public string Focus { get; set; } = "auto";
    [JsonPropertyName("lock")] public bool Lock { get; set; }
    [JsonPropertyName("width")] public double Width { get; set; }
    [JsonPropertyName("height")] public double Height { get; set; }
    [JsonPropertyName("fps")] public double Fps { get; set; }
    [JsonPropertyName("mbps")] public double Mbps { get; set; }

    /// <summary>El JSON tal como llego (sirve para saber si algo cambio).</summary>
    [JsonIgnore] public string Json { get; private set; } = "";

    [JsonIgnore] public bool IsFront => Camera == "front";
    [JsonIgnore] public bool ManualFocus => Focus == "manual";

    static readonly JsonSerializerOptions Options = new()
    {
        NumberHandling = JsonNumberHandling.AllowReadingFromString,
        AllowTrailingCommas = true,
    };

    /// <summary>Devuelve null si no es un objeto JSON valido.</summary>
    public static PhoneState? Parse(ReadOnlySpan<byte> utf8)
    {
        try
        {
            var s = JsonSerializer.Deserialize<PhoneState>(utf8, Options);
            if (s == null) return null;
            s.Cameras ??= new();
            s.Zooms ??= new();
            s.Name ??= "";
            s.Platform ??= "";
            s.Camera ??= "back";
            s.Focus ??= "auto";
            s.Json = Encoding.UTF8.GetString(utf8);
            return s;
        }
        catch (Exception e) when (e is JsonException or NotSupportedException or ArgumentException or InvalidOperationException)
        {
            return null;
        }
    }
}

/// <summary>Comandos computador -> celular: una linea JSON UTF-8 terminada en \n por comando.</summary>
public static class PhoneCommands
{
    public const int MaxLineBytes = 1024;

    public static string Camera(bool front) => Line("camera", front ? "\"front\"" : "\"back\"");
    public static string Zoom(double factor) => Line("zoom", Number(factor));
    public static string Torch(bool on) => Line("torch", Bool(on));
    public static string Mic(bool on) => Line("mic", Bool(on));
    public static string Pause(bool paused) => Line("pause", Bool(paused));
    public static string Focus(bool manual) => Line("focus", manual ? "\"manual\"" : "\"auto\"");
    public static string Lock(bool locked) => Line("lock", Bool(locked));

    static string Line(string cmd, string value) => "{\"cmd\":\"" + cmd + "\",\"value\":" + value + "}\n";
    static string Bool(bool b) => b ? "true" : "false";

    static string Number(double v)
    {
        if (double.IsNaN(v) || double.IsInfinity(v)) v = 1;
        return Math.Round(v, 3).ToString("0.###", CultureInfo.InvariantCulture);
    }
}

/// <summary>
/// Escribe comandos en la misma conexion por la que llega el video (WiFi, adb forward o usbmux: en los
/// tres casos es un socket). Se puede usar desde cualquier hilo mientras otro hilo lee.
/// </summary>
public sealed class PhoneCommandWriter
{
    readonly Action<byte[]> _send;
    readonly object _lock = new();

    public PhoneCommandWriter(Socket socket)
    {
        try { socket.SendTimeout = 2000; } catch (SocketException) { } catch (ObjectDisposedException) { }
        _send = bytes =>
        {
            int off = 0;
            while (off < bytes.Length) off += socket.Send(bytes, off, bytes.Length - off, SocketFlags.None);
        };
    }

    public PhoneCommandWriter(Stream stream)
    {
        _send = bytes => { stream.Write(bytes, 0, bytes.Length); stream.Flush(); };
    }

    /// <summary>Envia una linea de PhoneCommands. Devuelve false si no se pudo (conexion cerrada, linea invalida).</summary>
    public bool Send(string line)
    {
        if (string.IsNullOrEmpty(line)) return false;
        if (!line.EndsWith('\n')) line += "\n";
        var bytes = Encoding.UTF8.GetBytes(line);
        if (bytes.Length > PhoneCommands.MaxLineBytes) return false;
        try
        {
            lock (_lock) _send(bytes);
            return true;
        }
        catch (Exception e) when (e is SocketException or IOException or ObjectDisposedException or InvalidOperationException)
        {
            return false;
        }
    }
}

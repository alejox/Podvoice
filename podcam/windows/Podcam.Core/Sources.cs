using System.Net.Sockets;

namespace Podcam.Core;

public enum SourceKind { WifiDiscovered, WifiManual, IPhoneUsb, AndroidUsb }

/// <summary>Un celular al que conectarse.</summary>
public sealed record PhoneSource(SourceKind Kind, string Title, string Subtitle, string Host = "", int Port = PodcamProtocol.Port,
                                 int UsbDeviceId = 0, string Serial = "")
{
    public string Id => $"{Kind}:{Host}:{Serial}:{UsbDeviceId}";
    public bool IsUsb => Kind is SourceKind.IPhoneUsb or SourceKind.AndroidUsb;

    public static PhoneSource Wifi(string host) => new(SourceKind.WifiManual, host, "WiFi · IP manual", host);

    /// <summary>Abre un socket conectado al celular.</summary>
    public Socket Open()
    {
        switch (Kind)
        {
            case SourceKind.IPhoneUsb:
                return UsbMux.Connect(UsbDeviceId, PodcamProtocol.Port);
            case SourceKind.AndroidUsb:
                var p = PodcamProtocol.Port.ToString();
                var (ok, output) = Adb.Run("-s", Serial, "forward", $"tcp:{p}", $"tcp:{p}");
                if (!ok) throw new IOException("adb forward fallo: " + output.Trim());
                return Tcp("127.0.0.1", PodcamProtocol.Port);
            default:
                return Tcp(Host, Port);
        }
    }

    private static Socket Tcp(string host, int port)
    {
        var s = new Socket(SocketType.Stream, ProtocolType.Tcp) { NoDelay = true, ReceiveBufferSize = 1 << 20 };
        var connect = s.ConnectAsync(host, port);
        if (!connect.Wait(TimeSpan.FromSeconds(5))) { s.Dispose(); throw new IOException($"Sin respuesta de {host}:{port}"); }
        return s;
    }
}

/// <summary>Busca celulares: mDNS en la red, iPhones por USB (usbmuxd) y Android por USB (adb).</summary>
public static class Discovery
{
    public static async Task<List<PhoneSource>> ScanAsync(CancellationToken ct = default)
    {
        var usb = Task.Run(ScanUsb, ct);
        List<Mdns.Service> wifi;
        try { wifi = await Mdns.BrowseAsync(TimeSpan.FromSeconds(1.5), ct); } catch { wifi = new(); }
        var list = await usb;
        list.AddRange(wifi.Select(s => new PhoneSource(SourceKind.WifiDiscovered, s.Name, $"WiFi · {s.Host}", s.Host, s.Port)));
        return list;
    }

    public static List<PhoneSource> ScanUsb()
    {
        var list = new List<PhoneSource>();
        try
        {
            list.AddRange(UsbMux.ListDevices().Select(d =>
                new PhoneSource(SourceKind.IPhoneUsb, "iPhone (USB)", $"USB · {d.Serial[..Math.Min(8, d.Serial.Length)]}…", UsbDeviceId: d.Id, Serial: d.Serial)));
        }
        catch { /* sin servicio de Apple */ }
        if (Adb.FindPath() != null)
            list.AddRange(Adb.Devices().Select(d => new PhoneSource(SourceKind.AndroidUsb, $"{d.model} (USB)", $"USB · adb {d.serial}", Serial: d.serial)));
        return list;
    }
}

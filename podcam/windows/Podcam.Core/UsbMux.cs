using System.Net;
using System.Net.Sockets;
using System.Text;
using System.Xml.Linq;

namespace Podcam.Core;

/// <summary>
/// Cliente de usbmuxd para iPhone por USB. En Windows lo provee "Apple Mobile Device Service"
/// (se instala con la app Dispositivos Apple o iTunes) en 127.0.0.1:27015.
/// </summary>
public static class UsbMux
{
    public sealed record Device(int Id, string Serial);

    public static Socket OpenMux()
    {
        if (OperatingSystem.IsWindows())
        {
            var s = new Socket(AddressFamily.InterNetwork, SocketType.Stream, ProtocolType.Tcp);
            s.Connect(IPAddress.Loopback, 27015);
            return s;
        }
        var u = new Socket(AddressFamily.Unix, SocketType.Stream, ProtocolType.Unspecified);
        u.Connect(new UnixDomainSocketEndPoint("/var/run/usbmuxd"));
        return u;
    }

    public static List<Device> ListDevices()
    {
        using var s = OpenMux();
        s.ReceiveTimeout = 3000;
        Send(s, new Dictionary<string, object> { ["MessageType"] = "ListDevices", ["ClientVersionString"] = "podcam", ["ProgName"] = "Podcam" }, 1);
        var reply = Receive(s);
        var list = new List<Device>();
        if (reply.TryGetValue("DeviceList", out var dl) && dl is List<object> items)
            foreach (var item in items.OfType<Dictionary<string, object>>())
                if (item.TryGetValue("Properties", out var p) && p is Dictionary<string, object> props
                    && props.TryGetValue("DeviceID", out var id) && props.GetValueOrDefault("ConnectionType") as string == "USB")
                    list.Add(new Device(Convert.ToInt32(id), props.GetValueOrDefault("SerialNumber") as string ?? ""));
        return list;
    }

    /// <summary>Devuelve un socket conectado al puerto del iPhone (el llamador lo cierra).</summary>
    public static Socket Connect(int deviceId, int port)
    {
        var s = OpenMux();
        try
        {
            s.ReceiveTimeout = 5000;
            int swapped = ((port & 0xFF) << 8) | ((port >> 8) & 0xFF);
            Send(s, new Dictionary<string, object> { ["MessageType"] = "Connect", ["ClientVersionString"] = "podcam",
                ["ProgName"] = "Podcam", ["DeviceID"] = deviceId, ["PortNumber"] = swapped }, 2);
            var reply = Receive(s);
            int result = reply.TryGetValue("Number", out var n) ? Convert.ToInt32(n) : -1;
            if (result != 0)
                throw new IOException(result == 3 ? "El iPhone rechazo la conexion: abre Podcam en el iPhone y pulsa Iniciar."
                                                  : $"usbmuxd rechazo la conexion (codigo {result}).");
            s.ReceiveTimeout = 0;
            return s;
        }
        catch { s.Dispose(); throw; }
    }

    private static void Send(Socket s, Dictionary<string, object> msg, int tag)
    {
        var body = Encoding.UTF8.GetBytes(Plist.Write(msg));
        var packet = new byte[16 + body.Length];
        BitConverter.TryWriteBytes(packet.AsSpan(0), (uint)packet.Length);
        BitConverter.TryWriteBytes(packet.AsSpan(4), 1u);   // version
        BitConverter.TryWriteBytes(packet.AsSpan(8), 8u);   // plist
        BitConverter.TryWriteBytes(packet.AsSpan(12), (uint)tag);
        body.CopyTo(packet, 16);
        s.Send(packet);
    }

    private static Dictionary<string, object> Receive(Socket s)
    {
        var header = ReadExactly(s, 16);
        int len = (int)BitConverter.ToUInt32(header, 0);
        if (len < 16 || len > 1 << 20) throw new IOException("usbmuxd: cabecera invalida");
        var body = ReadExactly(s, len - 16);
        return Plist.Read(Encoding.UTF8.GetString(body)) as Dictionary<string, object> ?? new();
    }

    private static byte[] ReadExactly(Socket s, int n)
    {
        var b = new byte[n];
        int off = 0;
        while (off < n)
        {
            int r = s.Receive(b, off, n - off, SocketFlags.None);
            if (r <= 0) throw new IOException("usbmuxd cerro la conexion");
            off += r;
        }
        return b;
    }
}

/// <summary>Plist XML minimo (dict, array, string, integer, true/false, data).</summary>
public static class Plist
{
    public static string Write(Dictionary<string, object> dict)
    {
        var doc = new XDocument(new XDocumentType("plist", "-//Apple//DTD PLIST 1.0//EN", "http://www.apple.com/DTDs/PropertyList-1.0.dtd", null),
            new XElement("plist", new XAttribute("version", "1.0"), ToXml(dict)));
        return "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n" + doc.ToString();
    }

    private static XElement ToXml(object o) => o switch
    {
        Dictionary<string, object> d => new XElement("dict", d.SelectMany(kv => new[] { new XElement("key", kv.Key), ToXml(kv.Value) })),
        IEnumerable<object> a when o is not string => new XElement("array", a.Select(ToXml)),
        string s => new XElement("string", s),
        bool b => new XElement(b ? "true" : "false"),
        int or long => new XElement("integer", o.ToString()),
        byte[] data => new XElement("data", Convert.ToBase64String(data)),
        _ => new XElement("string", o.ToString()),
    };

    public static object? Read(string xml)
    {
        var root = XDocument.Parse(xml).Root?.Elements().FirstOrDefault();
        return root == null ? null : FromXml(root);
    }

    private static object FromXml(XElement e)
    {
        switch (e.Name.LocalName)
        {
            case "dict":
                var d = new Dictionary<string, object>();
                var children = e.Elements().ToList();
                for (int i = 0; i + 1 < children.Count; i += 2) d[children[i].Value] = FromXml(children[i + 1]);
                return d;
            case "array": return e.Elements().Select(FromXml).ToList();
            case "integer": return long.Parse(e.Value);
            case "true": return true;
            case "false": return false;
            case "data": return Convert.FromBase64String(string.Concat(e.Value.Where(c => !char.IsWhiteSpace(c))));
            default: return e.Value;
        }
    }
}

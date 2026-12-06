using System.Net;
using System.Net.NetworkInformation;
using System.Net.Sockets;
using System.Text;

namespace Podcam.Core;

/// <summary>
/// Descubrimiento DNS-SD/mDNS minimo: pregunta por _podcam._tcp.local y devuelve
/// (nombre, IPv4, puerto) de los celulares con Podcam abierto en la red local.
/// </summary>
public static class Mdns
{
    public sealed record Service(string Name, string Host, int Port);

    const string ServiceName = "_podcam._tcp.local";
    static readonly IPEndPoint Group = new(IPAddress.Parse("224.0.0.251"), 5353);

    public static async Task<List<Service>> BrowseAsync(TimeSpan timeout, CancellationToken ct = default)
    {
        var records = new Records();
        var sockets = new List<UdpClient>();
        try
        {
            // 1) un socket efimero por red (WiFi, Ethernet, anclaje USB del celular...): los responders
            //    contestan por unicast a consultas "legacy" desde un puerto que no es 5353.
            foreach (var addr in LocalIPv4())
            {
                try
                {
                    var u = new UdpClient(new IPEndPoint(addr, 0));
                    u.Client.SetSocketOption(SocketOptionLevel.IP, SocketOptionName.MulticastInterface, addr.GetAddressBytes());
                    sockets.Add(u);
                }
                catch (SocketException) { }
            }
            if (sockets.Count == 0) sockets.Add(new UdpClient(new IPEndPoint(IPAddress.Any, 0)));
            int senders = sockets.Count;
            // 2) puerto 5353 compartido para oir respuestas multicast (si el sistema lo permite)
            try
            {
                var m = new UdpClient { ExclusiveAddressUse = false };
                m.Client.SetSocketOption(SocketOptionLevel.Socket, SocketOptionName.ReuseAddress, true);
                m.Client.Bind(new IPEndPoint(IPAddress.Any, 5353));
                m.JoinMulticastGroup(Group.Address);
                sockets.Add(m);
            }
            catch (SocketException) { }

            var query = BuildQuery(ServiceName);
            foreach (var s in sockets.Take(senders)) await Send(s, query);
            using var cts = CancellationTokenSource.CreateLinkedTokenSource(ct);
            cts.CancelAfter(timeout);
            var tasks = sockets.Select(s => ReceiveLoop(s, records, cts.Token)).ToList();
            await Task.Delay(timeout / 3, ct).ContinueWith(_ => { });
            if (!ct.IsCancellationRequested) foreach (var s in sockets.Take(senders)) await Send(s, query);  // reintento
            await Task.WhenAll(tasks);
        }
        finally { foreach (var s in sockets) s.Dispose(); }
        return records.Resolve();
    }

    static async Task Send(UdpClient s, byte[] query)
    {
        try { await s.SendAsync(query, query.Length, Group); } catch (SocketException) { }
    }

    /// <summary>IPv4 de las redes activas (sin loopback).</summary>
    static IEnumerable<IPAddress> LocalIPv4() =>
        NetworkInterface.GetAllNetworkInterfaces()
            .Where(n => n.OperationalStatus == OperationalStatus.Up && n.NetworkInterfaceType != NetworkInterfaceType.Loopback)
            .SelectMany(n => n.GetIPProperties().UnicastAddresses)
            .Select(a => a.Address)
            .Where(a => a.AddressFamily == AddressFamily.InterNetwork && !IPAddress.IsLoopback(a))
            .Distinct();

    static async Task ReceiveLoop(UdpClient s, Records records, CancellationToken ct)
    {
        while (!ct.IsCancellationRequested)
        {
            try
            {
                var r = await s.ReceiveAsync(ct);
                lock (records) Parse(r.Buffer, records, r.RemoteEndPoint.Address);
            }
            catch (OperationCanceledException) { return; }
            catch (SocketException) { return; }
            catch (Exception) { /* paquete invalido */ }
        }
    }

    public static byte[] BuildQuery(string name)
    {
        var ms = new MemoryStream();
        ms.Write(new byte[] { 0, 0, 0, 0, 0, 1, 0, 0, 0, 0, 0, 0 });  // id 0, 1 pregunta
        WriteName(ms, name);
        ms.Write(new byte[] { 0, 12, 0, 1 });  // PTR, IN
        return ms.ToArray();
    }

    static void WriteName(Stream ms, string name)
    {
        foreach (var label in name.Split('.', StringSplitOptions.RemoveEmptyEntries))
        {
            var b = Encoding.UTF8.GetBytes(label);
            ms.WriteByte((byte)b.Length);
            ms.Write(b);
        }
        ms.WriteByte(0);
    }

    public sealed class Records
    {
        public readonly HashSet<string> Instances = new(StringComparer.OrdinalIgnoreCase);
        public readonly Dictionary<string, (string target, int port)> Srv = new(StringComparer.OrdinalIgnoreCase);
        public readonly Dictionary<string, string> A = new(StringComparer.OrdinalIgnoreCase);
        public readonly Dictionary<string, string> Sender = new(StringComparer.OrdinalIgnoreCase);

        public List<Service> Resolve()
        {
            var list = new List<Service>();
            foreach (var inst in Instances)
            {
                string display = inst.EndsWith("." + ServiceName, StringComparison.OrdinalIgnoreCase) ? inst[..^(ServiceName.Length + 1)] : inst;
                display = display.Replace("\\032", " ");
                if (Srv.TryGetValue(inst, out var srv))
                {
                    string? ip = A.GetValueOrDefault(srv.target) ?? Sender.GetValueOrDefault(inst);
                    if (ip != null) list.Add(new Service(display, ip, srv.port));
                }
                else if (Sender.TryGetValue(inst, out var ip)) list.Add(new Service(display, ip, PodcamProtocol.Port));
            }
            return list.OrderBy(s => s.Name).ToList();
        }
    }

    public static void Parse(byte[] p, Records rec, IPAddress? from = null)
    {
        if (p.Length < 12) return;
        int qd = (p[4] << 8) | p[5], an = (p[6] << 8) | p[7], ns = (p[8] << 8) | p[9], ar = (p[10] << 8) | p[11];
        int i = 12;
        for (int q = 0; q < qd; q++) { ReadName(p, ref i); i += 4; }
        for (int r = 0; r < an + ns + ar && i + 10 <= p.Length; r++)
        {
            string name = ReadName(p, ref i);
            int type = (p[i] << 8) | p[i + 1];
            int rdlen = (p[i + 8] << 8) | p[i + 9];
            i += 10;
            int rd = i;
            if (rd + rdlen > p.Length) return;
            switch (type)
            {
                case 12 when name.Equals(ServiceName, StringComparison.OrdinalIgnoreCase):
                    int j = rd;
                    var inst = ReadName(p, ref j);
                    rec.Instances.Add(inst);
                    if (from != null && from.AddressFamily == AddressFamily.InterNetwork) rec.Sender[inst] = from.ToString();
                    break;
                case 33 when rdlen >= 7:
                    int port = (p[rd + 4] << 8) | p[rd + 5];
                    int k = rd + 6;
                    rec.Srv[name] = (ReadName(p, ref k), port);
                    break;
                case 1 when rdlen == 4:
                    rec.A[name] = $"{p[rd]}.{p[rd + 1]}.{p[rd + 2]}.{p[rd + 3]}";
                    break;
            }
            i = rd + rdlen;
        }
    }

    static string ReadName(byte[] p, ref int i)
    {
        var labels = new List<string>();
        int pos = i;
        bool jumped = false;
        for (int guard = 0; guard < 64 && pos < p.Length; guard++)
        {
            int len = p[pos];
            if (len == 0) { pos++; break; }
            if ((len & 0xC0) == 0xC0)
            {
                if (pos + 1 >= p.Length) break;
                int ptr = ((len & 0x3F) << 8) | p[pos + 1];
                if (!jumped) i = pos + 2;
                jumped = true;
                pos = ptr;
                continue;
            }
            if (pos + 1 + len > p.Length) break;
            labels.Add(Encoding.UTF8.GetString(p, pos + 1, len));
            pos += 1 + len;
        }
        if (!jumped) i = pos;
        return string.Join('.', labels);
    }
}

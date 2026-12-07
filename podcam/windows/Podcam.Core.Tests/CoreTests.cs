using System.Net;
using System.Text;
using Podcam.Core;
using Xunit;

public class CoreTests
{
    [Fact]
    public void DemuxesAndroidStream()
    {
        var data = File.ReadAllBytes(Path.Combine(AppContext.BaseDirectory, "android-sample.ts"));
        var demux = new TsDemuxer();
        int video = 0, keys = 0, audio = 0;
        long last = -1;
        bool monotonic = true, hasParams = false;
        demux.Video += (au, pts, key) =>
        {
            video++;
            if (key) { keys++; var t = H264.NalTypes(au).ToList(); hasParams |= t.Contains(7) && t.Contains(8); }
            if (pts <= last) monotonic = false;
            last = pts;
        };
        demux.Audio += (adts, _) => audio += Adts.Frames(adts).Count;
        // trozos irregulares, como un socket
        for (int off = 0, step = 1; off < data.Length; step = (step * 7 + 13) % 3000 + 1)
        {
            int n = Math.Min(step, data.Length - off);
            demux.Feed(data.AsSpan(off, n));
            off += n;
        }
        demux.Flush();
        Assert.Equal(30, video);
        Assert.True(keys >= 1);
        Assert.True(hasParams);
        Assert.True(audio > 40);
        Assert.True(monotonic);
    }

    [Fact]
    public void AdtsConfig()
    {
        Assert.Equal(new byte[] { 0x11, 0x88 }, Adts.AudioSpecificConfig(48000, 1));
        Assert.Equal(new byte[] { 0x12, 0x10 }, Adts.AudioSpecificConfig(44100, 2));
    }

    [Fact]
    public void PlistRoundTrip()
    {
        var xml = Plist.Write(new Dictionary<string, object> { ["MessageType"] = "Connect", ["DeviceID"] = 7, ["PortNumber"] = 0x8B12 });
        Assert.Contains("<key>DeviceID</key>", xml);
        var back = (Dictionary<string, object>)Plist.Read(xml)!;
        Assert.Equal("Connect", back["MessageType"]);
        Assert.Equal(7L, back["DeviceID"]);
        var list = (Dictionary<string, object>)Plist.Read(
            "<?xml version=\"1.0\"?><plist version=\"1.0\"><dict><key>DeviceList</key><array><dict><key>Properties</key>" +
            "<dict><key>DeviceID</key><integer>3</integer><key>ConnectionType</key><string>USB</string></dict></dict></array></dict></plist>")!;
        Assert.Single((List<object>)list["DeviceList"]);
    }

    [Fact]
    public void ParsesAdbDevices()
    {
        var d = Adb.ParseDevices("List of devices attached\nR58M123 device usb:1-1 product:x model:SM_G991B device:y\nZX1 unauthorized usb:2\n");
        Assert.Single(d);
        Assert.Equal(("R58M123", "SM G991B"), d[0]);
    }

    [Fact]
    public void ParsesMdnsResponse()
    {
        // Respuesta tipica: PTR -> instancia, SRV -> host:4747, A -> IP (con compresion de nombres)
        var ms = new MemoryStream();
        ms.Write(new byte[] { 0, 0, 0x84, 0, 0, 0, 0, 1, 0, 0, 0, 2 });
        void Name(params string[] labels) { foreach (var l in labels) { var b = Encoding.UTF8.GetBytes(l); ms.WriteByte((byte)b.Length); ms.Write(b); } ms.WriteByte(0); }
        void U16(int v) { ms.WriteByte((byte)(v >> 8)); ms.WriteByte((byte)v); }
        int svcOffset = (int)ms.Position;
        Name("_podcam", "_tcp", "local"); U16(12); U16(1); ms.Write(new byte[] { 0, 0, 0x11, 0x94 });
        var inst = new MemoryStream(); var ib = Encoding.UTF8.GetBytes("Pixel de Ana");
        inst.WriteByte((byte)ib.Length); inst.Write(ib); inst.WriteByte((byte)(0xC0 | (svcOffset >> 8))); inst.WriteByte((byte)svcOffset);
        U16((int)inst.Length); int instOffset = (int)ms.Position; ms.Write(inst.ToArray());
        ms.WriteByte((byte)(0xC0 | (instOffset >> 8))); ms.WriteByte((byte)instOffset); U16(33); U16(0x8001); ms.Write(new byte[] { 0, 0, 0, 120 });
        var host = new MemoryStream(); host.Write(new byte[] { 0, 0, 0, 0, 0x12, 0x8B });
        foreach (var l in new[] { "pixel", "local" }) { var b = Encoding.UTF8.GetBytes(l); host.WriteByte((byte)b.Length); host.Write(b); } host.WriteByte(0);
        U16((int)host.Length); ms.Write(host.ToArray());
        Name("pixel", "local"); U16(1); U16(0x8001); ms.Write(new byte[] { 0, 0, 0, 120 }); U16(4); ms.Write(new byte[] { 192, 168, 1, 50 });

        var rec = new Mdns.Records();
        Mdns.Parse(ms.ToArray(), rec, IPAddress.Parse("192.168.1.50"));
        var services = rec.Resolve();
        Assert.Single(services);
        Assert.Equal(new Mdns.Service("Pixel de Ana", "192.168.1.50", 4747), services[0]);
    }

    [Fact]
    public void BuildsMdnsQuery()
    {
        var q = Mdns.BuildQuery("_podcam._tcp.local");
        Assert.Equal(12 + 1 + 7 + 1 + 4 + 1 + 5 + 1 + 4, q.Length);
        Assert.Equal(1, q[5]);
    }
}

public class RelayTests
{
    [Fact]
    public void ServesFromPatAndForwardsCommands()
    {
        var ts = File.ReadAllBytes("android-sample.ts");
        using var relay = new Podcam.Core.TsRelay();
        relay.Start(0);
        Assert.Null(relay.Error);
        var lines = new System.Collections.Concurrent.BlockingCollection<string>();
        relay.CommandReceived += lines.Add;
        using var client = new System.Net.Sockets.TcpClient();
        client.Connect(System.Net.IPAddress.Loopback, relay.BoundPort);
        for (int i = 0; i < 100 && relay.ClientCount == 0; i++) Thread.Sleep(10);
        Assert.Equal(1, relay.ClientCount);
        // Alimenta en trozos que no coinciden con los paquetes.
        for (int pos = 0; pos < ts.Length; pos += 1000) relay.Feed(ts.AsSpan(pos, Math.Min(1000, ts.Length - pos)));
        int first = Podcam.Core.TsRelay.PatOffset(ts, 0);
        var got = new byte[188 * 3];
        var stream = client.GetStream();
        stream.ReadTimeout = 3000;
        stream.ReadExactly(got);
        Assert.Equal(ts.AsSpan(first, got.Length).ToArray(), got);
        // Comandos: uno valido, una linea vacia y otro partido en dos envios.
        stream.Write("{\"cmd\":\"torch\",\"value\":true}\n\n{\"cmd\":\"zo"u8);
        stream.Write("om\",\"value\":2}\n"u8);
        Assert.True(lines.TryTake(out var a, 3000));
        Assert.Equal("{\"cmd\":\"torch\",\"value\":true}", a);
        Assert.True(lines.TryTake(out var b, 3000));
        Assert.Equal("{\"cmd\":\"zoom\",\"value\":2}", b);
        client.Close();
        for (int i = 0; i < 200 && relay.ClientCount != 0; i++) Thread.Sleep(10);
        Assert.Equal(0, relay.ClientCount);
    }

    [Fact]
    public void FindsPatAlignedToPackets()
    {
        var ts = File.ReadAllBytes("android-sample.ts");
        int first = Podcam.Core.TsRelay.PatOffset(ts, 0);
        Assert.True(first >= 0 && first % 188 == 0);
        Assert.Equal(0, ts[first + 1] & 0x1F);
        // Un trozo que empieza a mitad de paquete: el PAT siguiente debe quedar alineado.
        int cut = 50;
        int i = Podcam.Core.TsRelay.PatOffset(ts.AsSpan(cut), 50);
        Assert.True(i > 0);
        Assert.Equal(0, (cut + i) % 188);
        Assert.Equal(0x47, ts[cut + i]);
    }

    [Fact]
    public void RelaysStreamFromKeyframe()
    {
        using var relay = new Podcam.Core.TsRelay();
        relay.Start();
        Assert.Null(relay.Error);
        using var client = new System.Net.Sockets.TcpClient("127.0.0.1", Podcam.Core.TsRelay.Port);
        for (int t = 0; t < 50 && relay.ClientCount == 0; t++) Thread.Sleep(20);
        var ts = File.ReadAllBytes("android-sample.ts");
        relay.ResetStream();
        for (int off = 0; off < ts.Length; off += 1000) relay.Feed(ts.AsSpan(off, Math.Min(1000, ts.Length - off)));
        var got = new MemoryStream();
        var buf = new byte[65536];
        client.ReceiveTimeout = 2000;
        var stream = client.GetStream();
        try { while (got.Length < ts.Length - Podcam.Core.TsRelay.PatOffset(ts, 0)) { int n = stream.Read(buf); if (n <= 0) break; got.Write(buf, 0, n); } } catch (IOException) { }
        var expected = ts[Podcam.Core.TsRelay.PatOffset(ts, 0)..];  // empieza en el primer PAT/keyframe
        Assert.Equal(expected.Length, got.Length);
        Assert.Equal(expected, got.ToArray());
    }
}

public class PhoneControlTests
{
    const string Sample = "{\"v\":1,\"name\":\"Pixel 8\",\"platform\":\"android\",\"battery\":82," +
        "\"camera\":\"back\",\"cameras\":[\"back\",\"front\"]," +
        "\"zoom\":1.0,\"minZoom\":0.5,\"maxZoom\":8.0,\"zooms\":[0.5,1,2]," +
        "\"torch\":false,\"hasTorch\":true,\"mic\":true,\"paused\":false," +
        "\"focus\":\"auto\",\"lock\":false," +
        "\"width\":3840,\"height\":2160,\"fps\":30,\"mbps\":30}";

    /// <summary>Paquetes TS de estado como los genera el celular.</summary>
    static byte[] StatePackets(byte[] json, ref int cc, int pid = PhoneState.Pid, string magic = "PCS1")
    {
        var msg = new byte[6 + json.Length];
        Encoding.ASCII.GetBytes(magic).CopyTo(msg, 0);
        msg[4] = (byte)(json.Length >> 8); msg[5] = (byte)json.Length;
        json.CopyTo(msg, 6);
        var ms = new MemoryStream();
        for (int off = 0; off < msg.Length; off += 184)
        {
            var p = new byte[188];
            Array.Fill(p, (byte)0xFF);
            p[0] = 0x47;
            p[1] = (byte)((off == 0 ? 0x40 : 0) | (pid >> 8));
            p[2] = (byte)pid;
            p[3] = (byte)(0x10 | (cc++ & 0x0F));
            Array.Copy(msg, off, p, 4, Math.Min(184, msg.Length - off));
            ms.Write(p);
        }
        return ms.ToArray();
    }

    static List<PhoneState> Feed(params byte[][] chunks)
    {
        var demux = new TsDemuxer();
        var got = new List<PhoneState>();
        demux.State += got.Add;
        foreach (var c in chunks) demux.Feed(c);
        return got;
    }

    [Fact]
    public void ParsesStateInOnePacket()
    {
        int cc = 0;
        var small = Encoding.UTF8.GetBytes("{\"v\":1,\"name\":\"Ana\",\"battery\":-1,\"zooms\":[1],\"hasTorch\":true,\"camera\":\"front\"}");
        var ts = StatePackets(small, ref cc);
        Assert.Equal(188, ts.Length);
        var got = Feed(ts);
        Assert.Single(got);
        Assert.Equal("Ana", got[0].Name);
        Assert.Equal(-1, got[0].Battery);
        Assert.True(got[0].HasTorch);
        Assert.True(got[0].IsFront);
        Assert.True(got[0].Mic);            // clave ausente: valor por defecto
        Assert.Equal(new[] { 1.0 }, got[0].Zooms);
    }

    [Fact]
    public void ParsesStateAcrossPackets()
    {
        int cc = 14;  // el contador da la vuelta en mitad del mensaje
        var json = Encoding.UTF8.GetBytes(Sample);
        Assert.True(json.Length > 184);
        var ts = StatePackets(json, ref cc);
        Assert.True(ts.Length >= 188 * 2);
        var all = ts.Concat(ts).ToArray();
        // en trozos irregulares, como un socket
        var demux = new TsDemuxer();
        var got = new List<PhoneState>();
        demux.State += got.Add;
        for (int off = 0, step = 1; off < all.Length; step = (step * 5 + 3) % 97 + 1)
        {
            int n = Math.Min(step, all.Length - off);
            demux.Feed(all.AsSpan(off, n));
            off += n;
        }
        Assert.Equal(2, got.Count);
        var s = got[0];
        Assert.Equal("Pixel 8", s.Name);
        Assert.Equal("android", s.Platform);
        Assert.Equal(82, s.Battery);
        Assert.Equal(new[] { "back", "front" }, s.Cameras);
        Assert.Equal(new[] { 0.5, 1, 2 }, s.Zooms);
        Assert.Equal(0.5, s.MinZoom);
        Assert.Equal(8, s.MaxZoom);
        Assert.Equal(3840, s.Width);
        Assert.Equal(2160, s.Height);
        Assert.False(s.Paused);
        Assert.False(s.ManualFocus);
        Assert.Equal(Sample, s.Json);
    }

    [Fact]
    public void StateDoesNotDisturbVideo()
    {
        var data = File.ReadAllBytes(Path.Combine(AppContext.BaseDirectory, "android-sample.ts"));
        int cc = 0;
        var state = StatePackets(Encoding.UTF8.GetBytes(Sample), ref cc);
        var ms = new MemoryStream();
        int states = 0;
        for (int off = 0; off + 188 <= data.Length; off += 188)
        {
            if (off % (188 * 50) == 0) { ms.Write(StatePackets(Encoding.UTF8.GetBytes(Sample), ref cc)); states++; }
            ms.Write(data, off, 188);
        }
        var demux = new TsDemuxer();
        int video = 0, got = 0;
        demux.Video += (_, _, _) => video++;
        demux.State += _ => got++;
        demux.Feed(ms.ToArray());
        demux.Flush();
        Assert.Equal(30, video);
        Assert.Equal(states, got);
        Assert.True(state.Length > 0);
    }

    [Fact]
    public void IgnoresGarbageState()
    {
        int cc = 0;
        var good = Encoding.UTF8.GetBytes(Sample);
        // JSON invalido, firma equivocada, continuacion sin inicio, longitud excesiva y un paquete perdido
        var badJson = StatePackets(Encoding.UTF8.GetBytes("{\"v\":1,\"name\":"), ref cc);
        var notJson = StatePackets(Encoding.UTF8.GetBytes("hola mundo"), ref cc);
        var badMagic = StatePackets(good, ref cc, magic: "XXXX");
        var orphan = StatePackets(good, ref cc).AsSpan(188).ToArray();
        var tooLong = StatePackets(new byte[5000], ref cc);
        var lost = StatePackets(Encoding.UTF8.GetBytes(Sample + new string(' ', 300)), ref cc);
        var lostMiddle = lost.AsSpan(0, 188).ToArray().Concat(lost.AsSpan(376).ToArray()).ToArray();
        var wrongType = StatePackets(Encoding.UTF8.GetBytes("{\"zoom\":\"mucho\",\"cameras\":7}"), ref cc);
        var nulls = StatePackets(Encoding.UTF8.GetBytes("{\"name\":null,\"zooms\":null,\"cameras\":null}"), ref cc);
        var after = StatePackets(good, ref cc);
        var got = Feed(badJson, notJson, badMagic, orphan, tooLong, lostMiddle, wrongType, nulls, after, new byte[188].Select(_ => (byte)0x47).ToArray());
        Assert.Equal(2, got.Count);          // el de claves nulas (valores por defecto) y el bueno
        Assert.Equal("", got[0].Name);
        Assert.Empty(got[0].Zooms);
        Assert.Equal("Pixel 8", got[1].Name);
        Assert.Null(PhoneState.Parse(Encoding.UTF8.GetBytes("[1,2]")));
        Assert.Null(PhoneState.Parse(ReadOnlySpan<byte>.Empty));
    }

    [Fact]
    public void BuildsCommandLines()
    {
        Assert.Equal("{\"cmd\":\"zoom\",\"value\":2}\n", PhoneCommands.Zoom(2));
        Assert.Equal("{\"cmd\":\"zoom\",\"value\":0.5}\n", PhoneCommands.Zoom(0.5));
        Assert.Equal("{\"cmd\":\"camera\",\"value\":\"front\"}\n", PhoneCommands.Camera(true));
        Assert.Equal("{\"cmd\":\"camera\",\"value\":\"back\"}\n", PhoneCommands.Camera(false));
        Assert.Equal("{\"cmd\":\"torch\",\"value\":true}\n", PhoneCommands.Torch(true));
        Assert.Equal("{\"cmd\":\"mic\",\"value\":false}\n", PhoneCommands.Mic(false));
        Assert.Equal("{\"cmd\":\"pause\",\"value\":true}\n", PhoneCommands.Pause(true));
        Assert.Equal("{\"cmd\":\"focus\",\"value\":\"manual\"}\n", PhoneCommands.Focus(true));
        Assert.Equal("{\"cmd\":\"focus\",\"value\":\"auto\"}\n", PhoneCommands.Focus(false));
        Assert.Equal("{\"cmd\":\"lock\",\"value\":true}\n", PhoneCommands.Lock(true));
        // la coma decimal de la configuracion regional no se cuela en el JSON
        var before = System.Globalization.CultureInfo.CurrentCulture;
        try
        {
            System.Globalization.CultureInfo.CurrentCulture = new System.Globalization.CultureInfo("es-CO");
            Assert.Equal("{\"cmd\":\"zoom\",\"value\":1.5}\n", PhoneCommands.Zoom(1.5));
        }
        finally { System.Globalization.CultureInfo.CurrentCulture = before; }
    }

    [Fact]
    public void WritesCommandsOnTheSameSocket()
    {
        // El "celular" escucha; el computador lee video y escribe comandos por la misma conexion.
        var listener = new System.Net.Sockets.TcpListener(IPAddress.Loopback, 0);
        listener.Start();
        try
        {
            int port = ((IPEndPoint)listener.LocalEndpoint).Port;
            using var pc = new System.Net.Sockets.Socket(System.Net.Sockets.SocketType.Stream, System.Net.Sockets.ProtocolType.Tcp);
            pc.Connect(IPAddress.Loopback, port);
            using var phone = listener.AcceptSocket();
            var writer = new PhoneCommandWriter(pc);
            Assert.True(writer.Send(PhoneCommands.Zoom(2)));
            Assert.True(writer.Send("{\"cmd\":\"torch\",\"value\":true}"));   // sin \n: se anade
            Assert.False(writer.Send(new string('x', 2000)));
            phone.ReceiveTimeout = 3000;
            var expected = "{\"cmd\":\"zoom\",\"value\":2}\n{\"cmd\":\"torch\",\"value\":true}\n";
            var buf = new byte[256];
            int n = 0;
            while (n < expected.Length) { int r = phone.Receive(buf, n, buf.Length - n, System.Net.Sockets.SocketFlags.None); if (r <= 0) break; n += r; }
            Assert.Equal(expected, Encoding.UTF8.GetString(buf, 0, n));
            pc.Dispose();
            Assert.False(writer.Send(PhoneCommands.Mic(true)));   // conexion cerrada: no lanza
        }
        finally { listener.Stop(); }
    }
}

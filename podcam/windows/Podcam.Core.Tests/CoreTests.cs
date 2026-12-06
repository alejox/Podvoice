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

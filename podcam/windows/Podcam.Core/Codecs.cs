namespace Podcam.Core;

public static class PodcamProtocol
{
    public const int Port = 4747;
    public const string BonjourType = "_podcam._tcp";
}

public static class H264
{
    /// <summary>Divide Annex B en NALs (sin start codes).</summary>
    public static List<ArraySegment<byte>> NalUnits(byte[] d)
    {
        var starts = new List<(int sc, int nal)>();
        for (int i = 0; i + 2 < d.Length;)
        {
            if (d[i] == 0 && d[i + 1] == 0 && d[i + 2] == 1)
            {
                starts.Add((i > 0 && d[i - 1] == 0 ? i - 1 : i, i + 3));
                i += 3;
            }
            else i++;
        }
        var units = new List<ArraySegment<byte>>();
        for (int k = 0; k < starts.Count; k++)
        {
            int end = k + 1 < starts.Count ? starts[k + 1].sc : d.Length;
            if (end > starts[k].nal) units.Add(new ArraySegment<byte>(d, starts[k].nal, end - starts[k].nal));
        }
        return units;
    }

    public static IEnumerable<int> NalTypes(byte[] d) => NalUnits(d).Select(n => n[0] & 0x1F);

    public static bool IsKeyFrame(byte[] d) => NalTypes(d).Contains(5);
}

public static class Adts
{
    public static readonly int[] SampleRates = { 96000, 88200, 64000, 48000, 44100, 32000, 24000, 22050, 16000, 12000, 11025, 8000, 7350 };

    public readonly record struct Frame(byte[] Payload, int SampleRate, int Channels);

    public static List<Frame> Frames(byte[] b)
    {
        var list = new List<Frame>();
        int i = 0;
        while (i + 7 <= b.Length)
        {
            if (b[i] != 0xFF || (b[i + 1] & 0xF0) != 0xF0) { i++; continue; }
            int len = ((b[i + 3] & 3) << 11) | (b[i + 4] << 3) | (b[i + 5] >> 5);
            int hdr = (b[i + 1] & 1) == 0 ? 9 : 7;
            if (len < hdr || i + len > b.Length) break;
            int freq = (b[i + 2] >> 2) & 0x0F;
            int ch = ((b[i + 2] & 1) << 2) | (b[i + 3] >> 6);
            list.Add(new Frame(b[(i + hdr)..(i + len)], freq < SampleRates.Length ? SampleRates[freq] : 48000, Math.Max(ch, 1)));
            i += len;
        }
        return list;
    }

    /// <summary>AudioSpecificConfig de AAC-LC (para el decodificador de Media Foundation).</summary>
    public static byte[] AudioSpecificConfig(int sampleRate, int channels)
    {
        int freq = Math.Max(Array.IndexOf(SampleRates, sampleRate), 0);
        return new[] { (byte)((2 << 3) | (freq >> 1)), (byte)(((freq & 1) << 7) | (channels << 3)) };
    }
}

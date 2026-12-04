namespace Podcam.Core;

/// <summary>
/// Demuxer MPEG-TS incremental (mismo formato que generan las apps Android e iOS):
/// entrega access units H.264 (Annex B) y frames ADTS con su PTS en microsegundos.
/// </summary>
public sealed class TsDemuxer
{
    public event Action<byte[], long, bool>? Video;   // (annexB, ptsUs, keyFrame)
    public event Action<byte[], long>? Audio;         // (adts, ptsUs)

    private byte[] _buf = new byte[0];
    private int _len;
    private int? _pmtPid, _videoPid, _audioPid;
    private readonly Dictionary<int, (MemoryStream data, long? pts)> _pes = new();

    public void Reset()
    {
        _len = 0; _pmtPid = _videoPid = _audioPid = null; _pes.Clear();
    }

    public void Feed(ReadOnlySpan<byte> bytes)
    {
        if (_len + bytes.Length > _buf.Length) Array.Resize(ref _buf, Math.Max(_buf.Length * 2, _len + bytes.Length));
        bytes.CopyTo(_buf.AsSpan(_len));
        _len += bytes.Length;
        int i = 0;
        while (i + 188 <= _len)
        {
            if (_buf[i] != 0x47 || (i + 188 < _len && _buf[i + 188] != 0x47)) { i++; continue; }
            ParsePacket(_buf.AsSpan(i, 188));
            i += 188;
        }
        if (i > 0) { Buffer.BlockCopy(_buf, i, _buf, 0, _len - i); _len -= i; }
        if (_len > 188 * 4000) _len = 0;
    }

    public void Flush()
    {
        foreach (var pid in _pes.Keys.ToList()) Emit(pid);
    }

    private void ParsePacket(ReadOnlySpan<byte> p)
    {
        bool pusi = (p[1] & 0x40) != 0;
        int pid = ((p[1] & 0x1F) << 8) | p[2];
        int afc = (p[3] >> 4) & 3;
        int i = 4;
        if (afc == 2 || afc == 3) i += 1 + p[4];
        if ((afc & 1) == 0 || i >= 188) return;
        var payload = p[i..];

        if (pid == 0) { if (pusi) ParsePat(payload); return; }
        if (pid == _pmtPid) { if (pusi) ParsePmt(payload); return; }
        if (pid != _videoPid && pid != _audioPid) return;

        if (pusi)
        {
            Emit(pid);
            if (payload.Length < 9 || payload[0] != 0 || payload[1] != 0 || payload[2] != 1) return;
            int hdrLen = payload[8];
            long? pts = null;
            if ((payload[7] & 0x80) != 0 && payload.Length >= 14) pts = DecodePts(payload[9..]);
            int start = 9 + hdrLen;
            if (start > payload.Length) return;
            var ms = new MemoryStream();
            ms.Write(payload[start..]);
            _pes[pid] = (ms, pts);
        }
        else if (_pes.TryGetValue(pid, out var e)) e.data.Write(payload);
    }

    private void Emit(int pid)
    {
        if (!_pes.Remove(pid, out var e) || e.data.Length == 0) return;
        var data = e.data.ToArray();
        long ptsUs = (e.pts ?? 0) * 100 / 9;
        if (pid == _videoPid) Video?.Invoke(data, ptsUs, H264.IsKeyFrame(data));
        else Audio?.Invoke(data, ptsUs);
    }

    private static long DecodePts(ReadOnlySpan<byte> b) =>
        ((long)(b[0] & 0x0E) << 29) | ((long)b[1] << 22) | ((long)(b[2] & 0xFE) << 14) | ((long)b[3] << 7) | ((long)b[4] >> 1);

    private static ReadOnlySpan<byte> Section(ReadOnlySpan<byte> payload)
    {
        if (payload.Length < 2) return default;
        int start = 1 + payload[0];
        if (start + 3 > payload.Length) return default;
        int len = ((payload[start + 1] & 0x0F) << 8) | payload[start + 2];
        if (start + 3 + len > payload.Length) return default;
        return payload.Slice(start, 3 + len);
    }

    private void ParsePat(ReadOnlySpan<byte> payload)
    {
        var s = Section(payload);
        if (s.Length < 12 || s[0] != 0) return;
        for (int i = 8; i + 4 <= s.Length - 4; i += 4)
        {
            int program = (s[i] << 8) | s[i + 1];
            if (program != 0) { _pmtPid = ((s[i + 2] & 0x1F) << 8) | s[i + 3]; return; }
        }
    }

    private void ParsePmt(ReadOnlySpan<byte> payload)
    {
        var s = Section(payload);
        if (s.Length < 16 || s[0] != 2) return;
        int i = 12 + (((s[10] & 0x0F) << 8) | s[11]);
        while (i + 5 <= s.Length - 4)
        {
            int type = s[i], pid = ((s[i + 1] & 0x1F) << 8) | s[i + 2], esLen = ((s[i + 3] & 0x0F) << 8) | s[i + 4];
            if (type == 0x1B) _videoPid = pid;
            if (type == 0x0F) _audioPid = pid;
            i += 5 + esLen;
        }
    }
}

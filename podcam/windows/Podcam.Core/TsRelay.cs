using System.Collections.Concurrent;
using System.Net;
using System.Net.Sockets;

namespace Podcam.Core;

/// <summary>
/// Reenvia el MPEG-TS del celular (en su resolucion original) a 127.0.0.1:4748 para que OBS lo abra
/// (plugin Podcam o "Fuente multimedia"), llegue el celular por USB o por WiFi.
/// Las lineas que escriba el cliente (comandos del dock de OBS) se entregan en <see cref="CommandReceived"/>.
/// </summary>
public sealed class TsRelay : IDisposable
{
    public const int Port = 4748;
    public static readonly string Url = $"tcp://127.0.0.1:{Port}";
    const int Packet = 188;
    const int MaxPending = 16 * 1024 * 1024;
    const int MaxLine = 1024;

    sealed class Client
    {
        public required Socket Socket;
        public bool WaitingKey = true;
        public readonly BlockingCollection<byte[]> Queue = new();
        public long Pending;
    }

    readonly ConcurrentDictionary<Client, byte> _clients = new();
    readonly object _feedLock = new();
    TcpListener? _listener;
    int _phase;

    /// <summary>Linea de comando recibida de un cliente, sin el salto de linea. Se invoca desde un hilo propio.</summary>
    public event Action<string>? CommandReceived;

    /// <summary>Puerto en el que escucha (distinto de <see cref="Port"/> solo en pruebas).</summary>
    public int BoundPort { get; private set; }

    public int ClientCount => _clients.Count;
    public string? Error { get; private set; }

    public void Start(int port = Port)
    {
        try
        {
            _listener = new TcpListener(IPAddress.Loopback, port);
            _listener.Start();
            BoundPort = ((IPEndPoint)_listener.LocalEndpoint).Port;
            new Thread(AcceptLoop) { IsBackground = true, Name = "podcam-relay" }.Start();
        }
        catch (SocketException e) { Error = $"Salida para OBS no disponible: {e.Message}"; }
    }

    /// <summary>Llamar al conectar con un celular: el flujo nuevo empieza alineado a paquetes TS.</summary>
    public void ResetStream()
    {
        lock (_feedLock)
        {
            _phase = 0;
            foreach (var c in _clients.Keys) c.WaitingKey = true;
        }
    }

    public void Feed(ReadOnlySpan<byte> data)
    {
        lock (_feedLock)
        {
            int start = _phase;
            _phase = (_phase + data.Length) % Packet;
            foreach (var c in _clients.Keys)
            {
                if (Interlocked.Read(ref c.Pending) > MaxPending) c.WaitingKey = true; // OBS va lento
                var chunk = data;
                if (c.WaitingKey)
                {
                    int i = PatOffset(data, start);
                    if (i < 0) continue;
                    chunk = data[i..];
                    c.WaitingKey = false;
                }
                try
                {
                    c.Queue.Add(chunk.ToArray());
                    Interlocked.Add(ref c.Pending, chunk.Length);
                }
                catch (InvalidOperationException) { } // el cliente ya cerro
            }
        }
    }

    /// <summary>Posicion del primer paquete con PAT (PID 0, inicio de seccion) alineado a 188 bytes, o -1.</summary>
    public static int PatOffset(ReadOnlySpan<byte> b, int phase)
    {
        for (int i = phase == 0 ? 0 : Packet - phase; i + 3 <= b.Length; i += Packet)
            if (b[i] == 0x47 && (b[i + 1] & 0x40) != 0 && (b[i + 1] & 0x1F) == 0 && b[i + 2] == 0) return i;
        return -1;
    }

    void AcceptLoop()
    {
        while (_listener != null)
        {
            Socket s;
            try { s = _listener.AcceptSocket(); } catch { return; }
            s.NoDelay = true;
            var c = new Client { Socket = s };
            _clients[c] = 0;
            new Thread(() => SendLoop(c)) { IsBackground = true }.Start();
            new Thread(() => ReceiveLoop(c)) { IsBackground = true }.Start();
        }
    }

    /// <summary>Lee lineas de comando del cliente; al cerrar el cliente, termina tambien su envio.</summary>
    void ReceiveLoop(Client c)
    {
        var line = new List<byte>();
        var buf = new byte[1024];
        try
        {
            while (true)
            {
                int n = c.Socket.Receive(buf);
                if (n <= 0) break;
                for (int i = 0; i < n; i++)
                {
                    if (buf[i] == (byte)'\n')
                    {
                        if (line.Count > 0 && line.Count <= MaxLine)
                            CommandReceived?.Invoke(System.Text.Encoding.UTF8.GetString(line.ToArray()));
                        line.Clear();
                    }
                    else if (line.Count <= MaxLine) line.Add(buf[i]); // demasiado larga: se descarta al terminar
                }
            }
        }
        catch { }
        finally { try { c.Queue.CompleteAdding(); } catch { } }
    }

    void SendLoop(Client c)
    {
        try
        {
            foreach (var chunk in c.Queue.GetConsumingEnumerable())
            {
                c.Socket.Send(chunk);
                Interlocked.Add(ref c.Pending, -chunk.Length);
            }
        }
        catch { }
        finally
        {
            _clients.TryRemove(c, out _);
            c.Socket.Dispose();
        }
    }

    public void Dispose()
    {
        var l = _listener;
        _listener = null;
        l?.Stop();
        foreach (var c in _clients.Keys) { c.Queue.CompleteAdding(); c.Socket.Dispose(); }
    }
}

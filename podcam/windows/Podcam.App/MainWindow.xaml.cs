using System.Collections.ObjectModel;
using System.IO;
using System.Net.Sockets;
using System.Windows;
using System.Windows.Input;
using System.Windows.Media;
using System.Windows.Media.Imaging;
using System.Windows.Threading;
using NAudio.CoreAudioApi;
using NAudio.Wave;
using Podcam.Core;

namespace Podcam.App;

public partial class MainWindow : Window
{
    readonly ObservableCollection<PhoneSource> _sources = new();
    readonly DispatcherTimer _scanTimer = new() { Interval = TimeSpan.FromSeconds(3) };
    readonly DispatcherTimer _statsTimer = new() { Interval = TimeSpan.FromSeconds(1) };
    readonly WriteableBitmap _bitmap = new(960, 540, 96, 96, PixelFormats.Bgra32, null);

    readonly TsRelay _relay = new();
    readonly Updater _updater = new();
    readonly DispatcherTimer _updateTimer = new() { Interval = TimeSpan.FromMinutes(30) };
    Session? _session;
    PhoneSource? _wanted;   // si la conexion se corta sola, se reintenta
    bool _scanning, _vcamActive;
    int _previewPending;

    public MainWindow()
    {
        InitializeComponent();
        Native.pc_init();
        _relay.Start();
        ObsUrl.Text = TsRelay.Url;
        VersionLabel.Text = $"VERSION {_updater.CurrentVersion}";
        _updater.Changed += () => Dispatcher.BeginInvoke(() =>
        {
            UpdateStatus.Text = _updater.Status ?? "";
            UpdateButton.Visibility = _updater.ReadyVersion != null ? Visibility.Visible : Visibility.Collapsed;
            InstallUpdateIfIdle();
        });
        _updateTimer.Tick += async (_, _) => { await _updater.CheckAsync(); InstallUpdateIfIdle(); };
        _updateTimer.Start();
        Preview.Source = _bitmap;
        Sources.ItemsSource = _sources;
        ManualHost.Text = Settings.Get("host") ?? "";
        MonitorAudio.IsChecked = Settings.Get("monitor") == "1";
        _scanTimer.Tick += async (_, _) => await ScanAsync();
        _scanTimer.Start();
        _statsTimer.Tick += (_, _) => UpdateStats();
        _statsTimer.Start();
        Loaded += async (_, _) =>
        {
            _ = _updater.CheckAsync();
            await ScanAsync();
            if (Settings.Get("vcam") == "1") VirtualCamera.IsChecked = true;
            else UpdateVcamStatus();
        };
        Closed += (_, _) =>
        {
            _session?.Dispose();
            _relay.Dispose();
            if (_vcamActive) Native.pc_vcam_stop();
        };
    }

    // ------------------------------------------------------------- Descubrimiento

    async Task ScanAsync()
    {
        if (_scanning) return;
        _scanning = true;
        try
        {
            var found = await Discovery.ScanAsync();
            var current = _session?.Source;
            if (current != null && !found.Any(s => s.Id == current.Id)) found.Insert(0, current);
            var ids = found.Select(s => s.Id).ToHashSet();
            foreach (var old in _sources.Where(s => !ids.Contains(s.Id)).ToList()) _sources.Remove(old);
            foreach (var s in found.Where(s => !_sources.Any(x => x.Id == s.Id))) _sources.Add(s);
            EmptyHint.Visibility = _sources.Count == 0 ? Visibility.Visible : Visibility.Collapsed;
        }
        finally { _scanning = false; }
    }

    void Sources_MouseUp(object sender, MouseButtonEventArgs e) { if (Sources.SelectedItem is PhoneSource s) Connect(s); }
    void Sources_KeyUp(object sender, KeyEventArgs e) { if (e.Key == Key.Enter && Sources.SelectedItem is PhoneSource s) Connect(s); }
    void ManualHost_KeyUp(object sender, KeyEventArgs e) { if (e.Key == Key.Enter) ConnectManual_Click(sender, e); }

    void ConnectManual_Click(object sender, RoutedEventArgs e)
    {
        var host = ManualHost.Text.Trim();
        if (host.Length == 0) return;
        Settings.Set("host", host);
        Connect(PhoneSource.Wifi(host));
    }

    void Disconnect_Click(object sender, RoutedEventArgs e)
    {
        _wanted = null;
        Disconnect("Elige un celular para conectar");
        InstallUpdateIfIdle();
    }

    void Update_Click(object sender, RoutedEventArgs e) { if (_updater.Install()) Close(); }

    /// <summary>Con una version nueva descargada y sin celular conectado, se actualiza y se reabre sola.</summary>
    void InstallUpdateIfIdle()
    {
        if (_updater.ReadyVersion == null || _session != null || _wanted != null) return;
        if (_updater.Install()) Close();
    }

    void CopyObsUrl_Click(object sender, RoutedEventArgs e) => Clipboard.SetText(TsRelay.Url);

    // ------------------------------------------------------------- Conexion

    void Connect(PhoneSource source)
    {
        if (_session?.Source.Id == source.Id && _session.IsAlive) return;
        _session?.Dispose();
        _wanted = source;
        _relay.ResetStream();
        Status.Text = $"Conectando a {source.Title}…";
        DisconnectButton.Visibility = Visibility.Visible;
        var session = new Session(source, MonitorAudio.IsChecked == true, _vcamActive, _relay);
        session.FrameReady += OnFrameReady;
        session.Connected += () => Dispatcher.BeginInvoke(() => { if (_session == session) Status.Text = $"Conectado a {source.Title} · esperando video…"; });
        session.Closed += reason => Dispatcher.BeginInvoke(() =>
        {
            if (_session != session) return;
            Disconnect(reason);
            if (_wanted?.Id != source.Id) return;
            // Se corto sola (celular bloqueado, app cerrada, cable...): reintenta cada 2 s.
            Status.Text = $"{reason} · reintentando… (abre Podcam en el celular)";
            DisconnectButton.Visibility = Visibility.Visible;
            var retry = new DispatcherTimer { Interval = TimeSpan.FromSeconds(2) };
            retry.Tick += (_, _) => { retry.Stop(); if (_session == null && _wanted?.Id == source.Id) Connect(source); };
            retry.Start();
        });
        _session = session;
        session.Start();
    }

    void Disconnect(string message)
    {
        _session?.Dispose();
        _session = null;
        Status.Text = message;
        Stats.Text = "";
        DisconnectButton.Visibility = Visibility.Collapsed;
        ClearPreview();
    }

    void OnFrameReady(Session s)
    {
        // Como mucho una actualizacion pendiente: si la UI va lenta, se descartan frames de la vista previa.
        if (Interlocked.Exchange(ref _previewPending, 1) == 1) return;
        Dispatcher.BeginInvoke(DispatcherPriority.Render, () =>
        {
            _previewPending = 0;
            if (_session != s) return;
            _bitmap.Lock();
            try
            {
                if (s.Decoder?.Preview(_bitmap.BackBuffer, _bitmap.BackBufferStride) == true)
                    _bitmap.AddDirtyRect(new Int32Rect(0, 0, _bitmap.PixelWidth, _bitmap.PixelHeight));
            }
            finally { _bitmap.Unlock(); }
        });
    }

    void ClearPreview()
    {
        _bitmap.Lock();
        unsafe { new Span<byte>((void*)_bitmap.BackBuffer, _bitmap.BackBufferStride * _bitmap.PixelHeight).Clear(); }
        _bitmap.AddDirtyRect(new Int32Rect(0, 0, _bitmap.PixelWidth, _bitmap.PixelHeight));
        _bitmap.Unlock();
    }

    void UpdateStats()
    {
        if (_vcamActive) UpdateVcamStatus();
        ObsStatus.Text = _relay.Error ?? (_relay.ClientCount > 0 ? "OBS conectado" : "OBS sin conectar");
        if (_session is not { } s) return;
        var (frames, bytes) = s.TakeCounters();
        if (frames == 0) { Stats.Text = "sin video"; return; }
        var (w, h) = s.Decoder?.SourceSize ?? (0, 0);
        Stats.Text = $"{w}×{h} · {frames} fps · {bytes * 8 / 1_000_000.0:0.0} Mbps";
        if (Status.Text.EndsWith("esperando video…")) Status.Text = $"Conectado a {s.Source.Title}";
    }

    // ------------------------------------------------------------- Salidas

    void MonitorAudio_Changed(object sender, RoutedEventArgs e)
    {
        bool on = MonitorAudio.IsChecked == true;
        Settings.Set("monitor", on ? "1" : "0");
        if (_session != null) _session.MonitorAudio = on;
    }

    async void VirtualCamera_Changed(object sender, RoutedEventArgs e)
    {
        bool want = VirtualCamera.IsChecked == true;
        Settings.Set("vcam", want ? "1" : "0");
        if (want == _vcamActive) return;
        if (!want)
        {
            await Task.Run(Native.pc_vcam_stop);
            _vcamActive = false;
            if (_session != null) _session.VirtualCameraOutput = false;
            UpdateVcamStatus();
            return;
        }
        if (Native.pc_vcam_supported() == 0)
        {
            VcamStatus.Text = "La camara virtual integrada requiere Windows 11. En Windows 10 usa OBS con Fuente multimedia.";
            VirtualCamera.IsChecked = false;
            return;
        }
        VcamStatus.Text = "Creando camara…";
        int hr = await Task.Run(() => { Native.pc_init(); return Native.pc_vcam_start(Native.VirtualCameraClsid); });
        if (hr < 0)
        {
            VcamStatus.Text = hr == unchecked((int)0x80040154)
                ? "La camara no esta registrada: reinstala Podcam."
                : $"No se pudo crear la camara ({Native.Hr(hr)}).";
            VirtualCamera.IsChecked = false;
            return;
        }
        _vcamActive = true;
        if (_session != null) _session.VirtualCameraOutput = true;
        UpdateVcamStatus();
    }

    void UpdateVcamStatus()
    {
        if (!_vcamActive) { VcamStatus.Text = "Activala y elige \"Podcam\" como camara en Zoom, Teams, Meet, OBS…"; return; }
        VcamStatus.Text = Native.pc_vcam_in_use() == 1
            ? "Activa: una app esta usando la camara Podcam."
            : "Activa: elige \"Podcam\" en tu app de videollamadas.";
    }
}

/// <summary>Una conexion con un celular: socket -> demux -> decodificacion -> vista previa / camara virtual / audio.</summary>
sealed class Session : IDisposable
{
    public PhoneSource Source { get; }
    public VideoDecoder? Decoder { get; private set; }
    public event Action<Session>? FrameReady;
    public event Action? Connected;
    public event Action<string>? Closed;
    public bool IsAlive => !_cts.IsCancellationRequested;

    readonly CancellationTokenSource _cts = new();
    readonly TsDemuxer _demux = new();
    readonly TsRelay _relay;
    Socket? _socket;
    AudioDecoder? _audio;
    WasapiOut? _player;
    BufferedWaveProvider? _buffer;
    volatile bool _monitor;
    bool _vcam;
    int _frames;
    long _bytes;

    public Session(PhoneSource source, bool monitorAudio, bool virtualCamera, TsRelay relay)
    {
        Source = source;
        _relay = relay;
        _monitor = monitorAudio;
        _vcam = virtualCamera;
    }

    public bool MonitorAudio { set { _monitor = value; if (!value) StopPlayer(); } }

    public bool VirtualCameraOutput
    {
        set { _vcam = value; if (Decoder != null) Decoder.VirtualCameraOutput = value; }
    }

    public (int frames, long bytes) TakeCounters() => (Interlocked.Exchange(ref _frames, 0), Interlocked.Exchange(ref _bytes, 0));

    public void Start() => new Thread(Run) { IsBackground = true, Name = "podcam-session" }.Start();

    void Run()
    {
        string reason = "Desconectado";
        try
        {
            Native.pc_init();
            Decoder = new VideoDecoder();
            Decoder.VirtualCameraOutput = _vcam;
            _audio = new AudioDecoder();
            _demux.Video += (au, pts, _) =>
            {
                int n = Decoder.Decode(au, pts);
                if (n > 0) { Interlocked.Add(ref _frames, n); FrameReady?.Invoke(this); }
            };
            _demux.Audio += (adts, _) => { if (_monitor) foreach (var f in Adts.Frames(adts)) Play(f); };

            _socket = Source.Open();
            Connected?.Invoke();
            var buf = new byte[256 * 1024];
            while (!_cts.IsCancellationRequested)
            {
                int n = _socket.Receive(buf);
                if (n <= 0) { reason = "El celular cerro la conexion"; break; }
                Interlocked.Add(ref _bytes, n);
                _relay.Feed(buf.AsSpan(0, n));
                _demux.Feed(buf.AsSpan(0, n));
            }
        }
        catch (Exception e) when (e is SocketException or IOException or InvalidOperationException or ObjectDisposedException)
        {
            reason = _cts.IsCancellationRequested ? "Desconectado" : $"Desconectado: {e.Message}";
        }
        finally
        {
            if (!_cts.IsCancellationRequested) Closed?.Invoke(reason);
            Cleanup();
        }
    }

    void Play(Adts.Frame f)
    {
        var pcm = _audio!.Decode(f);
        if (pcm.IsEmpty) return;
        if (_buffer == null || _buffer.WaveFormat.SampleRate != f.SampleRate || _buffer.WaveFormat.Channels != f.Channels)
        {
            StopPlayer();
            _buffer = new BufferedWaveProvider(WaveFormat.CreateIeeeFloatWaveFormat(f.SampleRate, f.Channels))
            { BufferDuration = TimeSpan.FromMilliseconds(400), DiscardOnBufferOverflow = true };
            _player = new WasapiOut(AudioClientShareMode.Shared, true, 60);
            _player.Init(_buffer);
            _player.Play();
        }
        // Si se acumula retraso (> 150 ms), vacia el buffer.
        if (_buffer.BufferedDuration > TimeSpan.FromMilliseconds(150)) _buffer.ClearBuffer();
        var bytes = System.Runtime.InteropServices.MemoryMarshal.AsBytes(pcm);
        _buffer.AddSamples(bytes.ToArray(), 0, bytes.Length);
    }

    void StopPlayer()
    {
        _player?.Stop();
        _player?.Dispose();
        _player = null;
        _buffer = null;
    }

    void Cleanup()
    {
        StopPlayer();
        _socket?.Dispose();
        Decoder?.Dispose();
        Decoder = null;
        _audio?.Dispose();
    }

    public void Dispose()
    {
        if (_cts.IsCancellationRequested) return;
        _cts.Cancel();
        try { _socket?.Shutdown(SocketShutdown.Both); } catch { }
        _socket?.Dispose();
    }
}

static class Settings
{
    static readonly string Dir = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.ApplicationData), "Podcam");
    static string FileFor(string key) => Path.Combine(Dir, key + ".txt");
    public static string? Get(string key) { try { return File.ReadAllText(FileFor(key)); } catch { return null; } }
    public static void Set(string key, string value) { try { Directory.CreateDirectory(Dir); File.WriteAllText(FileFor(key), value); } catch { } }
}

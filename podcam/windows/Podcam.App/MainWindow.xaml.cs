using System.Collections.ObjectModel;
using System.ComponentModel;
using System.Diagnostics;
using System.Globalization;
using System.IO;
using System.Net.Sockets;
using System.Runtime.InteropServices;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Controls.Primitives;
using System.Windows.Input;
using System.Windows.Interop;
using System.Windows.Media;
using System.Windows.Media.Imaging;
using System.Windows.Threading;
using NAudio.CoreAudioApi;
using NAudio.Wave;
using Podcam.Core;

namespace Podcam.App;

public partial class MainWindow : Window
{
    static readonly CultureInfo Es = CultureInfo.GetCultureInfo("es");

    readonly ObservableCollection<PhoneSource> _sources = new();
    readonly DispatcherTimer _scanTimer = new() { Interval = TimeSpan.FromSeconds(3) };
    readonly DispatcherTimer _statsTimer = new() { Interval = TimeSpan.FromSeconds(1) };
    readonly DispatcherTimer _saveTimer = new() { Interval = TimeSpan.FromMilliseconds(500) };
    readonly WriteableBitmap _bitmap = new(960, 540, 96, 96, PixelFormats.Bgra32, null);

    readonly TsRelay _relay = new();
    readonly Updater _updater = new();
    readonly DispatcherTimer _updateTimer = new() { Interval = TimeSpan.FromMinutes(30) };
    Session? _session;
    PhoneSource? _wanted;   // si la conexion se corta sola, se reintenta
    PhoneState? _state;     // ultimo estado recibido del celular conectado (null: app antigua o sin celular)
    PcAdjust _adjust = PcAdjust.Neutral;
    string _zoomKey = "";
    bool _scanning, _vcamActive, _hasVideo;
    bool _loading = true;   // mientras se carga la ventana, los deslizadores no aplican ni guardan nada
    int _previewPending;

    public MainWindow()
    {
        InitializeComponent();
        Native.pc_init();
        // Comandos que llegan del dock de OBS: van al celular por la misma conexion.
        _relay.CommandReceived += line => Dispatcher.BeginInvoke(() => Send(line));
        _relay.Start();
        ObsUrl.Text = TsRelay.Url;
        ObsPlugin.UpdateIfOutdated(_updater.CurrentVersion);
        RefreshObsPlugin(null);
        VersionLabel.Text = $"PODCAM {_updater.CurrentVersion}";
        _updater.Changed += () => Dispatcher.BeginInvoke(() =>
        {
            UpdateVersionStatus();
            InstallUpdateIfIdle();
        });
        _updateTimer.Tick += async (_, _) => { await _updater.CheckAsync(); InstallUpdateIfIdle(); };
        _updateTimer.Start();
        Preview.Source = _bitmap;
        SourceList.ItemsSource = _sources;
        PopupSources.ItemsSource = _sources;
        ManualHost.Text = Settings.Get("host") ?? "";
        MonitorAudio.IsChecked = Settings.Get("monitor") == "1";

        // Ajustes de imagen y volumen guardados
        _adjust = PcAdjust.Parse(Settings.Get("adjust"));
        _adjust.ZoomPermille = Math.Min(_adjust.ZoomPermille, 3000);
        VolumeSlider.Value = int.TryParse(Settings.Get("volume"), out int vol) ? Math.Clamp(vol, 0, 100) : 80;
        VolumeValue.Text = $"{(int)VolumeSlider.Value} %";
        ShowAdjust();
        _loading = false;
        _saveTimer.Tick += (_, _) => SaveAdjust();

        UpdateVersionStatus();
        ApplyState(null);
        UpdateView();
        _scanTimer.Tick += async (_, _) => await ScanAsync();
        _scanTimer.Start();
        _statsTimer.Tick += (_, _) => UpdateStats();
        _statsTimer.Start();
        SourceInitialized += (_, _) => DarkTitleBar();
        Loaded += async (_, _) =>
        {
            _ = _updater.CheckAsync();
            await ScanAsync();
            if (Settings.Get("vcam") == "1") VirtualCamera.IsChecked = true;
            else UpdateVcamStatus();
        };
        Closed += (_, _) =>
        {
            SaveAdjust();
            _session?.Dispose();
            _relay.Dispose();
            if (_vcamActive) Native.pc_vcam_stop();
        };
    }

    [DllImport("dwmapi.dll")]
    static extern int DwmSetWindowAttribute(IntPtr hwnd, int attribute, ref int value, int size);

    /// <summary>Barra de titulo oscura (Windows 10 2004 o posterior; si no se puede, se queda como esta).</summary>
    void DarkTitleBar()
    {
        try
        {
            int on = 1;
            DwmSetWindowAttribute(new WindowInteropHelper(this).Handle, 20 /* DWMWA_USE_IMMERSIVE_DARK_MODE */, ref on, sizeof(int));
        }
        catch (Exception e) when (e is DllNotFoundException or EntryPointNotFoundException) { }
    }

    Brush Res(string key) => (Brush)FindResource(key);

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
            EmptyHint.Visibility = PopupEmpty.Visibility = _sources.Count == 0 ? Visibility.Visible : Visibility.Collapsed;
        }
        finally { _scanning = false; }
    }

    void PhoneButton_Click(object sender, RoutedEventArgs e)
    {
        PopupHost.Text = ManualHost.Text;
        PhonePopup.IsOpen = true;
    }

    // Mientras la lista esta abierta el boton no recibe clics: asi un clic sobre el la cierra en vez de reabrirla.
    void PhonePopup_Opened(object? sender, EventArgs e) => PhoneButton.IsHitTestVisible = false;
    void PhonePopup_Closed(object? sender, EventArgs e) => PhoneButton.IsHitTestVisible = true;

    void ConnectSource_Click(object sender, RoutedEventArgs e)
    {
        if ((sender as FrameworkElement)?.DataContext is not PhoneSource s) return;
        PhonePopup.IsOpen = false;
        Connect(s);
    }

    void ManualHost_KeyUp(object sender, KeyEventArgs e) { if (e.Key == Key.Enter) ConnectHost(ManualHost.Text); }
    void PopupHost_KeyUp(object sender, KeyEventArgs e) { if (e.Key == Key.Enter) ConnectHost(PopupHost.Text); }
    void ConnectManual_Click(object sender, RoutedEventArgs e) => ConnectHost(ManualHost.Text);
    void ConnectPopupHost_Click(object sender, RoutedEventArgs e) => ConnectHost(PopupHost.Text);

    void ConnectHost(string text)
    {
        var host = text.Trim();
        if (host.Length == 0) return;
        Settings.Set("host", host);
        ManualHost.Text = host;
        PhonePopup.IsOpen = false;
        Connect(PhoneSource.Wifi(host));
    }

    void Disconnect_Click(object sender, RoutedEventArgs e)
    {
        PhonePopup.IsOpen = false;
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

    void UpdateVersionStatus()
    {
        UpdateStatus.Text = _updater.Status ?? "Podcam está al día.";
        UpdateButton.Visibility = _updater.ReadyVersion != null ? Visibility.Visible : Visibility.Collapsed;
        VersionStatus.Text = $"Podcam {_updater.CurrentVersion} · {_updater.Status ?? "al día"}";
    }

    void InstallObsPlugin_Click(object sender, RoutedEventArgs e) =>
        RefreshObsPlugin(ObsPlugin.Install(_updater.CurrentVersion));

    void RemoveObsPlugin_Click(object sender, RoutedEventArgs e) => RefreshObsPlugin(ObsPlugin.Remove());

    /// <summary>Actualiza el texto y los botones del plugin; `message` es el resultado de la ultima accion.</summary>
    void RefreshObsPlugin(string? message)
    {
        bool installed = ObsPlugin.Installed;
        ObsPluginButton.IsEnabled = ObsPlugin.Available;
        ObsPluginButton.Content = installed ? "Reinstalar plugin" : "Instalar plugin de OBS";
        ObsPluginRemove.Visibility = installed ? Visibility.Visible : Visibility.Collapsed;
        ObsPluginStatus.Text = message
            ?? (!ObsPlugin.Available ? "Esta copia de Podcam no incluye el plugin."
                : installed ? "Instalado. En OBS: Fuentes → + → Podcam. El dock está en el menú Docks → Podcam."
                : "Agrega a OBS la fuente «Podcam» y un dock para controlar la cámara.");
    }

    void CopyObsUrl_Click(object sender, RoutedEventArgs e)
    {
        // El portapapeles puede estar ocupado por otro programa un instante.
        try { Clipboard.SetText(TsRelay.Url); } catch (ExternalException) { }
    }

    // ------------------------------------------------------------- Conexion

    void Connect(PhoneSource source)
    {
        if (_session?.Source.Id == source.Id && _session.IsAlive) return;
        _session?.Dispose();
        _session = null;
        _hasVideo = false;
        ClearPreview();
        ApplyState(null);
        _wanted = source;
        _relay.ResetStream();
        Status.Text = $"Conectando a {source.Title}…";
        var session = new Session(source, MonitorAudio.IsChecked == true, _vcamActive, _relay, _adjust, (float)(VolumeSlider.Value / 100));
        session.FrameReady += OnFrameReady;
        session.Connected += () => Dispatcher.BeginInvoke(() => { if (_session == session) Status.Text = $"Conectado a {source.Title} · esperando video…"; });
        session.StateChanged += st => Dispatcher.BeginInvoke(() => { if (_session == session) ApplyState(st); });
        session.Closed += reason => Dispatcher.BeginInvoke(() =>
        {
            if (_session != session) return;
            Disconnect(reason);
            if (_wanted?.Id != source.Id) return;
            // Se corto sola (celular bloqueado, app cerrada, cable...): reintenta cada 2 s.
            Status.Text = $"{reason} · reintentando… (abre Podcam en el celular)";
            var retry = new DispatcherTimer { Interval = TimeSpan.FromSeconds(2) };
            retry.Tick += (_, _) => { retry.Stop(); if (_session == null && _wanted?.Id == source.Id) Connect(source); };
            retry.Start();
        });
        _session = session;
        UpdateView();
        session.Start();
    }

    void Disconnect(string message)
    {
        _session?.Dispose();
        _session = null;
        _hasVideo = false;
        Status.Text = message;
        ClearPreview();
        ApplyState(null);
        UpdateView();
        UpdateStats();
    }

    /// <summary>Inicio (sin celular) o vista con vista previa y panel; y el selector de la barra superior.</summary>
    void UpdateView()
    {
        var source = _session?.Source ?? _wanted;
        bool live = source != null;
        LiveView.Visibility = live ? Visibility.Visible : Visibility.Collapsed;
        HomeView.Visibility = live ? Visibility.Collapsed : Visibility.Visible;
        DisconnectButton.Visibility = live ? Visibility.Visible : Visibility.Collapsed;
        Status.Visibility = _hasVideo ? Visibility.Collapsed : Visibility.Visible;
        LiveBadge.Visibility = ResBadge.Visibility = _hasVideo ? Visibility.Visible : Visibility.Collapsed;
        RemoteHint.Visibility = _hasVideo && _state == null ? Visibility.Visible : Visibility.Collapsed;

        if (source == null)
        {
            PhoneDot.Fill = Res("Dim");
            PhoneName.Text = "Sin celular";
            PhoneTransport.Text = "";
            return;
        }
        PhoneDot.Fill = Res(_hasVideo ? "Green" : "Accent");
        PhoneName.Text = string.IsNullOrWhiteSpace(_state?.Name) ? source.Title : _state!.Name;
        string transport = source.IsUsb ? "USB" : "WiFi";
        if (!_hasVideo) transport += " · conectando…";
        else if (_state is { Battery: >= 0 } st) transport += $" · {st.Battery:0} %";
        PhoneTransport.Text = transport;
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
            if (!_hasVideo) { _hasVideo = true; UpdateView(); }
        });
    }

    void ClearPreview()
    {
        _bitmap.Lock();
        unsafe { new Span<byte>((void*)_bitmap.BackBuffer, _bitmap.BackBufferStride * _bitmap.PixelHeight).Clear(); }
        _bitmap.AddDirtyRect(new Int32Rect(0, 0, _bitmap.PixelWidth, _bitmap.PixelHeight));
        _bitmap.Unlock();
    }

    static string ResolutionLabel(int w, int h)
    {
        int shortSide = Math.Min(w, h);
        return shortSide >= 2160 ? "4K" : shortSide >= 1440 ? "2K" : $"{shortSide}p";
    }

    void UpdateStats()
    {
        if (_vcamActive) UpdateVcamStatus();
        bool obs = _relay.ClientCount > 0;
        string obsText = _relay.Error ?? (obs ? "OBS conectado" : "OBS sin conectar");
        ObsStatus.Text = obsText;
        ObsPill.Text = _relay.Error != null ? "OBS no disponible" : obsText;
        ObsDot.Fill = ObsStatusDot.Fill = Res(obs ? "Green" : "Dim");

        var (w, h) = (0, 0);
        int frames = 0;
        long bytes = 0;
        if (_session is { } s)
        {
            (frames, bytes) = s.TakeCounters();
            if (_hasVideo) (w, h) = s.Decoder?.SourceSize ?? (0, 0);
        }
        if (w <= 0 || h <= 0)
        {
            StatRes.Text = "Sin video";
            StatFps.Text = StatMbps.Text = "";
            OutputRes.Text = "Sin video";
            return;
        }
        StatRes.Text = $"{w} × {h}";
        StatFps.Text = $"{frames} fps";
        StatMbps.Text = string.Format(Es, "{0:0.0} Mbps", bytes * 8 / 1_000_000.0);
        ResText.Text = $"{ResolutionLabel(w, h)} · {frames} fps";
        OutputRes.Text = $"{ResolutionLabel(w, h)} · {w} × {h}";
    }

    // ------------------------------------------------------------- Control remoto del celular

    /// <summary>Refleja en los botones el estado recibido del celular (null: sin estado, botones deshabilitados).</summary>
    void ApplyState(PhoneState? st)
    {
        _state = st;
        bool has = st != null;
        RemoteBar.IsEnabled = has;
        PhoneCameraPanel.IsEnabled = has;
        PhoneCameraHint.Visibility = has ? Visibility.Collapsed : Visibility.Visible;

        CameraButton.Content = st?.IsFront == true ? "Frontal" : "Trasera";
        CameraButton.IsEnabled = st == null || st.Cameras.Count != 1;
        BuildZoomButtons(st);
        TorchButton.Visibility = st == null || st.HasTorch ? Visibility.Visible : Visibility.Collapsed;
        TorchButton.IsChecked = st?.Torch == true;
        MicButton.Content = st == null ? "Micrófono" : st.Mic ? "Micrófono: activo" : "Micrófono: silenciado";
        bool paused = st?.Paused == true;
        PauseButton.Content = paused ? "Reanudar video" : "Pausar video";
        LiveText.Text = paused ? "EN PAUSA" : "EN VIVO";
        LiveDot.Fill = Res(paused ? "Dim" : "Accent");
        bool manual = st?.ManualFocus == true;
        FocusAuto.IsChecked = !manual;
        FocusManual.IsChecked = manual;
        LockSwitch.IsChecked = st?.Lock == true;
        UpdateView();
    }

    static string ZoomLabel(double z) => z.ToString("0.#", Es) + "×";

    void BuildZoomButtons(PhoneState? st)
    {
        var zooms = st?.Zooms.Where(z => z > 0 && !double.IsNaN(z) && !double.IsInfinity(z)).Take(6).ToList() ?? new List<double>();
        if (zooms.Count == 0) zooms.Add(1);
        string key = string.Join("|", zooms.Select(z => z.ToString("R", CultureInfo.InvariantCulture)));
        if (key != _zoomKey)
        {
            _zoomKey = key;
            ZoomPanel.Children.Clear();
            foreach (double z in zooms)
            {
                var b = new ToggleButton { Style = (Style)FindResource("Seg"), Content = ZoomLabel(z), Tag = z };
                b.Click += Zoom_Click;
                ZoomPanel.Children.Add(b);
            }
        }
        double current = st?.Zoom ?? 1;
        foreach (ToggleButton b in ZoomPanel.Children.OfType<ToggleButton>())
            b.IsChecked = b.Tag is double z && Math.Abs(z - current) < 0.05;
    }

    void Send(string line) => _session?.Send(line);

    void Zoom_Click(object sender, RoutedEventArgs e)
    {
        if (sender is not ToggleButton { Tag: double z } clicked) return;
        foreach (ToggleButton b in ZoomPanel.Children.OfType<ToggleButton>()) b.IsChecked = b == clicked;
        if (_state != null) _state.Zoom = z;
        Send(PhoneCommands.Zoom(z));
    }

    void Camera_Click(object sender, RoutedEventArgs e)
    {
        if (_state == null) return;
        Send(PhoneCommands.Camera(!_state.IsFront));
    }

    void Torch_Click(object sender, RoutedEventArgs e)
    {
        bool on = TorchButton.IsChecked == true;
        if (_state != null) _state.Torch = on;
        Send(PhoneCommands.Torch(on));
    }

    void Mic_Click(object sender, RoutedEventArgs e)
    {
        if (_state == null) return;
        _state.Mic = !_state.Mic;
        MicButton.Content = _state.Mic ? "Micrófono: activo" : "Micrófono: silenciado";
        Send(PhoneCommands.Mic(_state.Mic));
    }

    void Pause_Click(object sender, RoutedEventArgs e)
    {
        if (_state == null) return;
        _state.Paused = !_state.Paused;
        PauseButton.Content = _state.Paused ? "Reanudar video" : "Pausar video";
        LiveText.Text = _state.Paused ? "EN PAUSA" : "EN VIVO";
        LiveDot.Fill = Res(_state.Paused ? "Dim" : "Accent");
        Send(PhoneCommands.Pause(_state.Paused));
    }

    void Focus_Click(object sender, RoutedEventArgs e)
    {
        bool manual = ReferenceEquals(sender, FocusManual);
        FocusAuto.IsChecked = !manual;
        FocusManual.IsChecked = manual;
        if (_state != null) _state.Focus = manual ? "manual" : "auto";
        Send(PhoneCommands.Focus(manual));
    }

    void Lock_Click(object sender, RoutedEventArgs e)
    {
        bool on = LockSwitch.IsChecked == true;
        if (_state != null) _state.Lock = on;
        Send(PhoneCommands.Lock(on));
    }

    // ------------------------------------------------------------- Imagen y efectos

    static string Signed(int v) => v > 0 ? "+" + v : v.ToString(CultureInfo.InvariantCulture);

    /// <summary>Lleva _adjust a los controles (sin que los deslizadores lo vuelvan a aplicar).</summary>
    void ShowAdjust()
    {
        bool was = _loading;
        _loading = true;
        ExpSlider.Value = _adjust.Exp;
        ConSlider.Value = _adjust.Con;
        SatSlider.Value = _adjust.Sat;
        TempSlider.Value = _adjust.Temp;
        TintSlider.Value = _adjust.Tint;
        VignetteSlider.Value = _adjust.Vignette;
        ZoomSlider.Value = _adjust.ZoomPermille / 10.0;
        MirrorButton.IsChecked = _adjust.Mirror != 0;
        _loading = was;
        ShowAdjustLabels();
    }

    void ShowAdjustLabels()
    {
        ExpValue.Text = Signed(_adjust.Exp);
        ConValue.Text = Signed(_adjust.Con);
        SatValue.Text = Signed(_adjust.Sat);
        TempValue.Text = Signed(_adjust.Temp);
        TintValue.Text = Signed(_adjust.Tint);
        VignetteValue.Text = _adjust.Vignette.ToString(CultureInfo.InvariantCulture);
        ZoomValue.Text = (_adjust.ZoomPermille / 1000.0).ToString("0.0", Es) + "×";
        RotateButton.Content = _adjust.Rotate == 0 ? "Girar 90°" : $"Girar 90° · {_adjust.Rotate}°";
        foreach (var preset in new[] { PresetNatural, PresetCalido, PresetEstudio, PresetBN })
            preset.IsChecked = (preset.Tag as string) == string.Join(",", _adjust.Exp, _adjust.Con, _adjust.Sat, _adjust.Temp, _adjust.Tint);
    }

    /// <summary>Aplica _adjust a la sesion actual y lo guarda (con un pequeno retraso para no escribir en cada paso).</summary>
    void ApplyAdjust()
    {
        ShowAdjustLabels();
        _session?.SetAdjust(_adjust);
        _saveTimer.Stop();
        _saveTimer.Start();
    }

    void SaveAdjust()
    {
        _saveTimer.Stop();
        if (_loading) return;
        Settings.Set("adjust", _adjust.ToString());
        Settings.Set("volume", ((int)VolumeSlider.Value).ToString(CultureInfo.InvariantCulture));
    }

    void Adjust_Changed(object sender, RoutedPropertyChangedEventArgs<double> e)
    {
        if (_loading) return;
        _adjust.Exp = (int)Math.Round(ExpSlider.Value);
        _adjust.Con = (int)Math.Round(ConSlider.Value);
        _adjust.Sat = (int)Math.Round(SatSlider.Value);
        _adjust.Temp = (int)Math.Round(TempSlider.Value);
        _adjust.Tint = (int)Math.Round(TintSlider.Value);
        _adjust.Vignette = (int)Math.Round(VignetteSlider.Value);
        _adjust.ZoomPermille = (int)Math.Round(ZoomSlider.Value) * 10;
        ApplyAdjust();
    }

    void SetLightAndColor(int exp, int con, int sat, int temp, int tint)
    {
        _adjust.Exp = exp; _adjust.Con = con; _adjust.Sat = sat; _adjust.Temp = temp; _adjust.Tint = tint;
        ShowAdjust();
        ApplyAdjust();
    }

    void Preset_Click(object sender, RoutedEventArgs e)
    {
        var v = ((sender as FrameworkElement)?.Tag as string ?? "").Split(',');
        var n = new int[5];
        if (v.Length != 5) return;
        for (int i = 0; i < 5; i++)
            if (!int.TryParse(v[i], NumberStyles.Integer, CultureInfo.InvariantCulture, out n[i])) return;
        SetLightAndColor(n[0], n[1], n[2], n[3], n[4]);
    }

    void ResetImage_Click(object sender, RoutedEventArgs e) => SetLightAndColor(0, 0, 0, 0, 0);

    void Mirror_Click(object sender, RoutedEventArgs e)
    {
        _adjust.Mirror = MirrorButton.IsChecked == true ? 1 : 0;
        ApplyAdjust();
    }

    void Rotate_Click(object sender, RoutedEventArgs e)
    {
        _adjust.Rotate = (_adjust.Rotate + 90) % 360;
        ApplyAdjust();
    }

    // ------------------------------------------------------------- Salidas

    void MonitorAudio_Changed(object sender, RoutedEventArgs e)
    {
        bool on = MonitorAudio.IsChecked == true;
        Settings.Set("monitor", on ? "1" : "0");
        if (_session != null) _session.MonitorAudio = on;
    }

    void Volume_Changed(object sender, RoutedPropertyChangedEventArgs<double> e)
    {
        if (_loading) return;
        VolumeValue.Text = $"{(int)VolumeSlider.Value} %";
        if (_session != null) _session.Volume = (float)(VolumeSlider.Value / 100);
        _saveTimer.Stop();
        _saveTimer.Start();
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
            VcamStatus.Text = "La cámara virtual integrada requiere Windows 11. En Windows 10 usa OBS con Fuente multimedia.";
            VirtualCamera.IsChecked = false;
            return;
        }
        VcamStatus.Text = "Creando cámara…";
        int hr = await Task.Run(() => { Native.pc_init(); return Native.pc_vcam_start(Native.VirtualCameraClsid); });
        if (hr < 0)
        {
            VcamStatus.Text = hr == unchecked((int)0x80040154)
                ? "La cámara no está instalada: pulsa Instalar cámara virtual."
                : $"No se pudo crear la cámara ({Native.Hr(hr)}).";
            VirtualCamera.IsChecked = false;
            return;
        }
        _vcamActive = true;
        if (_session != null) _session.VirtualCameraOutput = true;
        UpdateVcamStatus();
    }

    /// <summary>Texto de la pestana Salida y pildora de la barra superior.</summary>
    void UpdateVcamStatus()
    {
        if (!_vcamActive)
        {
            VcamDot.Fill = Res("Dim");
            VcamPill.Text = "Cámara virtual apagada";
            VcamStatus.Text = "Actívala y elige \"Podcam\" como cámara en Zoom, Teams, Meet, OBS…";
            return;
        }
        bool inUse = Native.pc_vcam_in_use() == 1;
        VcamDot.Fill = Res("Green");
        VcamPill.Text = inUse ? "Cámara virtual en uso" : "Cámara virtual activa";
        VcamStatus.Text = inUse
            ? "Activa: una app está usando la cámara Podcam."
            : "Activa: elige \"Podcam\" en tu app de videollamadas.";
    }

    void InstallVcam_Click(object sender, RoutedEventArgs e) =>
        RunCameraScript("instalar-camara.cmd", "Cuando termine la instalación, activa el interruptor de la cámara virtual.");

    void UninstallVcam_Click(object sender, RoutedEventArgs e) =>
        RunCameraScript("desinstalar-camara.cmd", "La cámara virtual se quita al terminar el script.");

    /// <summary>Lanza el script de instalar o desinstalar la camara virtual (el propio script pide permiso de administrador).</summary>
    void RunCameraScript(string name, string done)
    {
        var path = Path.Combine(AppContext.BaseDirectory, name);
        if (!File.Exists(path))
        {
            VcamInstallStatus.Text = $"No se encontró {name} junto a Podcam.exe.";
            return;
        }
        // La camara no puede estar en uso mientras se registra o se quita.
        if (VirtualCamera.IsChecked == true) VirtualCamera.IsChecked = false;
        try
        {
            Process.Start(new ProcessStartInfo(path) { UseShellExecute = true, WorkingDirectory = AppContext.BaseDirectory });
            VcamInstallStatus.Text = done;
        }
        catch (Exception ex) when (ex is Win32Exception or InvalidOperationException or IOException)
        {
            VcamInstallStatus.Text = $"No se pudo abrir {name}: {ex.Message}";
        }
    }
}

/// <summary>Una conexion con un celular: socket -> demux -> decodificacion -> vista previa / camara virtual / audio.</summary>
sealed class Session : IDisposable
{
    public PhoneSource Source { get; }
    public VideoDecoder? Decoder { get; private set; }
    public event Action<Session>? FrameReady;
    public event Action? Connected;
    public event Action<PhoneState>? StateChanged;   // estado del celular (solo cuando cambia)
    public event Action<string>? Closed;
    public bool IsAlive => !_cts.IsCancellationRequested;

    readonly CancellationTokenSource _cts = new();
    readonly TsDemuxer _demux = new();
    readonly TsRelay _relay;
    Socket? _socket;
    PhoneCommandWriter? _writer;
    readonly object _adjustLock = new();
    PcAdjust _adjust;
    string _lastState = "";
    volatile float _volume;
    AudioDecoder? _audio;
    WasapiOut? _player;
    BufferedWaveProvider? _buffer;
    volatile bool _monitor;
    bool _vcam;
    int _frames;
    long _bytes;

    public Session(PhoneSource source, bool monitorAudio, bool virtualCamera, TsRelay relay, PcAdjust adjust, float volume)
    {
        Source = source;
        _relay = relay;
        _monitor = monitorAudio;
        _vcam = virtualCamera;
        _adjust = adjust;
        _volume = volume;
    }

    /// <summary>Volumen (0..1) al escuchar el microfono del celular.</summary>
    public float Volume { set => _volume = Math.Clamp(value, 0f, 1f); }

    /// <summary>Ajustes de imagen (vista previa y camara virtual); valen desde el frame siguiente.</summary>
    public void SetAdjust(PcAdjust adjust)
    {
        lock (_adjustLock)
        {
            _adjust = adjust;
            Decoder?.SetAdjust(adjust);
        }
    }

    /// <summary>Envia al celular una linea de PhoneCommands por la misma conexion del video.</summary>
    public bool Send(string line)
    {
        _lastState = "";   // el siguiente estado que llegue se vuelve a mostrar, aunque el celular no haya cambiado nada
        return _writer?.Send(line) == true;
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
            var decoder = new VideoDecoder();
            lock (_adjustLock)
            {
                Decoder = decoder;
                decoder.SetAdjust(_adjust);
            }
            decoder.VirtualCameraOutput = _vcam;
            _audio = new AudioDecoder();
            _demux.Video += (au, pts, _) =>
            {
                int n = decoder.Decode(au, pts);
                if (n > 0) { Interlocked.Add(ref _frames, n); FrameReady?.Invoke(this); }
            };
            _demux.State += st =>
            {
                // Llega con cada keyframe: solo se avisa a la interfaz cuando cambia algo.
                if (st.Json == _lastState) return;
                _lastState = st.Json;
                StateChanged?.Invoke(st);
            };
            _demux.Audio += (adts, _) => { if (_monitor) foreach (var f in Adts.Frames(adts)) Play(f); };

            _socket = Source.Open();
            _writer = new PhoneCommandWriter(_socket);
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
        var samples = pcm.ToArray();
        float volume = _volume;
        if (volume < 0.999f) for (int i = 0; i < samples.Length; i++) samples[i] *= volume;
        var bytes = new byte[samples.Length * sizeof(float)];
        Buffer.BlockCopy(samples, 0, bytes, 0, bytes.Length);
        _buffer.AddSamples(bytes, 0, bytes.Length);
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

/// <summary>Instala en OBS el plugin que viene junto a la app: fuente "Podcam" y dock de control de la camara.</summary>
static class ObsPlugin
{
    const string Name = "podcam-obs";
    static string Bundled => Path.Combine(AppContext.BaseDirectory, "obs-plugin", Name);
    static string Target => Path.Combine(
        Environment.GetFolderPath(Environment.SpecialFolder.CommonApplicationData), "obs-studio", "plugins", Name);
    static string VersionFile => Path.Combine(Target, "version.txt");

    public static bool Available => Directory.Exists(Bundled);
    public static bool Installed => Directory.Exists(Target);

    /// <summary>Copia el plugin a la carpeta de plugins de OBS. Devuelve el mensaje para el usuario.</summary>
    public static string Install(string version)
    {
        if (!Available) return "Esta copia de Podcam no incluye el plugin.";
        try
        {
            CopyDirectory(Bundled, Target);
            File.WriteAllText(VersionFile, version);
            return System.Diagnostics.Process.GetProcessesByName("obs64").Length > 0
                ? "Instalado. Cierra y vuelve a abrir OBS para que aparezca la fuente «Podcam»."
                : "Instalado. En OBS: Fuentes → + → Podcam. El dock está en el menú Docks → Podcam.";
        }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException)
        {
            return System.Diagnostics.Process.GetProcessesByName("obs64").Length > 0
                ? "No se pudo instalar: cierra OBS e inténtalo de nuevo."
                : $"No se pudo instalar el plugin: {e.Message}";
        }
    }

    public static string Remove()
    {
        try
        {
            if (Directory.Exists(Target)) Directory.Delete(Target, true);
            return "Plugin quitado. Reinicia OBS si estaba abierto.";
        }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException)
        {
            return "No se pudo quitar: cierra OBS e inténtalo de nuevo.";
        }
    }

    /// <summary>Tras actualizar Podcam, el plugin ya instalado se actualiza solo (si OBS no lo tiene abierto).</summary>
    public static void UpdateIfOutdated(string version)
    {
        try
        {
            if (!Available || !Installed) return;
            if (File.Exists(VersionFile) && File.ReadAllText(VersionFile).Trim() == version) return;
            Install(version);
        }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException) { }
    }

    static void CopyDirectory(string from, string to)
    {
        Directory.CreateDirectory(to);
        foreach (var file in Directory.GetFiles(from))
            File.Copy(file, Path.Combine(to, Path.GetFileName(file)), true);
        foreach (var dir in Directory.GetDirectories(from))
            CopyDirectory(dir, Path.Combine(to, Path.GetFileName(dir)));
    }
}

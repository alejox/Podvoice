using System.Diagnostics;
using System.IO;
using System.IO.Compression;
using System.Net.Http;
using System.Reflection;
using System.Security.Cryptography;
using System.Text.Json;
using System.Text.Json.Serialization;

namespace Podcam.App;

/// <summary>
/// Actualizacion automatica desde las Releases del repo: cada build de CI publica latest.json con la URL
/// y la huella SHA-256 del ZIP. Si hay version nueva la descarga, la verifica y, cuando no hay un celular
/// conectado, cierra Podcam, copia los archivos nuevos encima y la vuelve a abrir.
/// </summary>
public sealed class Updater
{
    public const string ManifestUrl = "https://github.com/alejox/Podvoice/releases/download/podcam-latest/latest.json";

    public sealed record Asset([property: JsonPropertyName("url")] string Url, [property: JsonPropertyName("sha256")] string Sha256);
    public sealed record Manifest(
        [property: JsonPropertyName("version")] string Version,
        [property: JsonPropertyName("build")] int Build,
        [property: JsonPropertyName("windows")] Asset Windows);

    static readonly HttpClient Http = new() { Timeout = TimeSpan.FromMinutes(10) };

    public int CurrentBuild { get; } = Assembly.GetEntryAssembly()?.GetName().Version?.Build ?? 0;
    public string CurrentVersion { get; } = Assembly.GetEntryAssembly()?.GetName().Version is { } v ? $"{v.Major}.{v.Minor}.{v.Build}" : "?";
    public string? Status { get; private set; }
    public string? ReadyVersion { get; private set; }
    public event Action? Changed;

    string? _staged;
    bool _busy, _installing;

    public async Task CheckAsync()
    {
        if (_busy || _staged != null) return;
        _busy = true;
        try
        {
            var json = await Http.GetStringAsync(ManifestUrl + "?t=" + DateTime.UtcNow.Ticks);
            var m = JsonSerializer.Deserialize<Manifest>(json);
            if (m?.Windows == null || m.Build <= CurrentBuild) { Set(null); return; }
            if (!CanWrite(AppContext.BaseDirectory))
            {
                Set($"Version {m.Version} disponible: descargala desde la pagina de Podcam (esta carpeta no se puede modificar).");
                return;
            }
            Set($"Descargando la version {m.Version}…");
            var work = Path.Combine(Path.GetTempPath(), "PodcamUpdate", m.Build.ToString());
            if (Directory.Exists(work)) Directory.Delete(work, true);
            Directory.CreateDirectory(work);
            var zip = Path.Combine(work, "Podcam-windows.zip");
            await using (var src = await Http.GetStreamAsync(m.Windows.Url))
            await using (var dst = File.Create(zip))
                await src.CopyToAsync(dst);
            string hash;
            await using (var f = File.OpenRead(zip)) hash = Convert.ToHexString(await SHA256.HashDataAsync(f));
            if (!hash.Equals(m.Windows.Sha256, StringComparison.OrdinalIgnoreCase))
                throw new InvalidDataException("la descarga no coincide con la huella publicada");
            var staged = Path.Combine(work, "app");
            ZipFile.ExtractToDirectory(zip, staged);
            File.Delete(zip);
            if (!File.Exists(Path.Combine(staged, "Podcam.exe"))) throw new InvalidDataException("paquete incompleto");
            _staged = staged;
            ReadyVersion = m.Version;
            Set($"Version {m.Version} lista: se instala al desconectar el celular.");
        }
        catch (Exception e) when (e is HttpRequestException or IOException or InvalidDataException or JsonException or TaskCanceledException)
        {
            Set($"No se pudo actualizar: {e.Message}");
        }
        finally { _busy = false; }
    }

    /// <summary>Cierra Podcam y deja que un script copie la version nueva y la vuelva a abrir.</summary>
    public bool Install()
    {
        if (_staged == null || _installing) return false;
        _installing = true;
        var dir = AppContext.BaseDirectory.TrimEnd('\\');
        var script = Path.Combine(Path.GetDirectoryName(_staged)!, "actualizar.ps1");
        File.WriteAllText(script, """
            param([int]$ProcId, [string]$Src, [string]$Dst)
            Wait-Process -Id $ProcId -ErrorAction SilentlyContinue
            Start-Sleep -Milliseconds 300
            robocopy $Src $Dst /E /R:10 /W:1 /NFL /NDL /NJH /NJS | Out-Null
            # Si cambio la camara virtual, se vuelve a registrar (Windows pide permiso de administrador).
            $vc = Join-Path $env:ProgramData 'Podcam\podcam_vcam.dll'
            $new = Join-Path $Dst 'podcam_vcam.dll'
            if ((Test-Path $vc) -and (Test-Path $new) -and ((Get-FileHash $vc).Hash -ne (Get-FileHash $new).Hash)) {
              try { Start-Process (Join-Path $Dst 'instalar-camara.cmd') -ArgumentList '/q' -Verb RunAs -Wait } catch { }
            }
            Start-Process (Join-Path $Dst 'Podcam.exe')
            Remove-Item -Recurse -Force (Split-Path $Src) -ErrorAction SilentlyContinue
            """);
        var psi = new ProcessStartInfo("powershell.exe")
        {
            UseShellExecute = false,
            CreateNoWindow = true,
        };
        foreach (var a in new[] { "-NoProfile", "-ExecutionPolicy", "Bypass", "-WindowStyle", "Hidden", "-File", script,
                                  "-ProcId", Environment.ProcessId.ToString(), "-Src", _staged, "-Dst", dir })
            psi.ArgumentList.Add(a);
        try { Process.Start(psi); }
        catch (Exception e) { _installing = false; _staged = null; ReadyVersion = null; Set($"No se pudo instalar: {e.Message}"); return false; }
        Set($"Instalando la version {ReadyVersion}…");
        return true;
    }

    static bool CanWrite(string dir)
    {
        try
        {
            var probe = Path.Combine(dir, ".podcam-write-test");
            File.WriteAllText(probe, "");
            File.Delete(probe);
            return true;
        }
        catch { return false; }
    }

    void Set(string? status) { Status = status; Changed?.Invoke(); }
}

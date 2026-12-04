using System.Diagnostics;

namespace Podcam.Core;

/// <summary>adb (Android Platform-Tools): lista de equipos y "adb forward".</summary>
public static class Adb
{
    public static string? FindPath()
    {
        string exe = OperatingSystem.IsWindows() ? "adb.exe" : "adb";
        var candidates = new List<string>
        {
            Path.Combine(AppContext.BaseDirectory, "platform-tools", exe),
            Path.Combine(AppContext.BaseDirectory, exe),
        };
        foreach (var env in new[] { "ANDROID_HOME", "ANDROID_SDK_ROOT" })
            if (Environment.GetEnvironmentVariable(env) is { } p) candidates.Add(Path.Combine(p, "platform-tools", exe));
        if (OperatingSystem.IsWindows())
            candidates.Add(Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "Android", "Sdk", "platform-tools", exe));
        foreach (var dir in (Environment.GetEnvironmentVariable("PATH") ?? "").Split(Path.PathSeparator))
            if (dir.Length > 0) candidates.Add(Path.Combine(dir, exe));
        return candidates.FirstOrDefault(File.Exists);
    }

    public static (bool ok, string output) Run(params string[] args)
    {
        var adb = FindPath();
        if (adb == null) return (false, "adb no encontrado");
        var psi = new ProcessStartInfo(adb) { RedirectStandardOutput = true, RedirectStandardError = true, UseShellExecute = false, CreateNoWindow = true };
        foreach (var a in args) psi.ArgumentList.Add(a);
        try
        {
            using var p = Process.Start(psi)!;
            var output = p.StandardOutput.ReadToEnd() + p.StandardError.ReadToEnd();
            if (!p.WaitForExit(10000)) { p.Kill(); return (false, "adb no respondio"); }
            return (p.ExitCode == 0, output);
        }
        catch (Exception e) { return (false, e.Message); }
    }

    /// <summary>(serial, modelo) de los Android con depuracion USB autorizada.</summary>
    public static List<(string serial, string model)> Devices()
    {
        var (ok, output) = Run("devices", "-l");
        if (!ok) return new();
        return ParseDevices(output);
    }

    public static List<(string serial, string model)> ParseDevices(string output) =>
        output.Split('\n').Skip(1)
            .Select(l => l.Split(' ', StringSplitOptions.RemoveEmptyEntries))
            .Where(p => p.Length >= 2 && p[1] == "device")
            .Select(p => (p[0], p.FirstOrDefault(x => x.StartsWith("model:"))?[6..].Replace('_', ' ') ?? "Android"))
            .ToList();
}

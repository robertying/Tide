using System;
using System.IO;
using System.Text.Json;
using System.Text.Json.Serialization;
using Microsoft.Win32;

namespace Tide;

/// Stored as JSON in %LOCALAPPDATA%\Tide\settings.json. Launch at Login lives in the registry instead,
/// so Windows' own Startup apps page can see and turn it off. Defaults and ranges match the macOS app.
sealed class Settings {
    public const int DefaultDimAfter = 120;
    public const double DefaultDimLevel = 0.25, DefaultFadeOut = 1.2, DefaultFadeIn = 0.3;

    public bool Enabled { get; set; } = true;
    public int DimAfter { get; set; } = DefaultDimAfter;      // seconds
    public double DimLevel { get; set; } = DefaultDimLevel;   // picture brightness while dimmed, relative to normal
    public double FadeOut { get; set; } = DefaultFadeOut;     // seconds
    public double FadeIn { get; set; } = DefaultFadeIn;       // seconds
    public DateTime? PausedUntil { get; set; }                // UTC; ignored once in the past

    [JsonIgnore] public bool Paused => PausedUntil is DateTime t && t > DateTime.UtcNow;

    static string FilePath => Path.Combine(Log.Folder, "settings.json");
    static readonly JsonSerializerOptions Json = new() { WriteIndented = true };

    public static Settings Load() {
        Settings s;
        try { s = JsonSerializer.Deserialize<Settings>(File.ReadAllText(FilePath)) ?? new(); }
        catch (FileNotFoundException) { s = new(); }
        catch (Exception e) { Log.Write($"settings unreadable, using defaults: {e.Message}"); s = new(); }
        s.Clamp();
        return s;
    }

    public void Clamp() {
        DimAfter = Math.Clamp(DimAfter, 5, 3600);
        DimLevel = Math.Clamp(DimLevel, 0.05, 0.9);
        FadeOut = Math.Clamp(FadeOut, 0, 10);
        FadeIn = Math.Clamp(FadeIn, 0, 10);
    }

    /// Writes a temporary file and swaps it in, so a crash or power loss mid-save leaves the old settings.
    public void Save() {
        var tmp = FilePath + ".tmp";
        try {
            Directory.CreateDirectory(Log.Folder);
            using (var f = new FileStream(tmp, FileMode.Create, FileAccess.Write)) {
                f.Write(JsonSerializer.SerializeToUtf8Bytes(this, Json));
                f.Flush(true);
            }
            File.Move(tmp, FilePath, true);
        } catch (Exception e) { Log.Write($"could not save settings: {e.Message}"); }
    }

    const string RunKey = @"Software\Microsoft\Windows\CurrentVersion\Run";
    /// Where Task Manager's Startup apps page records an entry it turned off; it leaves the Run value in place.
    const string ApprovedKey = @"Software\Microsoft\Windows\CurrentVersion\Explorer\StartupApproved\Run";
    const string RunValue = "Tide";
    static string RunCommand => $"\"{Environment.ProcessPath}\" --startup";

    public static bool LaunchAtLogin {
        get {
            using var key = Registry.CurrentUser.OpenSubKey(RunKey);
            if (key?.GetValue(RunValue) is not string) return false;
            // The first byte is 02 for enabled and 03 for disabled; odd means disabled.
            using var approved = Registry.CurrentUser.OpenSubKey(ApprovedKey);
            return approved?.GetValue(RunValue) is not byte[] b || b.Length == 0 || (b[0] & 1) == 0;
        }
        set {
            using (var key = Registry.CurrentUser.CreateSubKey(RunKey)) {
                if (value) key.SetValue(RunValue, RunCommand);
                else key.DeleteValue(RunValue, false);
            }
            // Drop any "disabled" mark, so turning it on here isn't overridden by an old Task Manager choice.
            using var approved = Registry.CurrentUser.OpenSubKey(ApprovedKey, true);
            approved?.DeleteValue(RunValue, false);
        }
    }

    /// Keeps the login entry pointing at this copy if Tide.exe was moved. Leaves it alone while it is off,
    /// including when it was turned off in Task Manager.
    public static void RefreshStartupPath() {
        if (!LaunchAtLogin) return;
        using var key = Registry.CurrentUser.CreateSubKey(RunKey);
        if (key.GetValue(RunValue) as string != RunCommand) key.SetValue(RunValue, RunCommand);
    }
}

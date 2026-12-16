using System.Text.Json;

namespace AIClockBridge;

// UserDefaults stand-in: a tiny JSON key/value store under %APPDATA%.
// Holds device_host / device_last_seen, same keys as the Mac app.
static class Settings
{
    static readonly object Lock = new();
    static readonly string Path = System.IO.Path.Combine(
        Environment.GetFolderPath(Environment.SpecialFolder.ApplicationData),
        "AIClockBridge", "settings.json");
    static Dictionary<string, string> _values;

    static Dictionary<string, string> Values
    {
        get
        {
            if (_values == null)
            {
                try
                {
                    _values = JsonSerializer.Deserialize<Dictionary<string, string>>(
                        File.ReadAllText(Path)) ?? new();
                }
                catch
                {
                    _values = new();
                }
            }
            return _values;
        }
    }

    public static string[] KeysWithPrefix(string prefix)
    {
        lock (Lock) return Values.Keys.Where(k => k.StartsWith(prefix, StringComparison.Ordinal)
            && Values[k]?.Length > 0).ToArray();
    }

    public static string Get(string key, string fallback = "")
    {
        lock (Lock) return Values.TryGetValue(key, out var v) ? v : fallback;
    }

    public static void Set(string key, string value)
    {
        lock (Lock)
        {
            if (Values.TryGetValue(key, out var current) && !ValueChanged(current, value)) return;
            Values[key] = value;
            try
            {
                Directory.CreateDirectory(System.IO.Path.GetDirectoryName(Path)!);
                File.WriteAllText(Path, JsonSerializer.Serialize(Values,
                    new JsonSerializerOptions { WriteIndented = true }));
            }
            catch
            {
                // best effort; in-memory value still applies for this session
            }
        }
    }

    internal static bool ValueChanged(string current, string next) =>
        !string.Equals(current, next, StringComparison.Ordinal);
}

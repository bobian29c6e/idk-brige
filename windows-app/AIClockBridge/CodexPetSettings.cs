using System.Text.Json;

namespace AIClockBridge;

public static class CodexPetSettings
{
    public static readonly HashSet<string> KnownAvatarIds = new(StringComparer.OrdinalIgnoreCase)
    {
        "codex", "dewey", "fireball", "hoots", "rocky", "seedy", "stacky", "bsod", "null-signal",
    };

    public static string SelectedAvatarId()
    {
        var home = Environment.GetFolderPath(Environment.SpecialFolder.UserProfile);
        var configPath = Path.Combine(home, ".codex", "config.toml");
        try
        {
            var fromConfig = SelectedAvatarIdFromConfig(File.ReadAllText(configPath));
            if (fromConfig != null) return fromConfig;
        }
        catch { }

        try
        {
            using var document = JsonDocument.Parse(File.ReadAllText(
                Path.Combine(home, ".codex", ".codex-global-state.json")));
            if (document.RootElement.TryGetProperty("selected-avatar-id", out var selected)
                && selected.ValueKind == JsonValueKind.String)
            {
                var id = selected.GetString();
                if (KnownAvatarIds.Contains(id)) return id.ToLowerInvariant();
            }
        }
        catch { }
        return "codex";
    }

    public static string SelectedAvatarIdFromConfig(string text)
    {
        if (text == null) return null;
        foreach (var rawLine in text.Split('\n'))
        {
            var line = rawLine.Trim();
            if (line.StartsWith('#')) continue;
            var equal = line.IndexOf('=');
            if (equal < 0 || line[..equal].Trim() != "selected-avatar-id") continue;
            var value = line[(equal + 1)..].Trim().Trim('"');
            return KnownAvatarIds.Contains(value) ? value.ToLowerInvariant() : null;
        }
        return null;
    }

    public static bool IsSpritePath(string avatarId, string path) =>
        path.StartsWith($"webview/assets/{avatarId}-spritesheet-", StringComparison.OrdinalIgnoreCase)
        && path.EndsWith(".webp", StringComparison.OrdinalIgnoreCase);

    public static string DirectSpritePath(string avatarId, IEnumerable<string> paths) =>
        paths.FirstOrDefault(path => IsSpritePath(avatarId, path));
}

using System.Text.Json;

namespace AIClockBridge;

public static class StatusParsing
{
    public static string AggregateCodexLifecycleStatuses(IEnumerable<string> statuses)
    {
        var sawIdle = false;
        foreach (var status in statuses)
        {
            if (status == "working") return "working";
            if (status == "idle") sawIdle = true;
        }
        return sawIdle ? "idle" : null;
    }

    public static string CodexLifecycleStatus(IEnumerable<string> lines)
    {
        string status = null;
        foreach (var line in lines)
        {
            if (!line.Contains("\"task_") && !line.Contains("\"turn_aborted\"")) continue;
            try
            {
                using var document = JsonDocument.Parse(line);
                var root = document.RootElement;
                if (!root.TryGetProperty("payload", out var payload)
                    || !payload.TryGetProperty("type", out var typeElement)
                    || typeElement.ValueKind != JsonValueKind.String) continue;
                status = typeElement.GetString() switch
                {
                    "task_started" => "working",
                    "task_complete" or "turn_aborted" => "idle",
                    _ => status,
                };
            }
            catch (JsonException)
            {
                // A partially written final line is expected while Codex runs.
            }
        }
        return status;
    }

    public static string RecentCodexSessionStatus(IEnumerable<string> lines)
    {
        // A long tool response can push task_started outside the bounded tail.
        // A recently written session stays active until completion is visible.
        return CodexLifecycleStatus(lines) ?? "working";
    }

    public static string ApplyCodexEventStatus(string lifecycleStatus, string eventState,
                                                bool eventIsFresh)
    {
        if (!eventIsFresh) return lifecycleStatus;
        if (eventState == "working") return "working";
        // Codex hooks carry no session ID. Stop from one session cannot make
        // another active session idle, so lifecycle scanning remains authoritative.
        return lifecycleStatus;
    }

    public static int CodexTokenDelta(IEnumerable<string> lines, double dayStartEpoch)
    {
        var baseline = 0;
        var latest = 0;
        foreach (var line in lines)
        {
            if (!line.Contains("\"token_count\"")) continue;
            try
            {
                using var document = JsonDocument.Parse(line);
                var root = document.RootElement;
                if (!root.TryGetProperty("timestamp", out var timestampElement)
                    || timestampElement.ValueKind != JsonValueKind.String
                    || !DateTimeOffset.TryParse(timestampElement.GetString(), out var timestamp)
                    || !root.TryGetProperty("payload", out var payload)
                    || !payload.TryGetProperty("type", out var type)
                    || type.GetString() != "token_count"
                    || !payload.TryGetProperty("info", out var info)
                    || !info.TryGetProperty("total_token_usage", out var usage)
                    || !usage.TryGetProperty("total_tokens", out var totalElement)
                    || !totalElement.TryGetInt32(out var total)) continue;

                if (timestamp.ToUnixTimeMilliseconds() / 1000.0 < dayStartEpoch)
                    baseline = Math.Max(baseline, total);
                else
                    latest = Math.Max(latest, total);
            }
            catch (JsonException)
            {
                // Ignore incomplete session records.
            }
        }
        return Math.Max(0, latest - baseline);
    }
}

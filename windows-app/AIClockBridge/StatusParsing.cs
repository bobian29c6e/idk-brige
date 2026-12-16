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
                if (root.ValueKind != JsonValueKind.Object || !root.TryGetProperty("payload", out var payload)
                    || payload.ValueKind != JsonValueKind.Object || !payload.TryGetProperty("type", out var typeElement)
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

    static bool ReadTokens(JsonElement info, string key, out long count)
    {
        count = 0;
        return info.TryGetProperty(key, out var usage) && usage.ValueKind == JsonValueKind.Object
            && usage.TryGetProperty("total_tokens", out var field) && field.ValueKind == JsonValueKind.Number
            && field.TryGetInt64(out count);
    }

    public static long CodexTokenDelta(IEnumerable<string> lines, double dayStartEpoch)
    {
        long? previous = null;
        long tokensToday = 0;
        foreach (var line in lines)
        {
            if (!line.Contains("\"token_count\"")) continue;
            try
            {
                using var document = JsonDocument.Parse(line);
                var root = document.RootElement;
                if (root.ValueKind != JsonValueKind.Object || !root.TryGetProperty("timestamp", out var timestampElement)
                    || timestampElement.ValueKind != JsonValueKind.String
                    || !DateTimeOffset.TryParse(timestampElement.GetString(), out var timestamp)
                    || !root.TryGetProperty("payload", out var payload)
                    || payload.ValueKind != JsonValueKind.Object || !payload.TryGetProperty("type", out var type)
                    || type.ValueKind != JsonValueKind.String || type.GetString() != "token_count"
                    || payload.ValueKind != JsonValueKind.Object || !payload.TryGetProperty("info", out var info)
                    || info.ValueKind != JsonValueKind.Object
                    || !ReadTokens(info, "total_token_usage", out var total) || total < 0) continue;

                if (timestamp.ToUnixTimeMilliseconds() / 1000.0 >= dayStartEpoch && total != previous)
                {
                    if (ReadTokens(info, "last_token_usage", out var last))
                        tokensToday += Math.Max(0, last);
                    else if (previous is long baseline)
                        tokensToday += total >= baseline ? total - baseline : total;
                }
                previous = total;
            }
            catch (JsonException)
            {
                // Ignore incomplete session records.
            }
        }
        return tokensToday;
    }
}

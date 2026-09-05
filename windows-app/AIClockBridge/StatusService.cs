using System.Text;
using System.Text.Json;

namespace AIClockBridge;

// Port of the Mac StatusReader. No account APIs / keys are touched -
// everything comes from the JSONL session logs Claude Code and Codex CLI
// already write to disk (same paths on Windows, under %USERPROFILE%):
//   ~/.claude/projects/**/*.jsonl   (Claude Code transcripts)
//   ~/.codex/sessions/**/*.jsonl    (Codex CLI rollouts, incl. rate_limits)

class ClaudeStatus
{
    public string Status = "offline";
    public int TokensToday;
    public int SessionMin;
    public int SessionWindowMin = 300;
    public double? FiveHourPct;
    public int? FiveHourResetMin;
    public double? SevenDayPct;
    public int? SevenDayResetMin;
    public bool NeedsInput; // waiting on a permission/approval prompt
}

class CodexStatus
{
    public string Status = "offline";
    public int TokensToday;
    public double? PrimaryPct;
    public int? PrimaryWindowMin;
    public int? PrimaryResetMin;
    public double? WeeklyPct;
    public int? WeeklyWindowMin;
    public int? WeeklyResetMin;
    public bool NeedsInput;
}

class StatusSnapshot
{
    public ClaudeStatus Claude = new();
    public CodexStatus Codex = new();
    public long Ts;
    public bool MusicPlaying;

    /// Serializes to the exact JSON shape the firmware's parseStatusJson expects.
    public byte[] ToJson()
    {
        using var ms = new MemoryStream();
        using (var w = new Utf8JsonWriter(ms))
        {
            w.WriteStartObject();
            w.WriteNumber("ts", Ts);
            w.WriteBoolean("music_playing", MusicPlaying);
            w.WriteStartObject("codex");
            w.WriteString("status", Codex.Status);
            w.WriteNumber("tokens_today", Codex.TokensToday);
            WriteNullable(w, "primary_pct", Codex.PrimaryPct);
            WriteNullable(w, "primary_window_min", Codex.PrimaryWindowMin);
            WriteNullable(w, "primary_reset_min", Codex.PrimaryResetMin);
            WriteNullable(w, "weekly_pct", Codex.WeeklyPct);
            WriteNullable(w, "weekly_window_min", Codex.WeeklyWindowMin);
            WriteNullable(w, "weekly_reset_min", Codex.WeeklyResetMin);
            w.WriteBoolean("needs_input", Codex.NeedsInput);
            w.WriteEndObject();
            w.WriteEndObject();
        }
        return ms.ToArray();
    }

    static void WriteNullable(Utf8JsonWriter w, string name, double? v)
    {
        if (v.HasValue) w.WriteNumber(name, v.Value); else w.WriteNull(name);
    }

    static void WriteNullable(Utf8JsonWriter w, string name, int? v)
    {
        if (v.HasValue) w.WriteNumber(name, v.Value); else w.WriteNull(name);
    }

    StatusSnapshot() { }

    public StatusSnapshot(ClaudeStatus claude, CodexStatus codex, long ts)
    {
        Claude = claude;
        Codex = codex;
        Ts = ts;
    }

    public StatusSnapshot Clone()
    {
        return new StatusSnapshot
        {
            Claude = (ClaudeStatus)Claude.MemberwiseCloneOf(),
            Codex = (CodexStatus)Codex.MemberwiseCloneOf(),
            Ts = Ts,
            MusicPlaying = MusicPlaying,
        };
    }
}

static class CloneHelper
{
    public static object MemberwiseCloneOf(this object o)
    {
        var clone = Activator.CreateInstance(o.GetType());
        foreach (var f in o.GetType().GetFields())
            f.SetValue(clone, f.GetValue(o));
        return clone;
    }
}

/// Reads the logs and derives status, with a small time cache so back-to-back
/// HTTP polls and the mirror timer don't each re-scan the whole tree.
sealed class StatusService
{
    readonly string _claudeDir = Path.Combine(
        Environment.GetFolderPath(Environment.SpecialFolder.UserProfile), ".claude", "projects");
    readonly string _codexDir = Path.Combine(
        Environment.GetFolderPath(Environment.SpecialFolder.UserProfile), ".codex", "sessions");
    readonly Func<(ClaudeStatus Claude, CodexStatus Codex)> _baseStatusLoader;
    readonly Func<string> _codexLifecycleLoader;
    readonly LatestFileTracker _codexLifecycleFiles;
    readonly Dictionary<string, (long Length, DateTime Write, double Day, int Tokens)> _codexTokenCache = new();

    /// Real OAuth quota (5h/weekly windows) merged into snapshots when set;
    /// log-derived values remain the fallback for offline use.
    public UsageFetcher Usage;

    /// Whether audio is playing right now. Music data is exposed to the
    /// device, but the user still selects the music page manually.
    public Func<bool> MusicPlayingProvider;

    // Hook-pushed live state (POST /event from Claude Code / Codex hooks).
    // Events beat the mtime heuristic while fresh: "working" for up to 10min
    // (a long tool run emits nothing between PreToolUse and PostToolUse),
    // "idle" for 60s (long enough to kill the mtime tail after Stop, short
    // enough that a session without hooks isn't stuck idle).
    record AgentEvent(string State, double At);

    AgentEvent _claudeEvent;
    AgentEvent _codexEvent;
    // "needs input": a permission/approval prompt is on screen, waiting on the
    // user. Set by an attention event, cleared by the next concrete lifecycle
    // event (the prompt got answered) or by TTL.
    double? _claudeNeedsInputAt;
    double? _codexNeedsInputAt;
    const double WorkingEventTTL = 10 * 60;
    const double IdleEventTTL = 60;
    const double NeedsInputTTL = 5 * 60;

    static readonly HashSet<string> WorkingEvents = new()
    {
        "UserPromptSubmit", "PreToolUse", "PostToolUse", "SubagentStart", "SubagentStop",
        "PreCompact", "PostCompact", "WorktreeCreate",
    };
    static readonly HashSet<string> IdleEvents = new() { "Stop", "SessionEnd", "SessionStart" };
    // Codex PermissionRequest and MCP Elicitation are always a real "act now"
    // prompt. Claude's Notification is broader — it also fires on task
    // completion / 60s-idle — so it only counts as needs-input when its
    // message is actually a permission request.
    static readonly HashSet<string> AttentionEvents = new() { "Elicitation", "PermissionRequest" };

    static bool IsPermissionNotification(string message)
    {
        var m = message?.ToLowerInvariant() ?? "";
        return m.Contains("permission") || m.Contains("approve") || m.Contains("approval");
    }

    /// Called by the /event endpoint. Unknown event names are ignored.
    /// `message` is only sent for Claude's Notification hook.
    public void RecordEvent(string agent, string ev, string message = null)
    {
        lock (_lock)
        {
            var now = Now();
            // Claude Notification: flash only for permission prompts, not for
            // "task done / waiting for your input" notifications.
            if (ev == "Notification")
            {
                if (IsPermissionNotification(message))
                {
                    if (agent == "claude") _claudeNeedsInputAt = now;
                    else if (agent == "codex") _codexNeedsInputAt = now;
                }
                return;
            }
            if (AttentionEvents.Contains(ev))
            {
                if (agent == "claude") _claudeNeedsInputAt = now;
                else if (agent == "codex") _codexNeedsInputAt = now;
                return;
            }
            string state;
            if (WorkingEvents.Contains(ev)) state = "working";
            else if (IdleEvents.Contains(ev)) state = "idle";
            else return;
            var e = new AgentEvent(state, now);
            // any concrete lifecycle event means the prompt (if any) was answered
            if (agent == "claude") { _claudeEvent = e; _claudeNeedsInputAt = null; }
            else if (agent == "codex") { _codexEvent = e; _codexNeedsInputAt = null; }
        }
    }

    static bool NeedsInput(double? at, double now) => at.HasValue && now - at.Value < NeedsInputTTL;

    /// Event override, applied on top of the log-derived status. "offline"
    /// from logs is only upgraded by a fresh working event (a live hook means
    /// the CLI is definitely running).
    static string OverrideStatus(string logStatus, AgentEvent ev, double now)
    {
        if (ev == null) return logStatus;
        var age = now - ev.At;
        if (ev.State == "working" && age < WorkingEventTTL) return "working";
        if (ev.State == "idle" && age < IdleEventTTL && logStatus == "working") return "idle";
        return logStatus;
    }

    static string OverrideCodexStatus(string lifecycleStatus, AgentEvent ev, double now)
    {
        return StatusParsing.ApplyCodexEventStatus(
            lifecycleStatus, ev?.State,
            ev != null && now - ev.At < Math.Max(WorkingEventTTL, IdleEventTTL));
    }

    const double WorkingThreshold = 20;        // log touched within this -> "working"
    const double IdleThreshold = 30 * 60;      // within this -> "idle", else "offline"
    const double CacheTTL = 5;
    const double CodexLifecycleCacheTTL = 0.25;
    const double CodexLifecycleFreshSeconds = 45;

    readonly object _lock = new();
    StatusSnapshot _cached;
    double _cachedAt;
    bool _refreshInFlight;
    string _liveCodexStatus;
    double _codexLifecycleCheckedAt;
    bool _codexLifecycleRefreshInFlight;

    public StatusService(
        Func<(ClaudeStatus Claude, CodexStatus Codex)> baseStatusLoader = null,
        Func<string> codexLifecycleLoader = null)
    {
        _baseStatusLoader = baseStatusLoader;
        _codexLifecycleLoader = codexLifecycleLoader;
        _codexLifecycleFiles = new LatestFileTracker(_codexDir, "*.jsonl");
    }

    static double Now() => DateTimeOffset.UtcNow.ToUnixTimeMilliseconds() / 1000.0;

    public StatusSnapshot Snapshot()
    {
        bool shouldRefresh;
        bool shouldRefreshLifecycle;
        Func<bool> playingProvider;
        StatusSnapshot snap;
        lock (_lock)
        {
            var now = Now();
            snap = _cached?.Clone()
                ?? new StatusSnapshot(new ClaudeStatus(), new CodexStatus(), (long)now);
            shouldRefresh = now - _cachedAt >= CacheTTL && !_refreshInFlight;
            shouldRefreshLifecycle = now - _codexLifecycleCheckedAt >= CodexLifecycleCacheTTL
                && !_codexLifecycleRefreshInFlight;
            if (shouldRefresh) _refreshInFlight = true;
            if (shouldRefreshLifecycle) _codexLifecycleRefreshInFlight = true;
            snap.Ts = (long)now;

            // overlays are cheap and applied on every call, so hook events and
            // fresh quota show through instantly even while the log scan is cached
            if (Usage != null)
            {
                var cu = Usage.Claude;
                snap.Claude.FiveHourPct = cu.PrimaryPct;
                snap.Claude.FiveHourResetMin = cu.PrimaryResetMin;
                snap.Claude.SevenDayPct = cu.WeeklyPct;
                snap.Claude.SevenDayResetMin = cu.WeeklyResetMin;
                var xu = Usage.Codex;
                if (xu.PrimaryPct.HasValue)
                {
                    snap.Codex.PrimaryPct = xu.PrimaryPct;
                    snap.Codex.PrimaryResetMin = xu.PrimaryResetMin;
                }
                if (xu.WeeklyPct.HasValue)
                {
                    snap.Codex.WeeklyPct = xu.WeeklyPct;
                    snap.Codex.WeeklyResetMin = xu.WeeklyResetMin;
                }
            }
            if (_liveCodexStatus != null) snap.Codex.Status = _liveCodexStatus;
            snap.Claude.Status = OverrideStatus(snap.Claude.Status, _claudeEvent, now);
            snap.Codex.Status = OverrideCodexStatus(snap.Codex.Status, _codexEvent, now);
            snap.Claude.NeedsInput = NeedsInput(_claudeNeedsInputAt, now);
            snap.Codex.NeedsInput = NeedsInput(_codexNeedsInputAt, now);
            playingProvider = MusicPlayingProvider;
        }
        snap.MusicPlaying = playingProvider?.Invoke() ?? false;
        if (shouldRefresh) _ = Task.Run(RefreshBaseStatus);
        if (shouldRefreshLifecycle) _ = Task.Run(RefreshCodexLifecycleStatus);
        return snap;
    }

    void RefreshBaseStatus()
    {
        try
        {
            var statuses = _baseStatusLoader?.Invoke() ?? (new ClaudeStatus(), ReadCodex());
            var now = Now();
            lock (_lock)
            {
                _cached = new StatusSnapshot(statuses.Item1, statuses.Item2, (long)now);
                _cachedAt = now;
            }
        }
        finally
        {
            lock (_lock) _refreshInFlight = false;
        }
    }

    void RefreshCodexLifecycleStatus()
    {
        try
        {
            var status = _codexLifecycleLoader != null
                ? _codexLifecycleLoader()
                : ReadLatestCodexLifecycleStatus();
            lock (_lock)
            {
                _liveCodexStatus = status;
                _codexLifecycleCheckedAt = Now();
            }
        }
        finally
        {
            lock (_lock) _codexLifecycleRefreshInFlight = false;
        }
    }

    // MARK: - helpers

    static string StatusFromDelta(double delta)
    {
        if (delta < WorkingThreshold) return "working";
        if (delta < IdleThreshold) return "idle";
        return "offline";
    }

    static double? ParseIso(string s)
    {
        if (s == null) return null;
        if (DateTimeOffset.TryParse(s, null, System.Globalization.DateTimeStyles.RoundtripKind, out var d))
            return d.ToUnixTimeMilliseconds() / 1000.0;
        return null;
    }

    static double TodayStartEpoch() =>
        new DateTimeOffset(DateTime.Today).ToUnixTimeMilliseconds() / 1000.0;

    /// Lossy UTF-8 read split into lines (skips files locked by the CLIs).
    static string[] ReadLines(string path)
    {
        try
        {
            using var fs = new FileStream(path, FileMode.Open, FileAccess.Read,
                                          FileShare.ReadWrite | FileShare.Delete);
            using var reader = new StreamReader(fs, Encoding.UTF8);
            return reader.ReadToEnd().Split('\n', StringSplitOptions.RemoveEmptyEntries);
        }
        catch
        {
            return null;
        }
    }

    static int IntVal(JsonElement obj, string key)
    {
        if (obj.ValueKind == JsonValueKind.Object && obj.TryGetProperty(key, out var v)
            && v.ValueKind == JsonValueKind.Number)
            return (int)v.GetDouble();
        return 0;
    }

    static double? DoubleVal(JsonElement obj, string key)
    {
        if (obj.ValueKind == JsonValueKind.Object && obj.TryGetProperty(key, out var v)
            && v.ValueKind == JsonValueKind.Number)
            return v.GetDouble();
        return null;
    }

    static string StringVal(JsonElement obj, string key)
    {
        if (obj.ValueKind == JsonValueKind.Object && obj.TryGetProperty(key, out var v)
            && v.ValueKind == JsonValueKind.String)
            return v.GetString();
        return null;
    }

    static bool TryProp(JsonElement obj, string key, out JsonElement value)
    {
        value = default;
        return obj.ValueKind == JsonValueKind.Object && obj.TryGetProperty(key, out value);
    }

    // MARK: - Claude

    ClaudeStatus ReadClaude()
    {
        var todayStart = TodayStartEpoch();
        var now = Now();
        var tokensToday = 0;
        double lastMtime = 0;
        double? firstActiveInWindow = null;

        if (Directory.Exists(_claudeDir))
        {
            IEnumerable<string> files;
            try
            {
                files = Directory.EnumerateFiles(_claudeDir, "*.jsonl", SearchOption.AllDirectories);
            }
            catch
            {
                files = Array.Empty<string>();
            }
            foreach (var file in files)
            {
                double mtime;
                try
                {
                    mtime = new DateTimeOffset(File.GetLastWriteTimeUtc(file), TimeSpan.Zero)
                        .ToUnixTimeMilliseconds() / 1000.0;
                }
                catch
                {
                    continue;
                }
                if (mtime > lastMtime) lastMtime = mtime;
                if (mtime < todayStart) continue; // no activity today, skip parsing
                var lines = ReadLines(file);
                if (lines == null) continue;
                foreach (var line in lines)
                {
                    if (!line.Contains("\"usage\":{")) continue;
                    JsonDocument doc;
                    try { doc = JsonDocument.Parse(line); } catch { continue; }
                    using (doc)
                    {
                        var root = doc.RootElement;
                        if (!TryProp(root, "message", out var message)
                            || !TryProp(message, "usage", out var usage)) continue;
                        var entryEpoch = ParseIso(StringVal(root, "timestamp"));
                        if (entryEpoch.HasValue && entryEpoch.Value < todayStart) continue;
                        tokensToday += IntVal(usage, "input_tokens") + IntVal(usage, "output_tokens")
                            + IntVal(usage, "cache_creation_input_tokens")
                            + IntVal(usage, "cache_read_input_tokens");
                        if (entryEpoch.HasValue && now - entryEpoch.Value < 5 * 3600)
                        {
                            if (!firstActiveInWindow.HasValue || entryEpoch.Value < firstActiveInWindow.Value)
                                firstActiveInWindow = entryEpoch.Value;
                        }
                    }
                }
            }
        }

        var s = new ClaudeStatus { TokensToday = tokensToday };
        if (firstActiveInWindow.HasValue) s.SessionMin = (int)((now - firstActiveInWindow.Value) / 60);
        s.Status = StatusFromDelta(lastMtime > 0 ? now - lastMtime : 1e9);
        return s;
    }

    // MARK: - Codex

    string ReadLatestCodexLifecycleStatus()
    {
        var statuses = _codexLifecycleFiles.RecentPaths(
            TimeSpan.FromSeconds(CodexLifecycleFreshSeconds))
            .Select(path => StatusParsing.RecentCodexSessionStatus(ReadTailLines(path, 256 * 1024)));
        return StatusParsing.AggregateCodexLifecycleStatuses(statuses);
    }

    static string[] ReadTailLines(string path, int maxBytes)
    {
        try
        {
            using var stream = new FileStream(path, FileMode.Open, FileAccess.Read,
                FileShare.ReadWrite | FileShare.Delete);
            var start = Math.Max(0, stream.Length - maxBytes);
            stream.Seek(start, SeekOrigin.Begin);
            using var reader = new StreamReader(stream, Encoding.UTF8);
            var lines = reader.ReadToEnd().Split('\n', StringSplitOptions.RemoveEmptyEntries);
            return start > 0 && lines.Length > 0 ? lines[1..] : lines;
        }
        catch
        {
            return Array.Empty<string>();
        }
    }

    CodexStatus ReadCodex()
    {
        var now = Now();
        var todayStart = TodayStartEpoch();
        double lastMtime = 0;
        var activeFiles = new List<(string Path, double Mtime)>();
        var tokensToday = 0;

        // Windows may keep mtime unchanged while Codex holds the log open.
        // Count by record timestamps; cache unchanged files to avoid full rereads.
        if (Directory.Exists(_codexDir))
        {
            try
            {
                foreach (var file in Directory.EnumerateFiles(_codexDir, "*.jsonl", SearchOption.AllDirectories))
                {
                    _codexLifecycleFiles.Observe(file);
                    var info = new FileInfo(file);
                    var length = info.Length;
                    var write = info.LastWriteTimeUtc;
                    if (!_codexTokenCache.TryGetValue(file, out var cached)
                        || cached.Length != length || cached.Write != write || cached.Day != todayStart)
                    {
                        var lines = ReadLines(file);
                        if (lines != null)
                        {
                            cached = (length, write, todayStart, StatusParsing.CodexTokenDelta(lines, todayStart));
                            _codexTokenCache[file] = cached;
                        }
                    }
                    if (cached.Day == todayStart) tokensToday += cached.Tokens;
                    var mtime = new DateTimeOffset(write, TimeSpan.Zero)
                        .ToUnixTimeMilliseconds() / 1000.0;
                    if (mtime > lastMtime) lastMtime = mtime;
                    if (mtime >= todayStart) activeFiles.Add((file, mtime));
                }
            }
            catch
            {
                // partial scan is fine
            }
        }

        JsonElement? latestRateLimits = null;
        JsonDocument latestRateLimitsDoc = null;
        double latestRateLimitsTs = 0;
        var lifecycleStatuses = new List<string>();

        foreach (var (file, mtime) in activeFiles)
        {
            var lines = ReadLines(file);
            if (lines == null) continue;
            if (now - mtime <= CodexLifecycleFreshSeconds)
            {
                lifecycleStatuses.Add(StatusParsing.RecentCodexSessionStatus(lines));
            }
            foreach (var line in lines)
            {
                if (!line.Contains("\"token_count\"")) continue;
                JsonDocument doc;
                try { doc = JsonDocument.Parse(line); } catch { continue; }
                var root = doc.RootElement;
                if (!TryProp(root, "payload", out var payload)
                    || StringVal(payload, "type") != "token_count")
                {
                    doc.Dispose();
                    continue;
                }
                if (TryProp(payload, "rate_limits", out var rl))
                {
                    var e = ParseIso(StringVal(root, "timestamp")) ?? 0;
                    if (e >= latestRateLimitsTs)
                    {
                        latestRateLimitsTs = e;
                        latestRateLimitsDoc?.Dispose();
                        latestRateLimitsDoc = doc;
                        latestRateLimits = rl;
                        continue;
                    }
                }
                doc.Dispose();
            }
        }

        var s = new CodexStatus { TokensToday = tokensToday };
        var aggregateLifecycle = StatusParsing.AggregateCodexLifecycleStatuses(lifecycleStatuses);
        s.Status = aggregateLifecycle != null
            ? aggregateLifecycle
            : StatusFromDelta(lastMtime > 0 ? now - lastMtime : 1e9);
        if (latestRateLimits.HasValue)
        {
            // Local logs may supplement the weekly quota. A 5h quota is shown
            // only when the official usage endpoint explicitly reports it.
            var rl = latestRateLimits.Value;
            foreach (var slot in new[] { "primary", "secondary" })
            {
                if (!TryProp(rl, slot, out var w)) continue;
                var pct = DoubleVal(w, "used_percent");
                var winMin = (int?)DoubleVal(w, "window_minutes");
                int? resetMin = null;
                var reset = DoubleVal(w, "resets_at");
                if (reset.HasValue) resetMin = Math.Max(0, (int)((reset.Value - now) / 60));
                var window = Presentation.QuotaWindow(winMin * 60.0);
                if (window == "weekly")
                {
                    if (!s.WeeklyPct.HasValue)
                    {
                        s.WeeklyPct = pct;
                        s.WeeklyWindowMin = winMin;
                        s.WeeklyResetMin = resetMin;
                    }
                }
            }
        }
        latestRateLimitsDoc?.Dispose();
        return s;
    }
}

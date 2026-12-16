using Xunit;

namespace AIClockBridge;

public class StatusServiceTests
{
    [Fact]
    public void StatusPayloadContainsOnlyCodexAndTimestamp()
    {
        using var doc = System.Text.Json.JsonDocument.Parse(new StatusSnapshot(new ClaudeStatus(), new CodexStatus(), 1).ToJson());
        Assert.Equal(new[] { "codex", "ts" }, doc.RootElement.EnumerateObject().Select(x => x.Name).OrderBy(x => x));
    }

    [Fact]
    public void DailyTokensIncludesGrowingSessionWithYesterdayModificationTime()
    {
        var root = Path.Combine(Path.GetTempPath(), Guid.NewGuid().ToString("N"));
        Directory.CreateDirectory(root);
        var file = Path.Combine(root, "session.jsonl");
        var stale = DateTime.Today.AddDays(-1).ToUniversalTime();
        string Tokens(DateTime time, int total) => System.Text.Json.JsonSerializer.Serialize(new
        {
            timestamp = time.ToUniversalTime().ToString("O"),
            payload = new { type = "token_count", info = new { total_token_usage = new { total_tokens = total } } },
        }) + "\n";
        try
        {
            File.WriteAllText(file, Tokens(DateTime.Today.AddSeconds(-1), 1000));
            using var service = new StatusService(codexDirectory: root, codexProcessStart: () => null);
            var read = typeof(StatusService).GetMethod("ReadCodex",
                System.Reflection.BindingFlags.Instance | System.Reflection.BindingFlags.NonPublic);
            foreach (var total in new[] { 1150, 1450 })
            {
                File.AppendAllText(file, Tokens(DateTime.Now, total));
                File.SetLastWriteTimeUtc(file, stale);
                Assert.Equal(total - 1000, ((CodexStatus)read.Invoke(service, null)).TokensToday);
            }
        }
        finally { Directory.Delete(root, true); }
    }

    [Fact]
    public void NoRecentLifecycleClearsPreviouslyWorkingStatus()
    {
        var active = true;
        using var service = new StatusService(
            () => (new ClaudeStatus(), new CodexStatus { Status = "idle" }),
            () => Volatile.Read(ref active) ? "working" : null);
        service.Usage = new UsageFetcher();
        var refresh = typeof(StatusService).GetMethod("RefreshCodexLifecycleStatus",
            System.Reflection.BindingFlags.Instance | System.Reflection.BindingFlags.NonPublic);

        refresh.Invoke(service, null);
        Assert.Equal("working", service.Snapshot().Codex.Status);

        Volatile.Write(ref active, false);
        refresh.Invoke(service, null);
        var live = typeof(StatusService).GetField("_liveCodexStatus",
            System.Reflection.BindingFlags.Instance | System.Reflection.BindingFlags.NonPublic);
        Assert.Null(live.GetValue(service));
        Assert.NotEqual("working", service.Snapshot().Codex.Status);
    }
    [Theory]
    [InlineData("task_complete")]
    [InlineData("turn_aborted")]
    public void QuietExplicitTaskSurvivesOtherCompletionButNotTerminationOrProcessExit(string ending)
    {
        var root = Path.Combine(Path.GetTempPath(), Guid.NewGuid().ToString("N"));
        Directory.CreateDirectory(root);
        var now = DateTime.UtcNow;
        DateTime? processStart = now.AddMinutes(-10);
        var a = Path.Combine(root, "a.jsonl");
        var b = Path.Combine(root, "b.jsonl");
        var old = Path.Combine(root, "previous-process.jsonl");
        static string Event(string type) => System.Text.Json.JsonSerializer.Serialize(new { payload = new { type } }) + "\n";
        try
        {
            File.WriteAllText(a, Event("task_started"));
            File.SetLastWriteTimeUtc(a, now.AddSeconds(-120));
            File.WriteAllText(b, Event("task_complete"));
            File.WriteAllText(old, Event("task_started"));
            File.SetLastWriteTimeUtc(old, now.AddHours(-1));
            using var service = new StatusService(codexDirectory: root, codexProcessStart: () => processStart);
            void AssertSnapshot(string expected)
            {
                service.RefreshBaseStatus();
                service.RefreshCodexLifecycleStatus();
                Assert.Equal(expected, service.Snapshot().Codex.Status);
            }
            AssertSnapshot("working"); // Quiet A must beat completed B; old orphan cannot matter.
            AssertSnapshot("working"); // Cached read is identical.
            File.AppendAllText(a, Event(ending));
            File.SetLastWriteTimeUtc(a, now.AddSeconds(-120)); // Windows may retain mtime; length changed.
            AssertSnapshot("idle");
            File.AppendAllText(a, Event("task_started"));
            AssertSnapshot("working");
            processStart = DateTime.UtcNow.AddMinutes(1); // Replacement process started after all these files.
            AssertSnapshot("idle");
            processStart = null;
            service.RecordEvent("codex", "PreToolUse"); // Stale hook cannot keep exited Codex working.
            AssertSnapshot("offline");
        }
        finally { Directory.Delete(root, true); }
    }

    [Fact]
    public void FirstReadFindsLifecycleOutsideTailAndMarkerlessSilenceDoesNotStayWorking()
    {
        var root = Path.Combine(Path.GetTempPath(), Guid.NewGuid().ToString("N"));
        Directory.CreateDirectory(root);
        var path = Path.Combine(root, "long.jsonl");
        var quiet = DateTime.UtcNow.AddMinutes(-2);
        try
        {
            File.WriteAllText(path, "{\"payload\":{\"type\":\"task_started\"}}\n" + new string(' ', 300_000) + "\n");
            File.SetLastWriteTimeUtc(path, quiet);
            using var service = new StatusService(codexDirectory: root, codexProcessStart: () => quiet.AddMinutes(-1));
            Assert.Equal("working", service.ReadLatestCodexLifecycleStatus());
            File.AppendAllText(path, "{\"payload\":{\"type\":\"task_complete\"}}\n" + new string(' ', 300_000) + "\n");
            Assert.Equal("idle", service.ReadLatestCodexLifecycleStatus()); // Completion outside new bounded tail.
            File.WriteAllText(path, "{\"payload\":{\"type\":\"agent_message\"}}\n");
            File.SetLastWriteTimeUtc(path, quiet);
            // A fresh service gives an initial disk view, without synthetic watcher activity.
            using var markerless = new StatusService(codexDirectory: root, codexProcessStart: () => quiet.AddMinutes(-1));
            Assert.Equal("idle", markerless.ReadLatestCodexLifecycleStatus());
        }
        finally { Directory.Delete(root, true); }
    }

}

// StatusService only reads these members. The real class owns WinForms timers,
// which are outside this lifecycle-state test.
sealed class UsageFetcher
{
    public ProviderUsage Claude { get; } = new();
    public ProviderUsage Codex { get; } = new();
}

sealed class ProviderUsage
{
    public double? PrimaryPct { get; set; }
    public int? PrimaryResetMin { get; set; }
    public double? WeeklyPct { get; set; }
    public int? WeeklyResetMin { get; set; }
}

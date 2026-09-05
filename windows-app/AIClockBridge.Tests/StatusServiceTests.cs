using Xunit;

namespace AIClockBridge;

public class StatusServiceTests
{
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
            var service = new StatusService();
            typeof(StatusService).GetField("_codexDir",
                System.Reflection.BindingFlags.Instance | System.Reflection.BindingFlags.NonPublic)
                .SetValue(service, root);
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
        var service = new StatusService(
            () => (new ClaudeStatus(), new CodexStatus { Status = "idle" }),
            () => Volatile.Read(ref active) ? "working" : null);
        service.Usage = new UsageFetcher();
        service.MusicPlayingProvider = () => false;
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

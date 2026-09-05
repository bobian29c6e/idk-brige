using Xunit;

namespace AIClockBridge;

public class StatusServiceTests
{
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

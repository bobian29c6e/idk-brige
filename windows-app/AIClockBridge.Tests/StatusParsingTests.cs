using Xunit;
using System.Text.Json;

namespace AIClockBridge;

public class StatusParsingTests
{
    static string Event(string type) => JsonSerializer.Serialize(new
    {
        timestamp = "2026-08-20T08:43:28.000Z",
        payload = new { type },
    });

    static string Tokens(string timestamp, int total) => JsonSerializer.Serialize(new
    {
        timestamp,
        payload = new
        {
            type = "token_count",
            info = new { total_token_usage = new { total_tokens = total } },
        },
    });

    [Fact]
    public void CompletionBeatsTrailingNonLifecycleWrites()
    {
        Assert.Equal("idle", StatusParsing.CodexLifecycleStatus(new[]
        {
            Event("task_started"), Event("task_complete"), Event("token_count"),
        }));
        Assert.Equal("working", StatusParsing.CodexLifecycleStatus(new[]
        {
            Event("task_started"), Event("task_complete"), Event("task_started"),
        }));
    }

    [Fact]
    public void AnyWorkingSessionKeepsAggregateStatusWorking()
    {
        Assert.Equal("working", StatusParsing.AggregateCodexLifecycleStatuses(new[]
        {
            "idle", "working",
        }));
        Assert.Equal("idle", StatusParsing.AggregateCodexLifecycleStatuses(new[]
        {
            "idle", null,
        }));
    }

    [Fact]
    public void RecentlyModifiedSessionWithoutLifecycleMarkerIsStillWorking()
    {
        var outputOnly = new[]
        {
            "{\"timestamp\":\"2026-09-02T12:55:02.781Z\",\"type\":\"event_msg\",\"payload\":{\"type\":\"agent_reasoning\"}}",
        };

        Assert.Equal("working", StatusParsing.RecentCodexSessionStatus(outputOnly));
        Assert.Equal("idle", StatusParsing.RecentCodexSessionStatus(new[]
        {
            outputOnly[0], Event("task_complete"),
        }));
    }

    [Fact]
    public void StopHookDoesNotOverrideAnotherWorkingSession()
    {
        Assert.Equal("working", StatusParsing.ApplyCodexEventStatus(
            "working", "idle", eventIsFresh: true));
        Assert.Equal("working", StatusParsing.ApplyCodexEventStatus(
            "idle", "working", eventIsFresh: true));
        Assert.Equal("working", StatusParsing.ApplyCodexEventStatus(
            "working", "idle", eventIsFresh: false));
    }

    [Fact]
    public void CodexQuotaPrefersFiveHourWindowWhenPresent()
    {
        Assert.Equal("5H", Presentation.CodexQuotaLabel(25, 40));
        Assert.Equal("WEEK", Presentation.CodexQuotaLabel(null, 40));
    }

    [Fact]
    public void DailyTokensUsesTimestampDeltaAcrossMidnight()
    {
        var lines = new[]
        {
            Tokens("2026-08-19T15:59:00.000Z", 1_000),
            Tokens("2026-08-19T16:01:00.000Z", 1_200),
            Tokens("2026-08-20T07:00:00.000Z", 1_260),
        };
        var start = DateTimeOffset.Parse("2026-08-19T16:00:00Z").ToUnixTimeSeconds();

        Assert.Equal(260, StatusParsing.CodexTokenDelta(lines, start));
    }

    [Fact]
    public void DailyTokensCountsResetCounterInResumedDesktopSession()
    {
        var lines = new[]
        {
            Tokens("2026-09-07T01:58:01Z", 353_364),
            Tokens("2026-09-18T03:04:31Z", 53_183),
            Tokens("2026-09-18T03:05:56Z", 120_365),
        };
        var start = DateTimeOffset.Parse("2026-09-18T00:00:00+08:00").ToUnixTimeSeconds();
        Assert.Equal(120_365, StatusParsing.CodexTokenDelta(lines, start));
    }

    [Fact]
    public void DailyTokensSumsSegmentsWithoutCountingRepeatedSnapshots()
    {
        var lines = new[]
        {
            Tokens("2026-09-17T08:00:00Z", 1_000),
            Tokens("2026-09-17T09:00:00Z", 100),
            Tokens("2026-09-18T01:00:00Z", 150),
            Tokens("2026-09-18T01:00:01Z", 150),
            Tokens("2026-09-18T02:00:00Z", 20),
            Tokens("2026-09-18T02:00:01Z", 20),
            Tokens("2026-09-18T03:00:00Z", 40),
        };
        var start = DateTimeOffset.Parse("2026-09-18T00:00:00+08:00").ToUnixTimeSeconds();
        Assert.Equal(90, StatusParsing.CodexTokenDelta(lines, start));
    }
}

using System.Text.Json;
using Xunit;

namespace AIClockBridge.Tests;

public class BridgeSnapshotTests
{
    [Fact]
    public void ComposeNestsOnlyRequestedPayloads()
    {
        var status = """{"ts":1,"claude":{"status":"idle"},"codex":{"status":"working"}}""";
        var net = """{"seq":24,"rx":[1,2],"tx":[3,4]}""";

        var json = BridgeSnapshot.Compose(status, net: net);
        using var document = JsonDocument.Parse(json);

        Assert.Equal(1, document.RootElement.GetProperty("ts").GetInt32());
        Assert.True(document.RootElement.TryGetProperty("net", out _));
        Assert.False(document.RootElement.TryGetProperty("music", out _));
    }

    [Fact]
    public void ComposeRejectsInvalidStatusJson()
    {
        Assert.Null(BridgeSnapshot.Compose("not-json"));
    }
}

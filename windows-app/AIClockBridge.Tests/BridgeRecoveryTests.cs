using System.Net.Sockets;
using System.Text;
using Xunit;

namespace AIClockBridge;

public class BridgeRecoveryTests
{
    [Fact]
    public async Task SimultaneousBoardsPipelineAndRecoverFromBadRequest()
    {
        using var server = new MiniHttpServer(0, new() { ["/snapshot"] = () => "ok"u8.ToArray() });
        server.Start();
        async Task Board()
        {
            using var client = new TcpClient();
            await client.ConnectAsync("127.0.0.1", server.Port);
            using var stream = client.GetStream();
            var poll = "GET /snapshot HTTP/1.1\r\nConnection: keep-alive\r\n\r\n";
            var bad = "POST /event HTTP/1.1\r\nContent-Length: -1\r\n\r\n";
            await stream.WriteAsync(Encoding.ASCII.GetBytes(string.Concat(Enumerable.Repeat(poll, 100)) + bad));
            using var reader = new StreamReader(stream);
            var response = await reader.ReadToEndAsync().WaitAsync(TimeSpan.FromSeconds(5));
            Assert.Equal(101, response.Split("Connection: keep-alive").Length);
            Assert.Contains("okHTTP/1.1 400 Bad Request", response);
        }
        await Task.WhenAll(Board(), Board(), Board());
    }

    [Fact]
    public void IndependentBackoffAndNetworkChange()
    {
        var a = new BridgeRecovery();
        var b = new BridgeRecovery();
        var time = DateTime.UtcNow;
        for (int i = 0; i < 3; i++)
        {
            Assert.True(a.Begin("a", time, false, "a"));
            Assert.False(a.Begin("b", time, false, "a"));
            a.Finish("timeout", true, time);
            time = time.AddSeconds(10);
        }
        Assert.False(a.Begin("a", time, false, "a"));
        Assert.True(b.Begin("a", time, false, ""));
        Assert.True(a.Begin("new", time, true, "a"));
        a.Finish("waiting", false, time);
        Assert.False(a.Begin("new", time, true, "new"));
        Assert.Empty(a.Message);
    }

    [Fact]
    public void OnlyWriteKnownOldAddressOrEmptySelectedDevice()
    {
        foreach (bool selected in new[] { true, false })
        foreach (var known in new[] { "", "old" })
        foreach (var current in new[] { "", "other", "old", "new" })
            Assert.Equal(current == "old" && known == "old" || current == "" && selected,
                         BridgeRecovery.ShouldUpdate(current, "new", known, selected));
    }

    [Fact]
    public void ShowSpecificFailureAndReset()
    {
        var info = new DeviceInfo { Bridge = "a", BridgeError = "connect", BridgeFailures = 2, ElapsedMs = 4000 };
        Assert.Equal("TCP 连接失败 ×2 · 4000ms", info.Diagnosis("a"));
        Assert.Contains("地址不同", info.Diagnosis("b"));
        info.BridgeError = "wifi";
        Assert.Equal("Wi-Fi 已断开", info.Diagnosis("b"));
        info.BridgeError = "";
        Assert.Equal("等待首次数据", info.Diagnosis("a"));
    }
}

using System.Net;
using System.Net.Sockets;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using Xunit;

namespace AIClockBridge;

public class ParityTests
{
    [Theory]
    [InlineData("169.254.218.18", false)]
    [InlineData("127.0.0.1", false)]
    [InlineData("224.0.0.2", false)]
    [InlineData("192.168.31.199", true)]
    public void RouteRejectsUnusableInterfaces(string address, bool usable) =>
        Assert.Equal(usable, DeviceClient.UsableAddress(IPAddress.Parse(address)));

    [Fact]
    public void InheritedTotalsDuplicatesNullAndLargeCountersMatchMac()
    {
        static string Row(long total, long? last) => JsonSerializer.Serialize(new
        {
            timestamp = "2026-12-15T08:00:00Z",
            payload = new { type = "token_count", info = new
            {
                total_token_usage = new { total_tokens = total },
                last_token_usage = last.HasValue ? new { total_tokens = last.Value } : null
            }}
        });
        var lines = new[] { Row(3_000_000_000, 51), Row(3_000_000_000, 51),
            """{"payload":{"type":"token_count","info":null},"timestamp":"2026-12-15T08:00:00Z"}""",
            Row(3_000_001_000, 76), Row(3_000_001_020, null), Row(12, null), Row(18, -2) };
        Assert.Equal(159L, StatusParsing.CodexTokenDelta(lines, 0));
        Assert.Equal(20L, StatusParsing.CodexTokenDelta(new[] {Row(1000, null), Row(1020, null)}, 0));
    }

    [Fact]
    public async Task PollsRejectImpostorsAndTrackIndependentReconnects()
    {
        var history = new DevicePollHistory();
        var now = DateTime.UtcNow;
        const string a = "192.168.31.11", b = "192.168.31.167";
        Assert.False(await history.Record(a, now, () => Task.FromResult(false)));
        Assert.False(await history.Record(a, now.AddSeconds(29), () => throw new Exception()));
        Assert.Empty(history.Rows(null, now));
        Assert.True(await history.Record(b, now.AddSeconds(30), () => Task.FromResult(true)));
        Assert.True(await history.Record(a, now.AddSeconds(30), () => Task.FromResult(true)));
        await Task.WhenAll(Enumerable.Range(1, 100).Select(i =>
            history.Record(b, now.AddSeconds(30).AddMilliseconds(i), () => throw new Exception())));
        var rows = history.Rows(a, now.AddSeconds(45).AddMilliseconds(50));
        Assert.Equal(new[] {a, b}, rows.Select(row => row.Ip));
        Assert.True(rows[0].Selected);
        Assert.False(rows[0].Online);
        Assert.True(rows[1].Online);
        Assert.True(await history.Record(b, now.AddSeconds(45).AddMilliseconds(60), () => throw new Exception()));
        Assert.True(await history.Record(a, now.AddSeconds(46), () => Task.FromResult(true)));
        Assert.All(history.Rows(b, now.AddSeconds(46)), row => Assert.True(row.Online));
        Assert.Single(history.Rows("192.168.31.99", now.AddSeconds(47)), row => row.Selected && !row.Online);
    }

    [Fact]
    public async Task RealSocketsRejectBrokenRequestsAndServeConcurrentClients()
    {
        int writes = 0, polls = 0;
        using var server = new MiniHttpServer(0, new()
        {
            ["/snapshot"] = () => "ok"u8.ToArray(),
            ["/watch/status"] = () => new StatusSnapshot(new(), new(), 99).ToJson(true)
        }, new() { ["/event"] = body => { Interlocked.Increment(ref writes); return body; } });
        server.OnRequest = (_, _) => Interlocked.Increment(ref polls);
        server.Start();
        async Task<string> Send(string message)
        {
            using var client = new TcpClient();
            await client.ConnectAsync(IPAddress.Loopback, server.Port);
            using var stream = client.GetStream();
            await stream.WriteAsync(Encoding.ASCII.GetBytes(message));
            client.Client.Shutdown(SocketShutdown.Send);
            using var reader = new StreamReader(stream);
            return await reader.ReadToEndAsync().WaitAsync(TimeSpan.FromSeconds(5));
        }
        foreach (var header in new[] { "Content-Length: -1", "Content-Length: 1\r\nContent-Length: 2",
            "Transfer-Encoding: chunked", "Content-Length: 99999999999999999999" })
            Assert.StartsWith("HTTP/1.1 400 Bad Request\r\n", await Send($"POST /event HTTP/1.1\r\n{header}\r\n\r\n"));
        Assert.StartsWith("HTTP/1.1 413", await Send("POST /event HTTP/1.1\r\nContent-Length: 1000001\r\n\r\n"));
        Assert.StartsWith("HTTP/1.1 431", await Send($"GET /snapshot HTTP/1.1\r\nX: {new string('a', 17000)}\r\n\r\n"));
        Assert.Empty(await Send("POST /event HTTP/1.1\r\nContent-Length: 6\r\n\r\nabc"));
        Assert.Equal(0, writes);
        Assert.EndsWith("abc", await Send("POST /event HTTP/1.1\r\nContent-Length: 3\r\n\r\nabc"));
        Assert.Equal(1, writes);
        Assert.Contains("aiclock-watch", await Send("GET /watch/status HTTP/1.1\r\n\r\n"));
        Assert.StartsWith("HTTP/1.1 404", await Send("POST /snapshot HTTP/1.1\r\n\r\n"));
        Assert.Equal(0, polls);
        var replies = await Task.WhenAll(Enumerable.Range(0, 64).Select(i => Send($"GET /snapshot?q={i} HTTP/1.1\r\n\r\n")));
        Assert.All(replies, reply => Assert.EndsWith("ok", reply));
        Assert.Equal(64, polls);
    }

    [Fact]
    public async Task WatchRegistrationsSurviveRestartAndPushOnlyOnChanges()
    {
        var dir = Directory.CreateTempSubdirectory();
        try
        {
            var fake = new PushTransport();
            using var http = new HttpClient(fake);
            var keyPath = Path.Combine(dir.FullName, "test.p8");
            using var key = ECDsa.Create(ECCurve.NamedCurves.nistP256);
            File.WriteAllText(keyPath, key.ExportPkcs8PrivateKeyPem());
            var secret = new string('x', 32);
            var config = new WatchPushService.Config("team", "key", keyPath, "app.push-type.widgets", "sandbox", secret);
            var watch = new WatchPushService(dir.FullName, http);
            Assert.Contains("not_configured", Encoding.UTF8.GetString(watch.Register([])));
            File.WriteAllText(Path.Combine(dir.FullName, "watch-push.json"), JsonSerializer.Serialize(config));
            watch = new WatchPushService(dir.FullName, http);
            Assert.Contains("invalid_registration", Encoding.UTF8.GetString(watch.Register("{}"u8.ToArray())));
            var body = JsonSerializer.SerializeToUtf8Bytes(new
                { secret, installationID = Guid.NewGuid(), token = new string('a', 64), enabled = true });
            Assert.Contains("registered", Encoding.UTF8.GetString(watch.Register(body)));
            watch = new WatchPushService(dir.FullName, http);
            var now = DateTime.UtcNow;
            await watch.Observe(new() {Status="idle"}, now);
            await watch.Observe(new() {Status="idle", TokensToday=20}, now.AddSeconds(1));
            Assert.Empty(fake.Requests);
            await watch.Observe(new() {Status="working"}, now.AddSeconds(2));
            Assert.Single(fake.Requests);
            await watch.Observe(new() {Status="working"}, now.AddSeconds(31));
            Assert.Single(fake.Requests);
            await watch.Observe(new() {Status="working"}, now.AddSeconds(32));
            Assert.Equal(2, fake.Requests.Count);
            Assert.All(fake.Requests, request => Assert.Equal("api.sandbox.push.apple.com", request.Host));
            Assert.Contains("\"devices\":0", Encoding.UTF8.GetString(watch.Diagnostics()));
        }
        finally { dir.Delete(true); }
    }

    sealed class PushTransport : HttpMessageHandler
    {
        public readonly List<Uri> Requests = new();
        protected override Task<HttpResponseMessage> SendAsync(HttpRequestMessage request, CancellationToken cancellationToken)
        {
            Requests.Add(request.RequestUri);
            return Task.FromResult(new HttpResponseMessage(Requests.Count == 1 ? HttpStatusCode.ServiceUnavailable : HttpStatusCode.Gone)
                { Content = new StringContent("{}") });
        }
    }
}

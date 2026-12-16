using System.Net.Sockets;
using System.Reflection;
using System.Text;
using Xunit;

namespace AIClockBridge;

public class MiniHttpServerTests
{
    [Fact]
    public async Task UpgradeListenerServesPrivateHtmlAndBinaryPost()
    {
        using var server = new MiniHttpServer(0,
            new() { ["/private/"] = () => "page"u8.ToArray() },
            new() { ["/private/upload"] = body => body }) { LocalOnly = true };
        server.Start();
        using var client = new HttpClient(new HttpClientHandler { UseProxy = false });
        client.BaseAddress = new Uri($"http://127.0.0.1:{server.Port}/private/");
        using var page = await client.GetAsync("");
        Assert.Equal("text/html", page.Content.Headers.ContentType.MediaType);
        Assert.False(page.Headers.Contains("Access-Control-Allow-Origin"));
        var bytes = new byte[32768 + 72];
        Random.Shared.NextBytes(bytes);
        using var reply = await client.PostAsync("upload", new ByteArrayContent(bytes));
        Assert.Equal(bytes, await reply.Content.ReadAsByteArrayAsync());
    }

    [Fact]
    public void JsonRoutesAndUnknownRoutesKeepTheirResponsesAfterRemovingBinaryRoutes()
    {
        var server = new MiniHttpServer(0,
            new() { ["/snapshot"] = () => Encoding.UTF8.GetBytes("{\"codex\":{}}") },
            new() { ["/event"] = body => body });
        using var client = new TcpClient();
        var respond = typeof(MiniHttpServer).GetMethod("BuildResponse", BindingFlags.Instance | BindingFlags.NonPublic)!;
        string Response(string method, string path, string body = "") => Encoding.UTF8.GetString(
            (byte[])respond.Invoke(server, new object[] { client, method, path, Encoding.UTF8.GetBytes(body), false })!);

        var snapshot = Response("GET", "/snapshot?probe=1");
        Assert.StartsWith("HTTP/1.1 200 OK\r\n", snapshot);
        Assert.Contains("Content-Type: application/json\r\n", snapshot);
        Assert.EndsWith("{\"codex\":{}}", snapshot);
        Assert.EndsWith("{\"event\":\"Stop\"}", Response("POST", "/event", "{\"event\":\"Stop\"}"));
        Assert.StartsWith("HTTP/1.1 404 Not Found\r\n", Response("GET", "/music/cover.raw"));
        Assert.StartsWith("HTTP/1.1 404 Not Found\r\n", Response("POST", "/snapshot"));
    }
}

using System.Net.Sockets;
using System.Reflection;
using System.Text;
using Xunit;

namespace AIClockBridge;

public class MiniHttpServerTests
{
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

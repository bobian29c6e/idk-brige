using System.Net;
using System.Net.Sockets;
using System.Text;

namespace AIClockBridge;

// Port of the Swift Network.framework server: a tiny HTTP/1.1 listener on
// 0.0.0.0:<port>. Raw TcpListener instead of HttpListener because binding
// HttpListener to non-localhost prefixes needs an admin urlacl — a plain
// socket doesn't (only the usual firewall prompt on first run).
sealed class MiniHttpServer : IDisposable
{
    readonly int _port;
    readonly Dictionary<string, Func<byte[]>> _routes;
    readonly Dictionary<string, Func<byte[], byte[]>> _postRoutes;
    TcpListener _listener;

    /// Called with (path, remoteIP) for every request. The ESP32-S3 polls
    /// /status constantly, so this is how the app learns the device's LAN
    /// address without any scanning.
    public Action<string, string> OnRequest;

    public MiniHttpServer(int port,
                          Dictionary<string, Func<byte[]>> routes,
                          Dictionary<string, Func<byte[], byte[]>> postRoutes = null)
    {
        _port = port;
        _routes = routes;
        _postRoutes = postRoutes ?? new();
    }

    public bool LocalOnly { get; init; }
    public void Start()
    {
        _listener = new TcpListener(LocalOnly ? IPAddress.Loopback : IPAddress.Any, _port);
        _listener.Start();
        Task.Run(AcceptLoop);
    }

    public void Dispose() => _listener?.Stop();
    internal int Port => ((IPEndPoint)_listener.LocalEndpoint).Port;

    async Task AcceptLoop()
    {
        while (true)
        {
            TcpClient client;
            try
            {
                client = await _listener.AcceptTcpClientAsync();
            }
            catch
            {
                return; // listener stopped
            }
            _ = Task.Run(() => Handle(client));
        }
    }

    async Task Handle(TcpClient client)
    {
        using (client)
        {

            client.SendTimeout = 10_000;
            NetworkStream stream;
            try
            {
                stream = client.GetStream();
            }
            catch
            {
                return;
            }

            var buf = new List<byte>(4096);
            var chunk = new byte[65536];

            try
            {
                while (true)
                {
                    using var timeout = new CancellationTokenSource(TimeSpan.FromSeconds(LocalOnly ? 30 : 10));
                    int headerEnd = FindHeaderEnd(buf);
                    if (headerEnd > 16384) return;
                    // read until end of headers
                    while (headerEnd < 0)
                    {
                        int n = await stream.ReadAsync(chunk, timeout.Token);
                        if (n <= 0) return;
                        buf.AddRange(chunk.AsSpan(0, n).ToArray());
                        headerEnd = FindHeaderEnd(buf);
                        if (headerEnd > 16384 || (headerEnd < 0 && buf.Count > 16384 + 3))
                        {
                            await Reject("431 Request Header Fields Too Large");
                            return;
                        }
                    }

                    var header = Encoding.UTF8.GetString(buf.ToArray(), 0, headerEnd);
                    var headerLines = header.Split(new[] { "\r\n", "\n" }, StringSplitOptions.RemoveEmptyEntries);
                    if (LocalOnly)
                    {
                        var hosts = headerLines.Where(x => x.StartsWith("Host:", StringComparison.OrdinalIgnoreCase)).ToArray();
                        if (hosts.Length != 1 || hosts[0][5..].Trim() != $"127.0.0.1:{Port}") return;
                    }
                    var parts = (headerLines.Length > 0 ? headerLines[0] : "").Split(' ');
                    var method = parts.Length >= 1 ? parts[0].ToUpperInvariant() : "GET";
                    var path = parts.Length >= 2 ? parts[1] : "/";

                    async Task Reject(string status) => await stream.WriteAsync(Encoding.ASCII.GetBytes(
                        $"HTTP/1.1 {status}\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"), timeout.Token);
                    int contentLength = 0;
                    bool hasLength = false;
                    foreach (var line in headerLines)
                    {
                        if (line.StartsWith("transfer-encoding:", StringComparison.OrdinalIgnoreCase))
                        {
                            await Reject("400 Bad Request");
                            return;
                        }
                        if (!line.StartsWith("content-length:", StringComparison.OrdinalIgnoreCase)) continue;
                        var value = line["content-length:".Length..].Trim();
                        if (hasLength || !value.All(char.IsAsciiDigit) || !int.TryParse(value, out contentLength))
                        {
                            await Reject("400 Bad Request");
                            return;
                        }
                        if (contentLength > 1_000_000)
                        {
                            await Reject("413 Payload Too Large");
                            return;
                        }
                        hasLength = true;
                    }

                    int bodyStart = headerEnd + 4;
                    if (contentLength > 0)
                    {
                        while (buf.Count - bodyStart < contentLength)
                        {
                            int n = await stream.ReadAsync(chunk, timeout.Token);
                            if (n <= 0) return;
                            buf.AddRange(chunk.AsSpan(0, n).ToArray());
                        }
                    }
                    int bodyEnd = Math.Min(buf.Count, bodyStart + contentLength);
                    var requestBody = buf.GetRange(bodyStart, Math.Max(0, bodyEnd - bodyStart)).ToArray();

                    var connections = headerLines.Where(x => x.StartsWith("Connection:", StringComparison.OrdinalIgnoreCase)).ToArray();
                    bool reuse = method == "GET" && path == "/snapshot" && parts.Last() == "HTTP/1.1"
                        && contentLength == 0 && connections.Length == 1
                        && connections[0][11..].Trim().Equals("keep-alive", StringComparison.OrdinalIgnoreCase);
                    var response = BuildResponse(client, method, path, requestBody, reuse);
                    await stream.WriteAsync(response, timeout.Token);
                    if (!reuse) return;
                    buf.RemoveRange(0, bodyEnd);
                }
            }
            catch
            {
                // broken pipe / malformed request: just drop the connection
            }
        }
    }

    static int FindHeaderEnd(List<byte> buf)
    {
        for (int i = 0; i + 3 < buf.Count; i++)
        {
            if (buf[i] == '\r' && buf[i + 1] == '\n' && buf[i + 2] == '\r' && buf[i + 3] == '\n')
                return i;
        }
        return -1;
    }

    byte[] BuildResponse(TcpClient client, string method, string path, byte[] requestBody, bool reuse)
    {
        var clean = path.Split('?')[0];
        var ip = (client.Client.RemoteEndPoint as IPEndPoint)?.Address?.ToString() ?? "";
        if (ip.StartsWith("::ffff:")) ip = ip["::ffff:".Length..]; // v4-mapped


        byte[] body;
        string statusLine, contentType;
        if (method == "POST" && _postRoutes.TryGetValue(clean, out var postHandler))
        {
            body = postHandler(requestBody);
            statusLine = "200 OK";
            contentType = "application/json";
        }
        else if (method == "GET" && _routes.TryGetValue(clean, out var provider))
        {
            if (ip.Length > 0 && clean is "/snapshot" or "/status") OnRequest?.Invoke(clean, ip);
            body = provider();
            statusLine = "200 OK";
            contentType = !LocalOnly ? "application/json" :
                clean.EndsWith("/firmware", StringComparison.Ordinal) ? "application/octet-stream" : "text/html; charset=utf-8";
        }
        else
        {
            body = Encoding.UTF8.GetBytes("not found");
            statusLine = "404 Not Found";
            contentType = "text/plain";
        }

        var header = $"HTTP/1.1 {statusLine}\r\n"
            + $"Content-Type: {contentType}\r\n"
            + $"Content-Length: {body.Length}\r\n"
            + (LocalOnly ? "Cache-Control: no-store\r\nX-Frame-Options: DENY\r\nContent-Security-Policy: default-src 'none'; style-src 'unsafe-inline'; script-src 'unsafe-inline'; connect-src 'self'; frame-ancestors 'none'; base-uri 'none'\r\n" : "Access-Control-Allow-Origin: *\r\n")
            + $"Connection: {(reuse ? "keep-alive" : "close")}\r\n\r\n";
        var headerBytes = Encoding.UTF8.GetBytes(header);
        var response = new byte[headerBytes.Length + body.Length];
        headerBytes.CopyTo(response, 0);
        body.CopyTo(response, headerBytes.Length);
        return response;
    }
}

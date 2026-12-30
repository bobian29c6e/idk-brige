using System.Diagnostics;
using System.Net;
using System.Security.Cryptography;
using System.Text.Json;

namespace AIClockBridge;

sealed class UpgradeSession : IDisposable
{
    static readonly HttpClient Http = new(new HttpClientHandler { UseProxy = false, AllowAutoRedirect = false })
        { MaxResponseContentBufferSize = 16384 };
    static readonly byte[] Failed = JsonSerializer.SerializeToUtf8Bytes(new { code = "transport", error = "设备没有响应或地址已改变" });
    readonly MiniHttpServer _server;
    readonly string _id;
    readonly object _gate = new();
    readonly System.Threading.Timer _expiry;
    string _ip;
    long _last = -60000;
    public bool Recent => Environment.TickCount64 - Interlocked.Read(ref _last) < 35000;
    public static bool Valid(string id) => id?.Length == 12 && id.All(char.IsAsciiHexDigit);

    public UpgradeSession(string ip, string id, bool manage, FirmwarePackage package = null)
    {
        if (!Valid(id) || !IPAddress.TryParse(ip, out var addr) ||
            addr.AddressFamily != System.Net.Sockets.AddressFamily.InterNetwork)
            throw new ArgumentException("设备信息无效");
        _id = id;
        _ip = ip;
        string prefix = $"/{Guid.NewGuid():N}/";
        using var stream = typeof(UpgradeSession).Assembly.GetManifestResourceStream("OTA.html");
        using var buffer = new MemoryStream();
        stream.CopyTo(buffer);
        var html = buffer.ToArray();
        var posts = new Dictionary<string, Func<byte[], byte[]>>();
        foreach (string name in new[] { "key", "status", "pair", "challenge", "upload", "cancel", "revoke" })
            posts[prefix + name] = body => Handle(name, body);
        var routes = new Dictionary<string, Func<byte[]>> { [prefix] = () => html };
        if (package != null) routes[prefix + "firmware"] = () => package.Bytes;
        _server = new MiniHttpServer(0, routes, posts) { LocalOnly = true };
        _server.Start();
        _expiry = new System.Threading.Timer(_ => { if (!Recent) Dispose(); }, null, 900000, 60000);
        string fragment = id + "," + ip + (manage ? ",manage" : package != null ? ",auto" : "");
        try { Process.Start(new ProcessStartInfo($"http://127.0.0.1:{_server.Port}{prefix}#{fragment}") { UseShellExecute = true }); }
        catch { Dispose(); throw; }
    }

    byte[] Handle(string action, byte[] body)
    {
        lock (_gate)
        {
            if (action == "key") return Vault(body);
            if (action == "upload") Interlocked.Exchange(ref _last, Environment.TickCount64);
            if (action == "cancel") Interlocked.Exchange(ref _last, -60000);
            var result = Send(_ip, action, body);
            if (result != null) return result;
            if (action == "status")
                foreach (var row in DeviceClient.Devices())
                {
                    if (row.Ip == _ip || !IPAddress.TryParse(row.Ip, out _)) continue;
                    result = Send(row.Ip, action, body);
                    if (result == null) continue;
                    _ip = row.Ip;
                    return result;
                }
            return Failed;
        }
    }

    byte[] Send(string host, string action, byte[] body)
    {
        try
        {
            using var timeout = new CancellationTokenSource(action == "status" ? 3000 : 15000);
            using var req = new HttpRequestMessage(action == "status" ? HttpMethod.Get : HttpMethod.Post,
                $"http://{host}/api/ota/{action}");
            if (action != "status") req.Content = new ByteArrayContent(body);
            using var response = Http.Send(req, timeout.Token);
            if ((int)response.StatusCode is not (200 or 409 or 413)) return null;
            var data = response.Content.ReadAsByteArrayAsync().GetAwaiter().GetResult();
            using var doc = JsonDocument.Parse(data);
            return doc.RootElement.GetProperty("device_id").GetString() == _id ? data : null;
        }
        catch { return null; }
    }

    byte[] Vault(byte[] data)
    {
        try
        {
            string dir = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData),
                "AIClockBridge", "OTA");
            string path = Path.Combine(dir, _id + ".dat");
            var entropy = System.Text.Encoding.ASCII.GetBytes(_id);
            const DataProtectionScope scope = DataProtectionScope.CurrentUser;
            if (data.Length == 0)
            {
                if (!File.Exists(path)) return "{}"u8.ToArray();
                var key = ProtectedData.Unprotect(File.ReadAllBytes(path), entropy, scope);
                return JsonSerializer.SerializeToUtf8Bytes(new { key = Convert.ToHexString(key) });
            }
            if (data.Length == 1) File.Delete(path);
            else if (data.Length == 32)
            {
                Directory.CreateDirectory(dir);
                File.WriteAllBytes(path + ".tmp", ProtectedData.Protect(data, entropy, scope));
                File.Move(path + ".tmp", path, true);
            }
            else return Failed;
            return "{}"u8.ToArray();
        }
        catch { return JsonSerializer.SerializeToUtf8Bytes(new { error = "无法访问 Windows 用户密钥" }); }
    }

    public void Dispose()
    {
        _expiry.Dispose();
        _server.Dispose();
    }
}

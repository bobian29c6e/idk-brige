using System.Net;
using System.Net.Http.Headers;
using System.Net.NetworkInformation;
using System.Net.Sockets;
using System.Text.Json;

namespace AIClockBridge;

// Talks to the ESP32-S3 display's own HTTP API, so everything the device's web
// page can do (switch display, set bridge host, upload/reset pet GIFs) is
// available straight from the tray. Device address persists in Settings.

class DeviceInfo
{
    public string Ip = "";
    public bool PetSpaceError;
    public string Firmware = "", OtaId = "";
    public string Ssid = "";
    public string Bridge = "";
    public string BridgeError = "";
    public int BridgeFailures, ElapsedMs;

    public string Diagnosis(string expected)
    {
        if (BridgeError == "wifi") return "Wi-Fi 已断开";
        if (Bridge.Length == 0) return "未设置桥接地址";
        if (expected != null && Bridge != expected) return $"桥接地址不同 · {Bridge}";
        var reason = BridgeError switch
        {
            "connect" => "TCP 连接失败", "timeout" => "响应超时", "http" => "HTTP 错误",
            "json" => "数据格式错误", "incomplete" => "响应不完整", "transport" => "传输中断",
            "memory" => "内存不足", "client" => "客户端初始化失败", _ => null
        };
        if (reason != null) return $"{reason} ×{BridgeFailures} · {ElapsedMs}ms";
        if (LastUpdateS < 0) return "等待首次数据";
        return LastUpdateS > 10 ? $"数据已中断 {LastUpdateS}秒" : "桥接已连接";
    }
    public string Mode = "codex";
    public string Effective = "codex";
    public string Showing = "";
    public int LastUpdateS = -1;       // seconds since the device last got /status data, -1 = never
    public int SpriteRev;              // bumped by the device on animation change
    public int Brightness = 100;       // backlight 0-100 (0 = off)
    public bool CodexCustomSprite;
    public bool CodexFramesReady;
    public int CodexW = 120, CodexH = 120;
}

class DeviceException : Exception
{
    public DeviceException(string message) : base(message) { }
}

static class DeviceClient
{
    public static readonly string[] AllowedModes = { "codex" };
    const string LastSeenKey = "device_last_seen";

    // per-request CancellationTokenSources carry the timeouts (5s info, 8s
    // posts, 30s sprite pull, 60s GIF upload+on-device decode), so the client
    // itself must not impose a shorter global one
    static readonly HttpClient Http = new(new HttpClientHandler { UseProxy = false, AllowAutoRedirect = false })
    {
        Timeout = Timeout.InfiniteTimeSpan,
    };

    static readonly DeviceBinding Binding = new(key => Settings.Get(key, null), Settings.Set);

    public static string Host => Binding.Host;
    public static bool IsManuallySelected => Binding.IsManual;
    public static void SelectManually(string host) => Binding.SelectManually(host);
    public static void EnableAutomaticSelection() => Binding.EnableAutomaticSelection();
    public static bool TryAdoptHost(string host) => Binding.TryAdopt(host);

    /// Last LAN address that polled our /status — i.e. the clock itself.
    public static string LastSeenIp
    {
        get => Settings.Get(LastSeenKey);
        set => Settings.Set(LastSeenKey, value);
    }

    public static Uri BaseUrl => DeviceUrl(Host);

    internal static Uri DeviceUrl(string host)
    {
        var h = host.Trim();
        if (h.Length == 0) return null;
        return Uri.TryCreate(h.StartsWith("http", StringComparison.OrdinalIgnoreCase) ? h : $"http://{h}",
            UriKind.Absolute, out var uri) ? uri : null;
    }

    static Uri Resolve(string path)
    {
        var b = BaseUrl ?? throw new DeviceException("未设置设备地址，请先在菜单里填写设备 IP");
        return new Uri(b, path);
    }

    /// GET /api/info
    public static async Task<DeviceInfo> FetchInfo(Uri target = null)
    {
        using var cts = new CancellationTokenSource(TimeSpan.FromSeconds(5));
        string body;
        try
        {
            body = await Http.GetStringAsync(new Uri(target ?? BaseUrl ?? throw new DeviceException("未设置设备地址"), "api/info"), cts.Token);
        }
        catch (DeviceException) { throw; }
        catch (Exception e)
        {
            throw new DeviceException($"无法连接设备：{e.Message}");
        }
        try
        {
            using var doc = JsonDocument.Parse(body);
            var root = doc.RootElement;
            if (!IsDevice(root)) throw new DeviceException("设备响应解析失败");
            var info = new DeviceInfo
            {
                Ip = Str(root, "ip"),
                PetSpaceError = root.TryGetProperty("pet_space_error", out var space) && space.ValueKind == JsonValueKind.True,
                Firmware = Str(root, "firmware"),
                OtaId = root.TryGetProperty("ota", out var ota) && ota.ValueKind == JsonValueKind.True
                    ? Str(root, "device_id") : "",
                Ssid = Str(root, "ssid"),
                Bridge = Str(root, "bridge"),
                BridgeError = root.TryGetProperty("wifi_connected", out var wifi) && wifi.ValueKind == JsonValueKind.False
                    ? "wifi" : Str(root, "bridge_error"),
                BridgeFailures = Int(root, "bridge_failures"),
                ElapsedMs = Int(root, "bridge_elapsed_ms"),
                Mode = Str(root, "mode", "codex"),
                SpriteRev = Int(root, "sprite_rev"),
                Brightness = Int(root, "brightness", 100),
                Showing = Str(root, "showing"),
            };
            info.Effective = Str(root, "effective", info.Mode);
            if (info.Showing.Length == 0) info.Showing = info.Effective;
            var uptimeMs = Long(root, "uptime_ms");
            var lastUpdateMs = Long(root, "last_update_ms");
            info.LastUpdateS = lastUpdateMs > 0
                ? (int)Math.Max(0, (uptimeMs - lastUpdateMs) / 1000) : -1;
            if (root.TryGetProperty("codex", out var codex))
            {
                info.CodexCustomSprite = Bool(codex, "custom_sprite") || Bool(codex, "custom");
                info.CodexFramesReady = Bool(codex, "frames_ready");
                info.CodexW = Int(codex, "w", 120);
                info.CodexH = Int(codex, "h", 120);
            }
            return info;
        }
        catch (Exception)
        {
            throw new DeviceException("设备响应解析失败");
        }
    }

    /// POST /api/display  mode=codex
    public static Task SetDisplayMode(string mode)
    {
        if (!AllowedModes.Contains(mode))
            throw new DeviceException($"不支持的显示模式：{mode}");
        return PostForm("api/display", new() { ["mode"] = mode });
    }

    /// POST /api/bridge  host=ip:port
    static string PairingKey(Uri target) => $"paired_bridge.{target.Host}:{target.Port}";

    public static async Task SetBridgeHost(string bridgeHost, Uri target = null)
    {
        target ??= BaseUrl ?? throw new DeviceException("未设置设备地址");
        await PostForm("api/bridge", new() { ["host"] = bridgeHost }, target);
        Settings.Set(PairingKey(target), bridgeHost);
    }

    /// POST /api/brightness  level=0-100 (0 = backlight off); device persists it
    public static Task SetBrightness(int level, Uri target = null) =>
        PostForm("api/brightness", new() { ["level"] = level.ToString() }, target);

    /// POST /sprite/codex  multipart GIF upload — the device decodes
    /// and rescales the GIF on-board, then swaps the animation immediately.
    public static async Task UploadGif(byte[] gif, string slot)
    {
        var frames = SpriteFramePackage.EncodeGif(gif)
            ?? throw new DeviceException("无法生成设备桌宠帧包");
        await UploadAnimation(gif, frames, slot);
    }

    public static Task UploadAnimation(byte[] gif, byte[] frames, string slot) =>
        UploadAnimation(BaseUrl ?? throw new DeviceException("未设置设备地址"), gif, frames, slot);

    internal static async Task UploadAnimation(Uri target, byte[] gif, byte[] frames, string slot,
        HttpClient client = null)
    {
        client ??= Http;
        var url = new Uri(target, $"sprite/{slot}");
        using var content = new MultipartFormDataContent($"aiclock-{Guid.NewGuid()}");
        string transaction = Guid.NewGuid().ToString();
        content.Headers.Add("X-Pet-Transaction", transaction);
        var filePart = new ByteArrayContent(gif);
        filePart.Headers.ContentType = new MediaTypeHeaderValue("image/gif");
        content.Add(filePart, "file", "pet.gif");
        using var cts = new CancellationTokenSource(TimeSpan.FromSeconds(60)); // on-device decode
        HttpResponseMessage resp;
        try
        {
            resp = await client.PostAsync(url, content, cts.Token);
        }
        catch (Exception e)
        {
            throw new DeviceException($"上传失败：{e.Message}");
        }
        using (resp) await ThrowUnlessOk(resp);
        await UploadFramePackage(target, frames, slot, client, transaction);
    }

    public static Task UploadFramePackage(byte[] frames, string slot) =>
        UploadFramePackage(BaseUrl ?? throw new DeviceException("未设置设备地址"), frames, slot, Http);

    static async Task UploadFramePackage(Uri target, byte[] frames, string slot, HttpClient client, string transaction = null)
    {
        using var content = new ByteArrayContent(frames);
        if (transaction != null) content.Headers.Add("X-Pet-Transaction", transaction);
        content.Headers.ContentType = new MediaTypeHeaderValue("application/octet-stream");
        using var cts = new CancellationTokenSource(TimeSpan.FromSeconds(30));
        HttpResponseMessage response;
        try
        {
            response = await client.PostAsync(new Uri(target, $"sprite/{slot}/frames"), content, cts.Token);
        }
        catch (Exception e)
        {
            throw new DeviceException($"上传设备帧失败：{e.Message}");
        }
        using (response) await ThrowUnlessOk(response);
    }

    /// POST /sprite/codex/reset — back to the compiled-in animation.
    public static Task ResetSprite(string slot) => PostForm($"sprite/{slot}/reset", new());

    /// GET /sprite/codex — returns the active custom GIF. Built-in
    /// sprites intentionally return 404; the desktop app then uses its bundled
    /// copy of the same default animation.
    public static async Task<byte[]> FetchSpriteGif(string slot, Uri target = null)
    {
        using var cts = new CancellationTokenSource(TimeSpan.FromSeconds(30));
        byte[] data;
        try
        {
            data = await Http.GetByteArrayAsync(new Uri(target ?? BaseUrl, $"sprite/{slot}"), cts.Token);
        }
        catch (DeviceException) { throw; }
        catch (Exception e)
        {
            throw new DeviceException($"拉取动画失败：{e.Message}");
        }
        if (data.Length <= 1) throw new DeviceException("设备响应解析失败");
        return data;
    }


    public static async Task SyncMissingSpriteFrames(Func<StatusSnapshot> snapshotProvider)
    {
        var target = BaseUrl;
        if (target == null) return;
        DeviceInfo info;
        try { info = await FetchInfo(target); }
        catch { return; }
        if (BaseUrl != target) return;
        await CodexDesktopPetSyncCoordinator.Shared.Update(snapshotProvider(), info.CodexFramesReady, target);
    }

    // MARK: - internals

    static async Task PostForm(string path, Dictionary<string, string> fields, Uri target = null)
    {
        var url = target == null ? Resolve(path) : new Uri(target, path);
        using var content = new FormUrlEncodedContent(fields);
        using var cts = new CancellationTokenSource(TimeSpan.FromSeconds(8));
        HttpResponseMessage resp;
        try
        {
            resp = await Http.PostAsync(url, content, cts.Token);
        }
        catch (Exception e)
        {
            throw new DeviceException($"请求失败：{e.Message}");
        }
        using (resp) await ThrowUnlessOk(resp);
    }

    static async Task ThrowUnlessOk(HttpResponseMessage resp)
    {
        if (resp.IsSuccessStatusCode) return;
        var msg = "";
        try { msg = await resp.Content.ReadAsStringAsync(); } catch { }
        throw new DeviceException($"设备返回 HTTP {(int)resp.StatusCode} {msg}");
    }

    static string Str(JsonElement o, string k, string dflt = "")
        => o.TryGetProperty(k, out var v) && v.ValueKind == JsonValueKind.String
            ? v.GetString() : dflt;

    static int Int(JsonElement o, string k, int dflt = 0)
        => o.TryGetProperty(k, out var v) && v.ValueKind == JsonValueKind.Number
            ? (int)v.GetDouble() : dflt;

    static long Long(JsonElement o, string k, long dflt = 0)
        => o.TryGetProperty(k, out var v) && v.ValueKind == JsonValueKind.Number
            ? (long)v.GetDouble() : dflt;

    static bool Bool(JsonElement o, string k)
        => o.TryGetProperty(k, out var v)
            && (v.ValueKind == JsonValueKind.True || v.ValueKind == JsonValueKind.False)
            && v.GetBoolean();

    // MARK: - discovery / pairing

    /// Checks whether `ip` answers like our clock (GET /api/info with the
    /// expected JSON shape).
    public static async Task<bool> VerifyDevice(string ip, double timeoutSeconds = 2, HttpClient client = null)
    {
        try
        {
            using var cts = new CancellationTokenSource(TimeSpan.FromSeconds(timeoutSeconds));
            var body = await (client ?? Http).GetStringAsync(new Uri(DeviceUrl(ip), "api/info"), cts.Token);
            using var doc = JsonDocument.Parse(body);
            return IsDevice(doc.RootElement);
        }
        catch
        {
            return false;
        }
    }

    static bool IsDevice(JsonElement root) =>
        root.ValueKind == JsonValueKind.Object && root.TryGetProperty("mode", out var mode)
        && mode.ValueKind == JsonValueKind.String && root.TryGetProperty("sprite_rev", out var revision)
        && revision.ValueKind == JsonValueKind.Number;

    /// Preserve a manual binding; automatic bindings may follow a changed LAN address.
    public static async Task<string> AutoPair(Action<string> progress)
    {
        var configured = Host;
        var manual = IsManuallySelected;
        var found = await FindDevice(configured, LastSeenIp, async ip =>
        {
            progress($"验证 {ip}…");
            return await VerifyDevice(ip);
        }, () => ScanSubnet(progress), manual);
        if (found == null) return null;
        if (!manual && !TryAdoptHost(found)) return null;
        return Host == found ? found : null;
    }

    internal static async Task<string> FindDevice(string configured, string seen,
        Func<string, Task<bool>> verify, Func<Task<string>> scan, bool manual = true)
    {
        // An offline saved device is still the selected device. Another board
        // answering /api/info is not evidence that its address changed.
        if (manual && configured.Length > 0) return await verify(configured) ? configured : null;
        if (seen.Length > 0 && await verify(seen)) return seen;
        if (configured.Length > 0 && configured != seen && await verify(configured)) return configured;
        return await scan();
    }

    /// Parallel sweep of the local /24 (254 hosts, ~0.8s timeout each,
    /// 32-wide). Only used when the passive route came up empty.
    static async Task<string> ScanSubnet(Action<string> progress)
    {
        var myIp = LocalIPv4();
        var dot = myIp?.LastIndexOf('.') ?? -1;
        if (myIp == null || dot < 0) return null;
        var prefix = myIp[..dot];
        progress($"扫描 {prefix}.1-254…");

        using var sem = new SemaphoreSlim(32);
        string found = null;
        var tasks = new List<Task>();
        for (int n = 1; n <= 254; n++)
        {
            var ip = $"{prefix}.{n}";
            if (ip == myIp) continue;
            tasks.Add(Task.Run(async () =>
            {
                await sem.WaitAsync();
                try
                {
                    if (Volatile.Read(ref found) != null) return;
                    if (await VerifyDevice(ip, 0.8))
                        Interlocked.CompareExchange(ref found, ip, null);
                }
                finally
                {
                    sem.Release();
                }
            }));
        }
        await Task.WhenAll(tasks);
        return found;
    }

    // MARK: - pairing watchdog

    static readonly DevicePollHistory Polls = new();
    public static DateTime LastPollAt(Uri target) => Polls.LastPollAt(target?.Host ?? "");
    public static bool IsCurrentDevicePolling(TimeSpan maxAge) =>
        DateTime.UtcNow - LastPollAt(BaseUrl) <= maxAge;

    public static IReadOnlyList<DeviceRow> Devices() => Polls.Rows(BaseUrl?.Host, DateTime.UtcNow);

    public static void ObservePoll(string path, string ip)
    {
        if (path != "/status" && path != "/snapshot") return;
        if (!IPAddress.TryParse(ip, out var address) || !UsableAddress(address)) return;
        _ = RecordPoll(ip);
    }

    static async Task RecordPoll(string ip)
    {
        var target = BaseUrl;
        var address = target?.Host == ip ? target.AbsoluteUri : ip;
        if (!await Polls.Record(ip, DateTime.UtcNow, () => VerifyDevice(address))) return;
        if (IsManuallySelected) return;
        var current = BaseUrl;
        if (current != null && current.Host != ip && IsCurrentDevicePolling(DevicePollHistory.OnlineFor)) return;
        if (current?.Host == ip || TryAdoptHost(ip)) LastSeenIp = ip;
    }

    static readonly System.Collections.Concurrent.ConcurrentDictionary<string, BridgeRecovery> Checks = new();
    static readonly SingleFlightGate Discovery = new();
    static DateTime nextDiscovery;
    public static string RecoveryStatus(string ip) => Checks.TryGetValue(ip, out var check) ? check.Message : "";

    public static async Task HealPairingIfNeeded(int port)
    {
        var selected = BaseUrl;
        var rows = Devices().ToList();
        foreach (var key in Settings.KeysWithPrefix("paired_bridge."))
        {
            if (!key.EndsWith(":80", StringComparison.Ordinal)) continue;
            var ip = key["paired_bridge.".Length..^3];
            if (rows.Any(r => r.Ip == ip) || !IPAddress.TryParse(ip, out var addr) || !UsableAddress(addr)) continue;
            if (Settings.Get(key) != $"{LocalIPv4ForDevice(ip)}:{port}")
                rows.Add(new(ip, false, false, ""));
        }
        var tasks = rows.Select(row => CheckDevice(row, selected, port)).ToArray();
        if (!IsManuallySelected && !IsCurrentDevicePolling(TimeSpan.FromMinutes(3)) && Discovery.TryEnter())
        {
            try
            {
                if (DateTime.UtcNow >= nextDiscovery)
                {
                    nextDiscovery = DateTime.UtcNow.AddMinutes(5);
                    await AutoPair(_ => { });
                }
            }
            finally { Discovery.Exit(); }
        }
        await Task.WhenAll(tasks);
    }

    static async Task CheckDevice(DeviceRow row, Uri selected, int port)
    {
        if (!IPAddress.TryParse(row.Ip, out var ip) || !UsableAddress(ip)) return;
        var target = row.Selected ? selected : DeviceUrl(row.Ip);
        if (target?.Host != row.Ip) return;
        var local = LocalIPv4ForDevice(row.Ip);
        if (local == null) return;
        var desired = $"{local}:{port}";
        var key = PairingKey(target);
        var known = Settings.Get(key);
        var check = Checks.GetOrAdd(row.Ip, _ => new BridgeRecovery());
        if (!check.Begin(desired, DateTime.UtcNow, row.Online, known)) return;
        try
        {
            var info = await FetchInfo(target);
            if (info.Ip != row.Ip) { check.Finish("设备地址不符", true); return; }
            if ((row.Selected && BaseUrl != target) || LocalIPv4ForDevice(row.Ip) != local || info.BridgeError == "wifi"
                || Settings.Get(key) != known)
            {
                check.Finish("等待网络稳定", false);
                return;
            }
            if (info.Bridge == desired)
            {
                if (known != desired) Settings.Set(key, desired);
                check.Finish(info.Diagnosis(desired), info.LastUpdateS < 0 || info.LastUpdateS > 10);
                return;
            }
            if (info.Bridge.Length > 0 && info.Bridge != known) Settings.Set(key, "");
            if (!BridgeRecovery.ShouldUpdate(info.Bridge, desired, known, BaseUrl == target))
            {
                check.Finish(info.Diagnosis(desired), false);
                return;
            }
            await SetBridgeHost(desired, target);
            check.Finish("地址已更新，等待回连", false);
        }
        catch (Exception e)
        {
            check.Finish("设备访问失败", true);
            Console.Error.WriteLine($"[pair] {row.Ip} {e.Message}");
        }
    }

    /// LAN IPv4 used to reach the configured ESP. Asking the routing table
    /// avoids accidentally publishing a Tailscale/VMware address to the clock.
    public static string LocalIPv4ForDevice(string deviceHost)
    {
        var host = (deviceHost ?? "").Trim();
        if (host.StartsWith("http://", StringComparison.OrdinalIgnoreCase)
            || host.StartsWith("https://", StringComparison.OrdinalIgnoreCase))
        {
            if (Uri.TryCreate(host, UriKind.Absolute, out var uri)) host = uri.Host;
        }
        else
        {
            host = host.Split(':')[0];
        }

        if (!IPAddress.TryParse(host, out var target)
            || target.AddressFamily != AddressFamily.InterNetwork) return LocalIPv4();
        try
        {
            using var socket = new Socket(AddressFamily.InterNetwork, SocketType.Dgram, ProtocolType.Udp);
            socket.Connect(new IPEndPoint(target, 80));
            var local = (socket.LocalEndPoint as IPEndPoint)?.Address;
            return UsableAddress(local) ? local.ToString() : LocalIPv4();
        }
        catch
        {
            return LocalIPv4();
        }
    }

    internal static bool UsableAddress(IPAddress address)
    {
        if (address?.AddressFamily != AddressFamily.InterNetwork || IPAddress.IsLoopback(address)) return false;
        var bytes = address.GetAddressBytes();
        return bytes[0] is > 0 and < 224 && !(bytes[0] == 169 && bytes[1] == 254);
    }

    /// Fallback LAN IPv4 of this PC. Prefers an interface with a default
    /// gateway; pairing should normally use LocalIPv4ForDevice instead.
    public static string LocalIPv4()
    {
        string best = null;
        try
        {
            foreach (var nic in NetworkInterface.GetAllNetworkInterfaces())
            {
                if (nic.OperationalStatus != OperationalStatus.Up) continue;
                if (nic.NetworkInterfaceType == NetworkInterfaceType.Loopback) continue;
                var props = nic.GetIPProperties();
                var hasGateway = props.GatewayAddresses
                    .Any(g => g.Address?.AddressFamily == AddressFamily.InterNetwork);
                foreach (var addr in props.UnicastAddresses)
                {
                    if (!UsableAddress(addr.Address)) continue;
                    var ip = addr.Address.ToString();
                    if (hasGateway) return ip;
                    best ??= ip;
                }
            }
        }
        catch
        {
            // fall through
        }
        return best;
    }
}

// Empty manual marker means explicitly automatic; missing marker with an old
// saved host is conservatively protected until the user requests discovery.
sealed class DeviceBinding(Func<string, string> read, Action<string, string> write)
{
    readonly object _lock = new();
    public string Host
    {
        get { lock (_lock) return read("device_manual_host") is { Length: > 0 } manual
            ? manual : read("device_host") ?? ""; }
    }
    public bool IsManual
    {
        get { lock (_lock) return read("device_manual_host") is string manual
            ? manual.Length > 0 : Host.Length > 0; }
    }
    public void SelectManually(string host)
    {
        lock (_lock)
        {
            write("device_manual_host", host.Trim());
            write("device_host", host.Trim());
        }
    }
    public void EnableAutomaticSelection()
    {
        lock (_lock) write("device_manual_host", "");
    }
    public bool TryAdopt(string host)
    {
        lock (_lock)
        {
            if (IsManual) return false;
            write("device_manual_host", "");
            write("device_host", host);
            return true;
        }
    }
}

record DeviceRow(string Ip, bool Selected, bool Online, string Status);

sealed class DevicePollHistory
{
    public static readonly TimeSpan OnlineFor = TimeSpan.FromSeconds(15);
    readonly object gate = new();
    readonly Dictionary<string, DateTime> polls = new();
    readonly Dictionary<string, DateTime> checks = new();

    public void Observe(string host, DateTime at)
    {
        lock (gate)
            if (at > polls.GetValueOrDefault(host)) polls[host] = at;
    }

    public DateTime LastPollAt(string host)
    {
        lock (gate) return polls.GetValueOrDefault(host);
    }

    public async Task<bool> Record(string ip, DateTime now, Func<Task<bool>> verify)
    {
        lock (gate)
        {
            if (polls.TryGetValue(ip, out var last) && now - last <= OnlineFor)
            {
                Observe(ip, now);
                return true;
            }
            if (now - checks.GetValueOrDefault(ip) < TimeSpan.FromSeconds(30)) return false;
            checks[ip] = now;
        }
        var valid = await verify();
        if (!valid) return false;
        lock (gate)
        {
            checks.Remove(ip);
            Observe(ip, now);
        }
        return true;
    }

    static uint NumericAddress(string host) =>
        IPAddress.TryParse(host, out var ip) && ip.AddressFamily == AddressFamily.InterNetwork
            ? System.Buffers.Binary.BinaryPrimitives.ReadUInt32BigEndian(ip.GetAddressBytes()) : uint.MaxValue;

    public IReadOnlyList<DeviceRow> Rows(string selected, DateTime now)
    {
        lock (gate)
        {
            var rows = new List<DeviceRow>();
            foreach (var (ip, at) in polls.OrderBy(pair => NumericAddress(pair.Key)))
            {
                var age = now - at;
                var online = age <= OnlineFor;
                var elapsed = age.TotalSeconds < 60 ? $"{(int)age.TotalSeconds}秒"
                    : age.TotalMinutes < 60 ? $"{(int)age.TotalMinutes}分钟" : $"{(int)age.TotalHours}小时";
                rows.Add(new(ip, ip == selected, online, online ? "在线" : $"离线 · {elapsed}前连接"));
            }
            if (!string.IsNullOrEmpty(selected) && !polls.ContainsKey(selected))
                rows.Add(new(selected, true, false, "未收到桥接请求"));
            return rows;
        }
    }
}


sealed class BridgeRecovery
{
    readonly object gate = new();
    string route;
    DateTime nextCheck;
    bool busy;
    int failures;
    public volatile string Message = "";

    public bool Begin(string address, DateTime now, bool online, string known)
    {
        lock (gate)
        {
            if (busy) return false;
            bool changed = route != address;
            route = address;
            if (online && known == address)
            {
                failures = 0;
                Message = "";
                return false;
            }
            if (!changed && now < nextCheck) return false;
            busy = true;
            return true;
        }
    }

    public void Finish(string status, bool failed, DateTime? now = null)
    {
        lock (gate)
        {
            busy = false;
            failures = failed ? Math.Min(failures + 1, 9999) : 0;
            Message = failed ? $"{status} ×{failures}" : status;
            nextCheck = (now ?? DateTime.UtcNow).AddSeconds(failures >= 3 ? 30 : 10);
        }
    }

    public static bool ShouldUpdate(string current, string desired, string known, bool selected) =>
        !string.IsNullOrEmpty(desired) && current != desired && (current.Length == 0 ? selected : current == known);
}

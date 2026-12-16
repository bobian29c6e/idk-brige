using System.Net;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;

namespace AIClockBridge;

sealed class WatchPushService
{
    internal record Config(string teamID, string keyID, string privateKeyPath, string topic,
        string environment, string registrationSecret);
    record Registration(string installationID, string token, string secret, bool? enabled);
    static readonly HttpClient Client = new() { Timeout = TimeSpan.FromSeconds(15) };
    readonly object gate = new();
    readonly string store;
    readonly Config config;
    readonly HttpClient http;
    Dictionary<string, string> devices = new();
    string result = "disabled";
    (string Status, bool NeedsInput)? previous;
    bool pending, sending;
    DateTime nextSend, jwtExpires;
    DateTime? retryAt;
    int retries;
    string jwt;

    public WatchPushService(string directory, HttpClient transport = null)
    {
        http = transport ?? Client;
        store = Path.Combine(directory, "watch-push-devices.json");
        try
        {
            var c = JsonSerializer.Deserialize<Config>(File.ReadAllText(Path.Combine(directory, "watch-push.json")));
            if (c?.registrationSecret is not { Length: >= 32 } || c.environment is not ("sandbox" or "production")
                || string.IsNullOrEmpty(c.teamID) || string.IsNullOrEmpty(c.keyID)
                || c.topic?.EndsWith(".push-type.widgets", StringComparison.Ordinal) != true) return;
            if (File.Exists(store))
                devices = JsonSerializer.Deserialize<Dictionary<string, string>>(File.ReadAllText(store)) ?? new();
            config = c;
            result = "waiting";
        }
        catch (FileNotFoundException) { }
        catch (DirectoryNotFoundException) { }
        catch (Exception) { result = "configuration_error"; }
    }

    public bool Configured => config != null;
    public byte[] Diagnostics()
    {
        lock (gate) return JsonSerializer.SerializeToUtf8Bytes(new
            { configured = Configured, devices = devices.Count, last_result = result });
    }

    static byte[] Reply(bool ok, string message) => JsonSerializer.SerializeToUtf8Bytes(new { ok, message });

    public byte[] Register(byte[] body)
    {
        if (!Configured) return Reply(false, "not_configured");
        Registration input = null;
        try
        {
            if (body.Length < 4096) input = JsonSerializer.Deserialize<Registration>(body);
        }
        catch (JsonException) { }
        if (input?.secret != config.registrationSecret || input.enabled == null || !Guid.TryParseExact(input.installationID, "D", out _)
            || input.token is not { Length: >= 32 and <= 512 } || input.token.Length % 2 != 0
            || !input.token.All(char.IsAsciiHexDigit)) return Reply(false, "invalid_registration");
        lock (gate)
        {
            if (!devices.ContainsKey(input.installationID) && devices.Count >= 16) return Reply(false, "device_limit");
            var updated = new Dictionary<string, string>(devices);
            if (input.enabled.Value) updated[input.installationID] = input.token.ToLowerInvariant();
            else updated.Remove(input.installationID);
            return Save(updated) ? Reply(true, "registered") : Reply(false, "storage_failed");
        }
    }

    bool Save(Dictionary<string, string> updated)
    {
        try
        {
            File.WriteAllBytes(store + ".tmp", JsonSerializer.SerializeToUtf8Bytes(updated));
            File.Move(store + ".tmp", store, true);
            devices = updated;
            return true;
        }
        catch (Exception) { return false; }
    }

    internal async Task Observe(CodexStatus state, DateTime now)
    {
        Dictionary<string, string> targets;
        lock (gate)
        {
            if (!Configured) return;
            var current = (state.Status, state.NeedsInput);
            if (previous.HasValue && previous.Value != current) pending = true;
            previous = current;
            if (sending || devices.Count == 0 || now < nextSend || (!pending && !(retryAt <= now))) return;
            if (pending) retries = 0;
            pending = false;
            retryAt = null;
            sending = true;
            nextSend = now.AddSeconds(5);
            targets = new(devices);
        }

        var outcome = "accepted";
        bool transient = false;
        var invalid = new List<string>();
        try
        {
            if (jwt == null || now >= jwtExpires)
            {
                jwt = Authorization(now);
                jwtExpires = now.AddMinutes(50);
            }
            var host = config.environment == "production" ? "api.push.apple.com" : "api.sandbox.push.apple.com";
            foreach (var (id, token) in targets)
            {
                try
                {
                    using var request = new HttpRequestMessage(HttpMethod.Post, $"https://{host}/3/device/{token}")
                    {
                        Version = HttpVersion.Version20,
                        VersionPolicy = HttpVersionPolicy.RequestVersionExact,
                        Content = new StringContent("""{"aps":{"content-changed":true}}""", Encoding.UTF8, "application/json")
                    };
                    request.Headers.Authorization = new("bearer", jwt);
                    request.Headers.Add("apns-push-type", "widgets");
                    request.Headers.Add("apns-topic", config.topic);
                    request.Headers.Add("apns-priority", "5");
                    request.Headers.Add("apns-collapse-id", "codex-status");
                    request.Headers.Add("apns-expiration", new DateTimeOffset(now).AddMinutes(5).ToUnixTimeSeconds().ToString());
                    using var response = await http.SendAsync(request).ConfigureAwait(false);
                    int code = (int)response.StatusCode;
                    if (code == 200) continue;
                    var reason = "";
                    try
                    {
                        using var doc = JsonDocument.Parse(await response.Content.ReadAsByteArrayAsync().ConfigureAwait(false));
                        if (doc.RootElement.TryGetProperty("reason", out var field)) reason = field.GetString() ?? "";
                    }
                    catch (JsonException) { }
                    if (code == 410 || reason is "BadDeviceToken" or "Unregistered") invalid.Add(id);
                    if (code == 429 || code >= 500) transient = true;
                    outcome = $"apns_{code}_" + new string(reason.Where(char.IsAsciiLetterOrDigit).Take(64).ToArray());
                }
                catch (Exception) { transient = true; outcome = "network_error"; }
            }
        }
        catch (Exception) { outcome = "credentials_error"; }
        finally
        {
            lock (gate)
            {
                if (invalid.Count > 0)
                {
                    var updated = new Dictionary<string, string>(devices);
                    foreach (var id in invalid)
                        if (updated.GetValueOrDefault(id) == targets[id]) updated.Remove(id);
                    if (!Save(updated)) outcome = "storage_failed";
                }
                result = outcome;
                if (transient && retries < 3) retryAt = now.AddSeconds(30 * ++retries);
                sending = false;
            }
        }
    }

    string Authorization(DateTime now)
    {
        static string Encode(byte[] data) => Convert.ToBase64String(data).TrimEnd('=').Replace('+', '-').Replace('/', '_');
        var header = Encode(JsonSerializer.SerializeToUtf8Bytes(new { alg = "ES256", kid = config.keyID }));
        var payload = Encode(JsonSerializer.SerializeToUtf8Bytes(new { iss = config.teamID, iat = new DateTimeOffset(now).ToUnixTimeSeconds() }));
        var message = $"{header}.{payload}";
        using var key = ECDsa.Create();
        key.ImportFromPem(File.ReadAllText(Environment.ExpandEnvironmentVariables(config.privateKeyPath)));
        return message + "." + Encode(key.SignData(Encoding.ASCII.GetBytes(message), HashAlgorithmName.SHA256));
    }
}

using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using System.Text.RegularExpressions;

namespace AIClockBridge;

sealed record FirmwarePackage(string Version, byte[] Bytes)
{
    static (System.Version Sem, int Build)? Parse(string text)
    {
        if (text == null || !Regex.IsMatch(text, @"\A[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}\+[0-9]{1,9}\z")) return null;
        var parts = text.Split('+');
        return (System.Version.Parse(parts[0]), int.Parse(parts[1]));
    }

    public static bool ValidVersion(string current) => Parse(current) != null;
    public bool Newer(string current) => Parse(current) is { } a && Parse(Version) is { } b &&
        b.Sem > a.Sem && b.Build > a.Build;

    public static FirmwarePackage Verify(byte[] image)
    {
        if (image.Length is < 8192 or > 1638400 || image.Length % 4096 != 0 ||
            image[0] != 233 || BitConverter.ToUInt16(image,12) != 9 ||
            BitConverter.ToUInt32(image,32) != 0xabcd5432) return null;
        string Field(int at) => Encoding.ASCII.GetString(image, at, 32).Split('\0')[0];
        var version = Field(48);
        if (Field(80) != "otakulink_JC4827W543_v1" || Parse(version) == null) return null;
        var block = image.AsSpan(image.Length - 4096);
        var digest = SHA256.HashData(image.AsSpan(0,image.Length-4096));
        uint crc = uint.MaxValue;
        foreach (var b in block[..1196])
        {
            crc ^= b;
            for (int i=0; i<8; i++) crc = (crc >> 1) ^ ((crc & 1) == 1 ? 0xedb88320u : 0u);
        }
        if (BitConverter.ToUInt32(block[1196..]) != ~crc || block[0] != 231 || block[1] != 2 || !block[4..36].SequenceEqual(digest) ||
            block[1200..1216].ContainsAnyExcept((byte)0) || block[1216..].ContainsAnyExcept((byte)255)) return null;
        using var reader = new StreamReader(typeof(FirmwareFeed).Assembly.GetManifestResourceStream("OTA.html"));
        var key = Regex.Match(reader.ReadToEnd(), "const spki='([^']+)'").Groups[1].Value;
        using var rsa = RSA.Create();
        rsa.ImportSubjectPublicKeyInfo(Convert.FromBase64String(key), out _);
        var signature = block[812..1196].ToArray();
        Array.Reverse(signature);
        return rsa.VerifyHash(digest, signature, HashAlgorithmName.SHA256, RSASignaturePadding.Pss)
            ? new(version, image) : null;
    }
}

sealed class FirmwareFeed
{
    const string Repo = "bobian29c6e/idk-brige";
    const string Asset = "otakulink_JC4827W543_v1.bin";
    static readonly HttpClient Client = new() { Timeout = TimeSpan.FromSeconds(40), MaxResponseContentBufferSize = 1638400 };
    static FirmwareFeed() => Client.DefaultRequestHeaders.UserAgent.ParseAdd("OtakuLink-Bridge");
    readonly string _cache;
    readonly Func<string,Task<byte[]>> _fetch;
    readonly object _gate = new();
    Task _pending;
    public volatile FirmwarePackage Latest;
    public volatile string Status = "正在检查更新…";

    public FirmwareFeed(string cache = null, Func<string,Task<byte[]>> fetch = null)
    {
        _cache = cache ?? Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData),
            "AIClockBridge", "firmware.bin");
        _fetch = fetch ?? Client.GetByteArrayAsync;
    }

    public Task Check()
    {
        lock (_gate) return _pending is { IsCompleted: false } ? _pending : _pending = Task.Run(Refresh);
    }

    async Task Refresh()
    {
        Status = "正在检查更新…";
        try
        {
            if (Latest == null && new FileInfo(_cache) is { Exists:true, Length: <= 1638400 })
                Latest = FirmwarePackage.Verify(File.ReadAllBytes(_cache));
            using var json = JsonDocument.Parse(await _fetch($"https://api.github.com/repos/{Repo}/releases/latest"));
            var release = json.RootElement;
            if (release.GetProperty("draft").GetBoolean() || release.GetProperty("prerelease").GetBoolean())
                throw new InvalidDataException();
            var asset = release.GetProperty("assets").EnumerateArray().First(x=>x.GetProperty("name").GetString()==Asset);
            var url = asset.GetProperty("browser_download_url").GetString();
            var size = asset.GetProperty("size").GetInt32();
            if (size is < 8192 or > 1638400 || size % 4096 != 0 ||
                !url.StartsWith($"https://github.com/{Repo}/releases/download/", StringComparison.Ordinal))
                throw new InvalidDataException();
            bool Matches(byte[] data) => data.Length == size && asset.GetProperty("digest").GetString() ==
                "sha256:" + Convert.ToHexString(SHA256.HashData(data)).ToLowerInvariant();
            if (Latest == null || !Matches(Latest.Bytes))
            {
                Status = "正在下载更新…";
                var data = await _fetch(url);
                if (!Matches(data) || FirmwarePackage.Verify(data) is not { } package)
                {
                    Status = "文件验证失败，请稍后重试";
                    return;
                }
                if (Latest != null && !package.Newer(Latest.Version)) { Status = "已保留原更新包"; return; }
                Latest = package;
                Directory.CreateDirectory(Path.GetDirectoryName(_cache));
                var temp = _cache + "." + Guid.NewGuid().ToString("N");
                try { File.WriteAllBytes(temp, data); File.Move(temp, _cache, true); }
                finally { File.Delete(temp); }
            }
            Status = "已完成检查";
        }
        catch (Exception) { Status = "暂时无法检查更新，请稍后重试"; }
    }
}

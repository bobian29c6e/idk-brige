using System.Security.Cryptography;
using System.Text.Json;
using Xunit;

namespace AIClockBridge.Tests;

public class FirmwareFeedTests
{
    [Fact]
    public async Task InvalidReleaseDoesNotCache()
    {
        var cache = Path.Combine(Path.GetTempPath(),Guid.NewGuid().ToString());
        var feed = new FirmwareFeed(cache, _ => Task.FromResult("{}"u8.ToArray()));
        await feed.Check();
        Assert.Null(feed.Latest);
        Assert.False(File.Exists(cache));
    }

    [Fact]
    public async Task SignedFixture()
    {
        var path = Environment.GetEnvironmentVariable("OTA_TEST_BIN");
        if (path == null) return;
        var data = File.ReadAllBytes(path);
        int downloads = 0;
        var cache = Path.Combine(Path.GetTempPath(),Guid.NewGuid().ToString());
        var feed = new FirmwareFeed(cache, url =>
        {
            if (!url.StartsWith("https://api.github.com/")) { downloads++; return Task.FromResult(data); }
            var asset = new {
                name="otakulink_JC4827W543_v1.bin",size=data.Length,
                digest="sha256:" + Convert.ToHexString(SHA256.HashData(data)).ToLowerInvariant(),
                browser_download_url="https://github.com/bobian29c6e/idk-brige/releases/download/test/image.bin"
            };
            return Task.FromResult(JsonSerializer.SerializeToUtf8Bytes(new {draft=false,prerelease=false,assets=new[]{asset}}));
        });
        try
        {
            await Task.WhenAll(feed.Check(),feed.Check());
            await feed.Check();
            Assert.Equal(1,downloads);
            Assert.Equal("1.0.66+67",feed.Latest.Version);
            Assert.True(feed.Latest.Newer("1.0.65+66"));
            Assert.False(feed.Latest.Newer("1.0.66+67"));
            Assert.False(feed.Latest.Newer("1.0.65+68"));
            data = data.ToArray();
            data[1010] ^= 1;
            await feed.Check();
            Assert.Contains("验证失败",feed.Status);
            Assert.True(File.ReadAllBytes(cache).SequenceEqual(feed.Latest.Bytes));
            var offline = new FirmwareFeed(cache, _=>throw new HttpRequestException());
            await offline.Check();
            Assert.Equal(feed.Latest.Version,offline.Latest.Version);
        }
        finally { File.Delete(cache); }
    }
}

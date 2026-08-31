using System.Text;
using System.Text.Json;
using Xunit;

namespace AIClockBridge;

public class MinimalAsarArchiveTests
{
    [Fact]
    public void ReadsPackedFileByOffset()
    {
        var payload = Encoding.UTF8.GetBytes("official-pet");
        var header = JsonSerializer.SerializeToUtf8Bytes(new
        {
            files = new Dictionary<string, object>
            {
                ["asset.webp"] = new { size = payload.Length, offset = "0" },
            },
        });
        var headerSize = 8 + header.Length;
        var archive = new byte[16 + header.Length + payload.Length];
        BitConverter.GetBytes((uint)headerSize).CopyTo(archive, 4);
        BitConverter.GetBytes((uint)header.Length).CopyTo(archive, 12);
        header.CopyTo(archive, 16);
        payload.CopyTo(archive, 16 + header.Length);

        var asar = new MinimalAsarArchive(archive);

        Assert.Equal(payload, asar.ReadFile("asset.webp"));
    }
}

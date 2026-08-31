using SixLabors.ImageSharp;
using SixLabors.ImageSharp.PixelFormats;
using Xunit;

namespace AIClockBridge;

public class AssetCodecTests
{
    [Fact]
    public void SpritePackageHasFirmwareHeaderAndBigEndianPixels()
    {
        using var frame = new Image<Rgba32>(120, 120, new Rgba32(255, 0, 0));
        frame[1, 0] = new Rgba32(255, 0, 255, 0);
        var data = SpriteFramePackage.Encode(new[] { frame }, 120);

        Assert.Equal("OTKSPR1\0", System.Text.Encoding.ASCII.GetString(data, 0, 8));
        Assert.Equal(new byte[] { 120, 0, 120, 0, 1, 0, 120, 0 }, data[8..16]);
        Assert.Equal(0xF8, data[16]);
        Assert.Equal(0x00, data[17]);
        Assert.Equal(0x00, data[18]);
        Assert.Equal(0x00, data[19]);
    }

    [Fact]
    public void MusicRleEncodesRepeatedAndLiteralPixels()
    {
        var encoded = MusicAssetCodec.EncodeRgb565Rle(new byte[]
        {
            0x12, 0x34, 0x12, 0x34, 0xAB, 0xCD,
        });

        Assert.Equal("OTKRLE1\0", System.Text.Encoding.ASCII.GetString(encoded, 0, 8));
        Assert.Equal(new byte[] { 6, 0, 0, 0 }, encoded[8..12]);
        Assert.Equal(new byte[] { 0x81, 0x12, 0x34, 0x00, 0xAB, 0xCD }, encoded[12..]);
    }
}

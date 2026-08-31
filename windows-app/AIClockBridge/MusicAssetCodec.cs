namespace AIClockBridge;

public static class MusicAssetCodec
{
    static readonly byte[] Magic = { 0x4F, 0x54, 0x4B, 0x52, 0x4C, 0x45, 0x31, 0x00 };

    public static byte[] EncodeRgb565Rle(byte[] rgb565)
    {
        if (rgb565 == null || rgb565.Length % 2 != 0) return Array.Empty<byte>();
        using var output = new MemoryStream(Math.Max(12, rgb565.Length / 3));
        output.Write(Magic);
        var size = BitConverter.GetBytes((uint)rgb565.Length);
        if (!BitConverter.IsLittleEndian) Array.Reverse(size);
        output.Write(size);
        var pixelCount = rgb565.Length / 2;

        int RunLength(int pixel)
        {
            var length = 1;
            while (length < 128 && pixel + length < pixelCount
                && rgb565[(pixel + length) * 2] == rgb565[pixel * 2]
                && rgb565[(pixel + length) * 2 + 1] == rgb565[pixel * 2 + 1]) length++;
            return length;
        }

        var pixel = 0;
        while (pixel < pixelCount)
        {
            var run = RunLength(pixel);
            if (run >= 2)
            {
                output.WriteByte((byte)(0x80 | (run - 1)));
                output.Write(rgb565, pixel * 2, 2);
                pixel += run;
                continue;
            }
            var start = pixel++;
            while (pixel - start < 128 && pixel < pixelCount && RunLength(pixel) < 2) pixel++;
            output.WriteByte((byte)(pixel - start - 1));
            output.Write(rgb565, start * 2, (pixel - start) * 2);
        }
        return output.ToArray();
    }
}

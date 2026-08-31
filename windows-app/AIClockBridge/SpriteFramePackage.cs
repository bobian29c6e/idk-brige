using SixLabors.ImageSharp;
using SixLabors.ImageSharp.Formats.Gif;
using SixLabors.ImageSharp.PixelFormats;
using SixLabors.ImageSharp.Processing;
using ImageSharpColor = SixLabors.ImageSharp.Color;
using ImageSharpImage = SixLabors.ImageSharp.Image;
using ImageSharpSize = SixLabors.ImageSharp.Size;

namespace AIClockBridge;

public static class SpriteFramePackage
{
    public const int Width = 120;
    public const int Height = 120;
    public const int MaxFrames = 8;

    public static byte[] EncodeGif(byte[] gif)
    {
        try
        {
            using var source = ImageSharpImage.Load<Rgba32>(gif);
            var count = Math.Min(source.Frames.Count, MaxFrames);
            if (source.Width != Width || source.Height != Height)
                source.Mutate(context => context.Resize(new ResizeOptions
                {
                    Size = new ImageSharpSize(Width, Height),
                    Mode = ResizeMode.Pad,
                    PadColor = ImageSharpColor.Black,
                }));
            var delay = source.Frames.RootFrame.Metadata.GetGifMetadata().FrameDelay * 10;
            return EncodeFrames(Enumerable.Range(0, count).Select(index => source.Frames[index]).ToList(),
                delay > 0 ? delay : 150);
        }
        catch
        {
            return null;
        }
    }

    public static byte[] Encode(IReadOnlyList<Image<Rgba32>> frames, int delayMs)
    {
        if (frames.Count == 0 || frames.Count > MaxFrames
            || frames.Any(frame => frame.Width != Width || frame.Height != Height)) return null;
        return EncodeFrames(frames.Select(frame => frame.Frames.RootFrame).ToList(), delayMs);
    }

    static byte[] EncodeFrames(IReadOnlyList<ImageFrame<Rgba32>> frames, int delayMs)
    {
        using var output = new MemoryStream(16 + frames.Count * Width * Height * 2);
        output.Write(System.Text.Encoding.ASCII.GetBytes("OTKSPR1\0"));
        WriteUInt16LE(output, Width);
        WriteUInt16LE(output, Height);
        output.WriteByte((byte)frames.Count);
        output.WriteByte(0);
        WriteUInt16LE(output, Math.Clamp(delayMs, 50, 2000));
        foreach (var frame in frames)
        {
            frame.ProcessPixelRows(accessor =>
            {
                for (var y = 0; y < Height; y++)
                {
                    var row = accessor.GetRowSpan(y);
                    for (var x = 0; x < Width; x++)
                    {
                        var pixel = row[x];
                        var red = pixel.R * pixel.A / 255;
                        var green = pixel.G * pixel.A / 255;
                        var blue = pixel.B * pixel.A / 255;
                        var rgb565 = (ushort)(((red & 0xF8) << 8)
                            | ((green & 0xFC) << 3) | (blue >> 3));
                        output.WriteByte((byte)(rgb565 >> 8));
                        output.WriteByte((byte)rgb565);
                    }
                }
            });
        }
        return output.ToArray();
    }

    static void WriteUInt16LE(Stream output, int value)
    {
        output.WriteByte((byte)(value & 0xFF));
        output.WriteByte((byte)((value >> 8) & 0xFF));
    }
}

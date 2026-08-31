using System.Drawing;
using System.Drawing.Drawing2D;
using System.Drawing.Imaging;
using System.Drawing.Text;
using System.Text.Json;
using Windows.Media.Control;
using Windows.Storage.Streams;

namespace AIClockBridge;

// System now-playing bridge for the clock's music page. Uses the public WinRT
// GlobalSystemMediaTransportControlsSessionManager (what SystemMediaTransport
// overlays read), so it sees Spotify, browsers, Groove, etc. If the API is
// unavailable the monitor simply reports idle.
sealed class NowPlayingMonitor
{
    public class MediaSnapshot
    {
        public string Title = "";
        public string Artist = "";
        public string Album = "";
        public bool Playing;
        public double Elapsed;
        public double Duration;
        public int ArtworkRev;
        public DateTime UpdatedAt = DateTime.UtcNow;

        public MediaSnapshot Clone() => (MediaSnapshot)MemberwiseClone();
    }

    readonly object _lock = new();
    System.Threading.Timer _timer;
    GlobalSystemMediaTransportControlsSessionManager _manager;
    MediaSnapshot _snapshot = new();
    byte[] _coverRgb565 = Array.Empty<byte>();
    byte[] _coverJpeg = Array.Empty<byte>();
    int _lastArtworkHash;
    bool _polling;
    // Pre-rendered title/artist strip for the device. The firmware's built-in
    // fonts are ASCII-only, so CJK titles drew as nothing — instead the PC
    // renders the text with real system fonts into a 232x84 RGB565 bitmap
    // that the firmware blits like the cover art. rev bumps on text change.
    byte[] _textRgb565 = Array.Empty<byte>();
    byte[] _textRle = Array.Empty<byte>();
    int _textRev;
    string _lastTextKey;

    public const int TextW = 232;
    public const int TextH = 84;
    // The session manager returns a transient empty payload around track
    // changes or system load spikes. Only accept "nothing playing" after
    // several consecutive empties so real metadata isn't wiped by a single
    // hiccup (the visible bug: title/artist randomly disappearing).
    int _emptyStreak;
    const int EmptyStreakToClear = 3;

    const int CoverW = 128;
    const int CoverH = 128;

    public MediaSnapshot Snapshot
    {
        get { lock (_lock) return CurrentLocked(); }
    }

    public byte[] CoverRgb565
    {
        get { lock (_lock) return _coverRgb565; }
    }

    public byte[] TextRgb565
    {
        get { lock (_lock) return _textRgb565; }
    }

    public byte[] CoverJpeg { get { lock (_lock) return _coverJpeg; } }
    public byte[] TextRle { get { lock (_lock) return _textRle; } }

    public void Start()
    {
        _ = Poll();
        _timer = new System.Threading.Timer(_ => _ = Poll(), null,
            TimeSpan.FromSeconds(1), TimeSpan.FromSeconds(1));
    }

    public byte[] ToJson()
    {
        RenderTextIfNeeded();
        var s = Snapshot;
        int tRev;
        bool hasArtwork;
        lock (_lock)
        {
            tRev = _textRev;
            hasArtwork = _coverRgb565.Length > 0;
        }
        return JsonSerializer.SerializeToUtf8Bytes(new Dictionary<string, object>
        {
            ["title"] = s.Title,
            ["artist"] = s.Artist,
            ["album"] = s.Album,
            ["playing"] = s.Playing,
            ["elapsed"] = (int)Math.Round(s.Elapsed),
            ["duration"] = (int)Math.Round(s.Duration),
            ["progress"] = s.Duration > 0 ? Math.Clamp(s.Elapsed / s.Duration, 0, 1) : 0,
            ["artwork_rev"] = s.ArtworkRev,
            ["has_artwork"] = hasArtwork,
            ["text_rev"] = tRev,
        });
    }

    /// Re-renders the title/artist strip when the strings change. Called on
    /// the /music request path (cheap no-op when nothing changed).
    void RenderTextIfNeeded()
    {
        var s = Snapshot;
        var key = s.Title + "\n" + s.Artist + "\n" + s.Album;
        lock (_lock)
        {
            if (key == _lastTextKey) return;
        }
        var rendered = RenderTextStrip(
            title: s.Title.Length == 0 ? "No Music" : s.Title,
            titleColor: s.Title.Length == 0 ? Color.Gray : Color.White,
            artist: s.Artist,
            album: s.Album);
        lock (_lock)
        {
            if (key != _lastTextKey) // re-check under lock (poll may race)
            {
                _lastTextKey = key;
                _textRgb565 = rendered ?? Array.Empty<byte>();
                _textRle = rendered == null ? Array.Empty<byte>()
                    : MusicAssetCodec.EncodeRgb565Rle(rendered);
                _textRev++;
            }
        }
    }

    /// 232x84 strip: two title lines, artist and album, pre-rendered with a
    /// Windows CJK font so the ESP never has to render Japanese glyphs.
    static byte[] RenderTextStrip(string title, Color titleColor, string artist, string album)
    {
        try
        {
            using var bmp = new Bitmap(TextW, TextH,
                System.Drawing.Imaging.PixelFormat.Format32bppArgb);
            using (var g = Graphics.FromImage(bmp))
            {
                g.Clear(Color.Black);
                g.TextRenderingHint = TextRenderingHint.AntiAliasGridFit;
                using var fmt = new StringFormat
                {
                    Alignment = StringAlignment.Near,
                    LineAlignment = StringAlignment.Near,
                    Trimming = StringTrimming.EllipsisCharacter,
                };
                using var titleFont = new Font("Microsoft YaHei UI", 17, FontStyle.Bold,
                                               GraphicsUnit.Pixel);
                using var artistFont = new Font("Microsoft YaHei UI", 13, FontStyle.Regular,
                                                GraphicsUnit.Pixel);
                using var albumFont = new Font("Microsoft YaHei UI", 11, FontStyle.Regular,
                                               GraphicsUnit.Pixel);
                using var titleBrush = new SolidBrush(titleColor);
                using var artistBrush = new SolidBrush(Color.FromArgb(184, 184, 184));
                using var albumBrush = new SolidBrush(Color.FromArgb(107, 107, 107));
                g.DrawString(title, titleFont, titleBrush,
                             new RectangleF(2, 0, TextW - 4, 44), fmt);
                g.DrawString(artist, artistFont, artistBrush,
                             new RectangleF(2, 48, TextW - 4, 18), fmt);
                g.DrawString(album, albumFont, albumBrush,
                             new RectangleF(2, 68, TextW - 4, 15), fmt);
            }
            return Rgb565.Encode(bmp);
        }
        catch
        {
            return null;
        }
    }

    async Task Poll()
    {
        lock (_lock)
        {
            if (_polling) return;
            _polling = true;
        }
        try
        {
            _manager ??= await GlobalSystemMediaTransportControlsSessionManager.RequestAsync();
            var session = _manager?.GetCurrentSession();
            if (session == null)
            {
                Apply(new MediaSnapshot(), null);
                return;
            }

            var props = await session.TryGetMediaPropertiesAsync();
            var timeline = session.GetTimelineProperties();
            var playback = session.GetPlaybackInfo();

            var playing = playback?.PlaybackStatus
                == GlobalSystemMediaTransportControlsSessionPlaybackStatus.Playing;
            var elapsed = timeline.Position.TotalSeconds;
            var duration = (timeline.EndTime - timeline.StartTime).TotalSeconds;
            // Position is a snapshot from LastUpdatedTime; extrapolate while playing
            if (playing && timeline.LastUpdatedTime.Year > 2000)
                elapsed += (DateTimeOffset.UtcNow - timeline.LastUpdatedTime).TotalSeconds;
            elapsed = duration > 0 ? Math.Clamp(elapsed, 0, duration) : Math.Max(0, elapsed);

            var next = new MediaSnapshot
            {
                Title = props?.Title?.Trim() ?? "",
                Artist = props?.Artist?.Trim() ?? "",
                Album = props?.AlbumTitle?.Trim() ?? "",
                Elapsed = elapsed,
                Duration = Math.Max(0, duration),
                UpdatedAt = DateTime.UtcNow,
            };
            next.Playing = playing && next.Title.Length > 0;

            byte[] artworkData = null;
            if (props?.Thumbnail != null)
            {
                try
                {
                    artworkData = await ReadStream(props.Thumbnail);
                }
                catch
                {
                    // some apps hand out broken thumbnail streams
                }
            }
            Apply(next, artworkData);
        }
        catch
        {
            // WinRT unavailable (e.g. very old Windows 10): keep reporting idle
        }
        finally
        {
            lock (_lock) _polling = false;
        }
    }

    static async Task<byte[]> ReadStream(IRandomAccessStreamReference reference)
    {
        using var stream = await reference.OpenReadAsync();
        var size = (int)stream.Size;
        if (size <= 0 || size > 10_000_000) return null;
        var reader = new DataReader(stream.GetInputStreamAt(0));
        await reader.LoadAsync((uint)size);
        var bytes = new byte[size];
        reader.ReadBytes(bytes);
        return bytes;
    }

    void Apply(MediaSnapshot next, byte[] artworkData)
    {
        if (ShouldIgnoreAsTransientEmpty(next)) return;

        var artworkHash = ArtworkHash(artworkData);
        bool artworkChanged;
        lock (_lock) artworkChanged = ArtworkChange.ShouldDecode(artworkHash, _lastArtworkHash);
        var cover = artworkChanged ? MakeCoverRgb565(artworkData, CoverW, CoverH) : null;
        var coverJpeg = artworkChanged ? MakeCoverJpeg(artworkData, CoverW, CoverH) : null;

        lock (_lock)
        {
            next.ArtworkRev = _snapshot.ArtworkRev;
            if (artworkChanged && cover != null)
            {
                _coverRgb565 = cover;
                _coverJpeg = coverJpeg ?? Array.Empty<byte>();
                _lastArtworkHash = artworkHash;
                next.ArtworkRev++;
            }
            else if (artworkHash == 0 && _lastArtworkHash != 0)
            {
                _coverRgb565 = Array.Empty<byte>();
                _coverJpeg = Array.Empty<byte>();
                _lastArtworkHash = 0;
                next.ArtworkRev++;
            }
            _snapshot = next;
        }
    }

    static int ArtworkHash(byte[] data)
    {
        if (data == null || data.Length == 0) return 0;
        var hash = new HashCode();
        hash.AddBytes(data);
        var h = hash.ToHashCode();
        return h == 0 ? 1 : h;
    }

    /// True (and swallows the update) when the payload shouldn't replace
    /// what we're showing yet:
    ///  - empty payload (hiccup around track changes): ignored for up to
    ///    3 polls (~6s) while we hold metadata
    ///  - "low quality" payload — title only, no artist/album/duration —
    ///    which is what a web page's media element reports when it briefly
    ///    grabs the system Now Playing slot: ignored for up to 5 polls
    ///    (~10s) while we hold a real song. If it persists longer, it *is*
    ///    what's playing, so it shows through.
    /// Any full-quality payload resets the streak and always applies.
    bool ShouldIgnoreAsTransientEmpty(MediaSnapshot next)
    {
        var isEmpty = next.Title.Length == 0 && next.Artist.Length == 0 && next.Duration <= 0;
        var isGood = next.Title.Length > 0
            && (next.Artist.Length > 0 || next.Album.Length > 0 || next.Duration > 0);
        lock (_lock)
        {
            if (isGood)
            {
                _emptyStreak = 0;
                return false;
            }
            _emptyStreak++;
            var holdingRealSong = _snapshot.Title.Length > 0 && _snapshot.Artist.Length > 0;
            if (isEmpty)
                return _snapshot.Title.Length > 0 && _emptyStreak < EmptyStreakToClear;
            return holdingRealSong && _emptyStreak < 5; // low-quality (web page) source
        }
    }

    MediaSnapshot CurrentLocked()
    {
        var s = _snapshot.Clone();
        if (s.Playing && s.Duration > 0)
        {
            s.Elapsed = Math.Clamp(
                s.Elapsed + (DateTime.UtcNow - s.UpdatedAt).TotalSeconds, 0, s.Duration);
        }
        return s;
    }

    /// Decode artwork bytes, aspect-fill onto a black 128x128, RGB565-encode.
    static byte[] MakeCoverRgb565(byte[] data, int w, int h)
    {
        try
        {
            using var bmp = MakeCoverBitmap(data, w, h);
            return Rgb565.Encode(bmp);
        }
        catch
        {
            return null;
        }
    }

    static byte[] MakeCoverJpeg(byte[] data, int w, int h)
    {
        try
        {
            using var bmp = MakeCoverBitmap(data, w, h);
            using var output = new MemoryStream();
            var codec = ImageCodecInfo.GetImageEncoders()
                .First(encoder => encoder.FormatID == ImageFormat.Jpeg.Guid);
            using var parameters = new EncoderParameters(1);
            parameters.Param[0] = new EncoderParameter(Encoder.Quality, 72L);
            bmp.Save(output, codec, parameters);
            return output.ToArray();
        }
        catch { return null; }
    }

    static Bitmap MakeCoverBitmap(byte[] data, int w, int h)
    {
        using var stream = new MemoryStream(data);
        using var source = Image.FromStream(stream);
        var bitmap = new Bitmap(w, h, PixelFormat.Format32bppArgb);
        using var graphics = Graphics.FromImage(bitmap);
        graphics.Clear(Color.Black);
        graphics.InterpolationMode = InterpolationMode.HighQualityBicubic;
        var scale = Math.Max((float)w / source.Width, (float)h / source.Height);
        var drawWidth = source.Width * scale;
        var drawHeight = source.Height * scale;
        graphics.DrawImage(source, (w - drawWidth) / 2, (h - drawHeight) / 2, drawWidth, drawHeight);
        return bitmap;
    }
}

using System.Drawing;
using System.Drawing.Drawing2D;
using System.Drawing.Imaging;
using System.Drawing.Text;

namespace AIClockBridge;

sealed class MirrorAgentState
{
    public string Status = "offline";
    public double? Pct;
    public int Tokens;
    public bool NeedsInput;
}

sealed class SpriteCacheEntry
{
    public int Revision;
    public bool Custom;
    public List<Bitmap> Frames = new();
}

sealed class MirrorControl : Control
{
    const int LogicalWidth = 480;
    const int LogicalHeight = 272;
    const int NetColumns = 120;
    static readonly Color ClaudeAccent = Color.FromArgb(230, 155, 108);
    static readonly Color CodexAccent = Color.FromArgb(105, 214, 165);

    public string Mode = "dual";
    public bool DeviceOnline;
    public bool Stale = true;
    public bool FlashOn;
    public MirrorAgentState Claude = new();
    public MirrorAgentState Codex = new();
    public List<Bitmap> ClaudeFrames = new();
    public List<Bitmap> CodexFrames = new();
    public int ClaudeFrameIndex;
    public int CodexFrameIndex;

    public int NetCPU = -1;
    public int NetMem = -1;
    public string NetHeaderDL = "0 B/s";
    public string NetHeaderUL = "0 B/s";
    double[] _netRx = new double[NetColumns];
    double[] _netTx = new double[NetColumns];

    public string MusicTitle = "";
    public string MusicArtist = "";
    public double MusicElapsed;
    public double MusicDuration;
    public bool MusicPlaying;
    public Bitmap MusicCover;

    public MirrorControl()
    {
        DoubleBuffered = true;
        SetStyle(ControlStyles.AllPaintingInWmPaint | ControlStyles.UserPaint
            | ControlStyles.OptimizedDoubleBuffer | ControlStyles.ResizeRedraw, true);
    }

    public static Image LoadAsset(string suffix)
    {
        var assembly = typeof(MirrorControl).Assembly;
        var name = assembly.GetManifestResourceNames()
            .FirstOrDefault(candidate => candidate.EndsWith(suffix, StringComparison.OrdinalIgnoreCase));
        if (name == null) return new Bitmap(1, 1);
        using var stream = assembly.GetManifestResourceStream(name);
        using var source = Image.FromStream(stream!);
        return new Bitmap(source);
    }

    public void ResetNetSweep()
    {
        _netRx = new double[NetColumns];
        _netTx = new double[NetColumns];
    }

    public void PushNetSample(double rx, double tx)
    {
        Array.Copy(_netRx, 1, _netRx, 0, NetColumns - 1);
        Array.Copy(_netTx, 1, _netTx, 0, NetColumns - 1);
        _netRx[^1] = rx;
        _netTx[^1] = tx;
        Invalidate();
    }

    public static string SpeedText(double bytesPerSecond)
    {
        if (bytesPerSecond >= 1_000_000) return $"{bytesPerSecond / 1_000_000:F1} MB/s";
        if (bytesPerSecond >= 1_000) return $"{bytesPerSecond / 1_000:F0} KB/s";
        return $"{bytesPerSecond:F0} B/s";
    }

    protected override void OnPaint(PaintEventArgs e)
    {
        var g = e.Graphics;
        g.SmoothingMode = SmoothingMode.AntiAlias;
        g.TextRenderingHint = TextRenderingHint.AntiAliasGridFit;
        g.ScaleTransform(Width / (float)LogicalWidth, Height / (float)LogicalHeight);
        g.Clear(Color.FromArgb(9, 12, 15));

        switch (Mode)
        {
            case "claude": DrawAgent(g, true); break;
            case "codex": DrawAgent(g, false); break;
            case "net": DrawNet(g); break;
            case "music": DrawMusic(g); break;
            default: DrawDual(g); break;
        }

        if (Stale || FlashOn)
        {
            using var pen = new Pen(Color.FromArgb(255, 69, 58), 5);
            g.DrawRectangle(pen, 2.5f, 2.5f, 475, 267);
        }
        if (!DeviceOnline)
            DrawText(g, "设备离线", new RectangleF(0, 6, 480, 24), 14,
                Color.FromArgb(255, 69, 58), StringAlignment.Center, FontStyle.Bold);
    }

    void DrawDual(Graphics g)
    {
        DrawText(g, "CLAUDE", new RectangleF(18, 10, 204, 28), 20, ClaudeAccent, style: FontStyle.Bold);
        DrawText(g, "CODEX", new RectangleF(258, 10, 204, 28), 20, CodexAccent, style: FontStyle.Bold);
        DrawSprite(g, ClaudeFrames, ClaudeFrameIndex, new Rectangle(64, 43, 120, 120));
        DrawSprite(g, CodexFrames, CodexFrameIndex, new Rectangle(300, 43, 120, 120));
        DrawAgentStatus(g, Claude, 20, 169, 200);
        DrawAgentStatus(g, Codex, 260, 169, 200);
        DrawQuota(g, Claude.Pct, 30, 201, 180, ClaudeAccent);
        DrawQuota(g, Codex.Pct, 270, 201, 180, CodexAccent);
        DrawText(g, "WEEK", new RectangleF(30, 218, 180, 20), 14, Color.FromArgb(127, 138, 152));
        DrawText(g, "WEEK", new RectangleF(270, 218, 180, 20), 14, Color.FromArgb(127, 138, 152));
    }

    void DrawAgent(Graphics g, bool isClaude)
    {
        var agent = isClaude ? Claude : Codex;
        var accent = isClaude ? ClaudeAccent : CodexAccent;
        var frames = isClaude ? ClaudeFrames : CodexFrames;
        var frameIndex = isClaude ? ClaudeFrameIndex : CodexFrameIndex;
        DrawText(g, isClaude ? "CLAUDE" : "CODEX", new RectangleF(245, 24, 210, 38),
            28, accent, style: FontStyle.Bold);
        DrawSprite(g, frames, frameIndex, new Rectangle(42, 56, 150, 150));
        DrawAgentStatus(g, agent, 245, 72, 210, 20);
        DrawQuota(g, agent.Pct, 260, 155, 180, accent);
        DrawText(g, "TODAY / WEEK",
            new RectangleF(245, 185, 210, 22), 14, Color.FromArgb(142, 153, 167));
    }

    static void DrawAgentStatus(Graphics g, MirrorAgentState agent, float x, float y,
                                float width, float fontSize = 14)
    {
        var color = agent.NeedsInput ? Color.FromArgb(255, 69, 58) : Color.FromArgb(245, 247, 250);
        var quota = agent.Pct.HasValue ? $"{(int)agent.Pct.Value}%" : "未知";
        DrawText(g, $"{agent.Status}  |  {quota}  |  {agent.Tokens} tokens",
            new RectangleF(x, y, width, fontSize + 8), fontSize, color);
    }

    static void DrawQuota(Graphics g, double? pct, float x, float y, float width, Color color)
    {
        using var background = new SolidBrush(Color.FromArgb(48, 56, 66));
        g.FillRectangle(background, x, y, width, 8);
        if (!pct.HasValue) return;
        using var brush = new SolidBrush(color);
        g.FillRectangle(brush, x, y, width * (float)Math.Clamp(pct.Value / 100, 0, 1), 8);
    }

    static void DrawSprite(Graphics g, List<Bitmap> frames, int index, Rectangle rect)
    {
        if (frames.Count == 0) return;
        var state = g.Save();
        g.InterpolationMode = InterpolationMode.NearestNeighbor;
        g.PixelOffsetMode = PixelOffsetMode.Half;
        g.DrawImage(frames[Math.Min(index, frames.Count - 1)], rect);
        g.Restore(state);
    }

    void DrawNet(Graphics g)
    {
        var green = Color.FromArgb(105, 214, 165);
        var yellow = Color.FromArgb(255, 209, 102);
        DrawText(g, "DOWNLOAD", new RectangleF(12, 8, 180, 20), 14, Color.FromArgb(127, 138, 152));
        DrawText(g, "UPLOAD", new RectangleF(288, 8, 180, 20), 14, Color.FromArgb(127, 138, 152));
        DrawText(g, NetHeaderDL, new RectangleF(12, 25, 210, 36), 28, green, style: FontStyle.Bold);
        DrawText(g, NetHeaderUL, new RectangleF(258, 25, 210, 36), 28, yellow, style: FontStyle.Bold);
        var chart = new RectangleF(0, 68, 480, 168);
        using (var background = new SolidBrush(Color.FromArgb(16, 21, 28)))
            g.FillRectangle(background, chart);
        using (var grid = new Pen(Color.FromArgb(40, 49, 59)))
            for (var row = 1; row <= 3; row++)
            {
                var y = chart.Top + chart.Height * row / 4;
                g.DrawLine(grid, chart.Left, y, chart.Right, y);
            }
        var peak = Math.Max(10_240, Math.Max(_netRx.Max(), _netTx.Max()));
        DrawSeries(g, _netRx, chart, peak, green);
        DrawSeries(g, _netTx, chart, peak, yellow);
        var cpu = NetCPU >= 0 ? $"{NetCPU}%" : "--";
        var mem = NetMem >= 0 ? $"{NetMem}%" : "--";
        DrawText(g, $"CPU {cpu}   MEM {mem}", new RectangleF(0, 244, 480, 20),
            14, Color.FromArgb(170, 181, 194), StringAlignment.Center);
    }

    static void DrawSeries(Graphics g, double[] values, RectangleF chart, double peak, Color color)
    {
        var points = values.Select((value, index) => new PointF(
            chart.Left + index * chart.Width / Math.Max(1, values.Length - 1),
            chart.Bottom - (float)Math.Clamp(value / peak, 0, 1) * chart.Height)).ToArray();
        using var pen = new Pen(color, 2);
        if (points.Length > 1) g.DrawLines(pen, points);
    }

    void DrawMusic(Graphics g)
    {
        var coverRect = new Rectangle(28, 32, 176, 176);
        if (MusicCover != null) DrawSprite(g, new List<Bitmap> { MusicCover }, 0, coverRect);
        else
        {
            using var background = new SolidBrush(Color.FromArgb(41, 49, 59));
            g.FillRectangle(background, coverRect);
            DrawText(g, "MUSIC", new RectangleF(28, 104, 176, 28), 20,
                Color.FromArgb(127, 138, 152), StringAlignment.Center, FontStyle.Bold);
        }
        DrawText(g, MusicTitle.Length > 0 ? MusicTitle : "No music", new RectangleF(228, 72, 228, 28),
            20, Color.FromArgb(245, 247, 250), style: FontStyle.Bold);
        DrawText(g, MusicArtist, new RectangleF(228, 108, 228, 22), 14, Color.FromArgb(170, 181, 194));
        var fraction = MusicDuration > 0 ? Math.Clamp(MusicElapsed / MusicDuration, 0, 1) : 0;
        DrawQuota(g, fraction * 100, 240, 165, 204,
            MusicPlaying ? Color.FromArgb(105, 214, 165) : Color.Gray);
        DrawText(g, "Manual music page", new RectangleF(228, 196, 228, 22), 14,
            Color.FromArgb(104, 116, 130));
    }

    static void DrawText(Graphics g, string text, RectangleF rect, float size, Color color,
                         StringAlignment alignment = StringAlignment.Near,
                         FontStyle style = FontStyle.Regular)
    {
        using var font = new Font("Microsoft YaHei UI", size, style, GraphicsUnit.Pixel);
        using var brush = new SolidBrush(color);
        using var format = new StringFormat
        {
            Alignment = alignment,
            LineAlignment = StringAlignment.Near,
            Trimming = StringTrimming.EllipsisCharacter,
            FormatFlags = StringFormatFlags.NoWrap,
        };
        g.DrawString(text, font, brush, rect, format);
    }
}

sealed class MirrorForm : Form
{
    static readonly string[] Modes = { "claude", "codex", "dual", "net", "music" };
    static readonly string[] ModeLabels = { "Claude", "Codex", "双角色", "网速", "音乐" };
    readonly StatusService _service;
    readonly NetSpeedMonitor _netMonitor;
    readonly NowPlayingMonitor _nowPlaying;
    readonly MirrorControl _mirror = new();
    readonly RadioButton[] _modeButtons;
    readonly Label _statusLabel = new();
    readonly TrackBar _brightness = new() { Minimum = 0, Maximum = 100, TickStyle = TickStyle.None };
    readonly Label _brightnessValue = new();
    readonly System.Windows.Forms.Timer _pollTimer = new() { Interval = 1000 };
    readonly System.Windows.Forms.Timer _animTimer = new() { Interval = 250 };
    readonly System.Windows.Forms.Timer _sweepTimer = new()
    {
        Interval = (int)(NetSpeedMonitor.SampleInterval * 1000),
    };
    readonly Dictionary<string, SpriteCacheEntry> _spriteCache = new();
    readonly HashSet<string> _fetchingSlots = new();
    DeviceInfo _lastInfo;
    int? _pendingBrightness;
    DateTime _lastBrightnessSentAt = DateTime.MinValue;
    bool _applyingMode;
    int _flashCounter;

    public MirrorForm(StatusService service, NetSpeedMonitor netMonitor, NowPlayingMonitor nowPlaying)
    {
        _service = service;
        _netMonitor = netMonitor;
        _nowPlaying = nowPlaying;
        FormBorderStyle = FormBorderStyle.None;
        StartPosition = FormStartPosition.Manual;
        ShowInTaskbar = false;
        TopMost = true;
        BackColor = SystemColors.Control;
        Padding = new Padding(1);
        ClientSize = new Size(Px(520), Px(390));

        _mirror.SetBounds(Px(20), Px(12), Px(480), Px(272));
        Controls.Add(_mirror);
        _modeButtons = new RadioButton[Modes.Length];
        var segmentWidth = Px(480) / Modes.Length;
        for (var i = 0; i < Modes.Length; i++)
        {
            var button = new RadioButton
            {
                Appearance = Appearance.Button,
                Text = ModeLabels[i],
                TextAlign = ContentAlignment.MiddleCenter,
                Tag = Modes[i],
                AutoSize = false,
            };
            button.SetBounds(Px(20) + i * segmentWidth, Px(294), segmentWidth, Px(28));
            button.CheckedChanged += ModeChanged;
            _modeButtons[i] = button;
            Controls.Add(button);
        }

        var sun = new Label { Text = "☀", TextAlign = ContentAlignment.MiddleCenter,
                              ForeColor = SystemColors.GrayText };
        sun.SetBounds(Px(20), Px(328), Px(24), Px(26));
        Controls.Add(sun);
        _brightness.SetBounds(Px(48), Px(328), Px(392), Px(26));
        _brightness.Scroll += (_, _) => OnBrightnessInput(false);
        _brightness.MouseUp += (_, _) => OnBrightnessInput(true);
        Controls.Add(_brightness);
        _brightnessValue.SetBounds(Px(444), Px(328), Px(56), Px(26));
        _brightnessValue.TextAlign = ContentAlignment.MiddleRight;
        _brightnessValue.ForeColor = SystemColors.GrayText;
        _brightnessValue.Text = "100%";
        Controls.Add(_brightnessValue);
        _statusLabel.SetBounds(Px(20), Px(358), Px(480), Px(24));
        _statusLabel.TextAlign = ContentAlignment.MiddleCenter;
        _statusLabel.ForeColor = SystemColors.GrayText;
        _statusLabel.Text = "连接设备中…";
        _statusLabel.AutoEllipsis = true;
        Controls.Add(_statusLabel);

        _pollTimer.Tick += async (_, _) => await Tick();
        _animTimer.Tick += (_, _) => Animate();
        _sweepTimer.Tick += (_, _) => Sweep();
        Deactivate += (_, _) => HidePopup();
    }

    float ScaleF() => DeviceDpi / 96f;
    int Px(int logical) => (int)Math.Round(logical * ScaleF());

    public void Toggle()
    {
        if (Visible) { HidePopup(); return; }
        var area = Screen.FromPoint(Cursor.Position).WorkingArea;
        var x = Math.Min(Math.Max(Cursor.Position.X - Width / 2, area.Left + 8), area.Right - Width - 8);
        Location = new Point(x, area.Bottom - Height - 8);
        Show();
        Activate();
        _pollTimer.Start();
        _animTimer.Start();
        _sweepTimer.Start();
        _ = Tick();
    }

    void HidePopup()
    {
        Hide();
        _pollTimer.Stop();
        _animTimer.Stop();
        _sweepTimer.Stop();
    }

    protected override void OnFormClosing(FormClosingEventArgs e)
    {
        if (e.CloseReason == CloseReason.UserClosing) { e.Cancel = true; HidePopup(); }
        base.OnFormClosing(e);
    }

    void OnBrightnessInput(bool final)
    {
        var level = _brightness.Value;
        _brightnessValue.Text = $"{level}%";
        _pendingBrightness = level;
        if (!final && (DateTime.Now - _lastBrightnessSentAt).TotalMilliseconds < 250) return;
        _pendingBrightness = null;
        _lastBrightnessSentAt = DateTime.Now;
        _ = DeviceClient.SetBrightness(level);
    }

    async Task Tick()
    {
        DeviceInfo info;
        try { info = await DeviceClient.FetchInfo(); }
        catch
        {
            if (!Visible) return;
            _mirror.DeviceOnline = false;
            _mirror.Stale = true;
            _mirror.Invalidate();
            _statusLabel.Text = DeviceClient.Host.Length == 0
                ? "未设置设备地址（右键托盘 → 设置设备地址）" : $"无法连接 {DeviceClient.Host}";
            return;
        }
        if (!Visible) return;
        _lastInfo = info;
        _mirror.DeviceOnline = true;
        _mirror.Stale = info.LastUpdateS < 0 || info.LastUpdateS > 10;
        ApplyScene(info);
        EnsureSprites(info);
        SyncBrightness(info);
        var modeIndex = Math.Max(0, Array.IndexOf(Modes, info.Mode));
        _applyingMode = true;
        _modeButtons[modeIndex].Checked = true;
        _applyingMode = false;
        _statusLabel.Text = $"{info.Ip} · {info.Mode} · 数据 {info.Bridge}";
    }

    void SyncBrightness(DeviceInfo info)
    {
        if (_pendingBrightness != null || (DateTime.Now - _lastBrightnessSentAt).TotalSeconds < 2) return;
        var level = Math.Clamp(info.Brightness, 0, 100);
        _brightness.Value = level;
        _brightnessValue.Text = $"{level}%";
    }

    void ApplyScene(DeviceInfo info)
    {
        var enteredNet = info.Effective == "net" && _mirror.Mode != "net";
        _mirror.Mode = info.Effective;
        if (enteredNet) _mirror.ResetNetSweep();
        var snapshot = _service.Snapshot();
        _mirror.Claude = new MirrorAgentState
        {
            Status = snapshot.Claude.Status,
            Pct = snapshot.Claude.SevenDayPct,
            Tokens = snapshot.Claude.TokensToday,
            NeedsInput = snapshot.Claude.NeedsInput,
        };
        _mirror.Codex = new MirrorAgentState
        {
            Status = snapshot.Codex.Status,
            Pct = snapshot.Codex.WeeklyPct,
            Tokens = snapshot.Codex.TokensToday,
            NeedsInput = snapshot.Codex.NeedsInput,
        };
        if (info.Effective == "music")
        {
            var playing = _nowPlaying.Snapshot;
            _mirror.MusicTitle = playing.Title;
            _mirror.MusicArtist = playing.Artist;
            _mirror.MusicElapsed = playing.Elapsed;
            _mirror.MusicDuration = playing.Duration;
            _mirror.MusicPlaying = playing.Playing;
            _mirror.MusicCover?.Dispose();
            var cover = _nowPlaying.CoverRgb565;
            _mirror.MusicCover = cover.Length > 0 ? Rgb565.Decode(cover, 0, 128, 128) : null;
        }
        _mirror.Invalidate();
    }

    void EnsureSprites(DeviceInfo info)
    {
        string[] slots = info.Effective == "dual" ? new[] { "claude", "codex" }
            : info.Effective is "claude" or "codex" ? new[] { info.Effective } : Array.Empty<string>();
        foreach (var slot in slots)
        {
            var custom = slot == "claude" ? info.ClaudeCustomSprite : info.CodexCustomSprite;
            if (_spriteCache.TryGetValue(slot, out var cached)
                && cached.Revision == info.SpriteRev && cached.Custom == custom)
            {
                ApplySprite(slot, cached.Frames);
                continue;
            }
            if (_fetchingSlots.Add(slot)) _ = LoadSprite(slot, info.SpriteRev, custom);
        }
    }

    async Task LoadSprite(string slot, int revision, bool custom)
    {
        try
        {
            var data = custom ? await DeviceClient.FetchSpriteGif(slot)
                : LoadEmbeddedBytes($"{slot}-default.gif");
            var frames = DecodeGif(data);
            if (frames.Count == 0) return;
            if (_spriteCache.TryGetValue(slot, out var old))
                foreach (var frame in old.Frames) frame.Dispose();
            var entry = new SpriteCacheEntry { Revision = revision, Custom = custom, Frames = frames };
            _spriteCache[slot] = entry;
            ApplySprite(slot, frames);
        }
        catch { }
        finally { _fetchingSlots.Remove(slot); }
    }

    void ApplySprite(string slot, List<Bitmap> frames)
    {
        if (slot == "claude") _mirror.ClaudeFrames = frames;
        else _mirror.CodexFrames = frames;
        _mirror.Invalidate();
    }

    static byte[] LoadEmbeddedBytes(string suffix)
    {
        var assembly = typeof(MirrorForm).Assembly;
        var name = assembly.GetManifestResourceNames()
            .FirstOrDefault(candidate => candidate.EndsWith(suffix, StringComparison.OrdinalIgnoreCase));
        if (name == null) return Array.Empty<byte>();
        using var stream = assembly.GetManifestResourceStream(name);
        using var output = new MemoryStream();
        stream?.CopyTo(output);
        return output.ToArray();
    }

    static List<Bitmap> DecodeGif(byte[] data)
    {
        var frames = new List<Bitmap>();
        if (data.Length == 0) return frames;
        using var stream = new MemoryStream(data);
        using var image = Image.FromStream(stream);
        var dimension = new FrameDimension(image.FrameDimensionsList[0]);
        for (var index = 0; index < image.GetFrameCount(dimension); index++)
        {
            image.SelectActiveFrame(dimension, index);
            frames.Add(new Bitmap(image));
        }
        return frames;
    }

    void Sweep()
    {
        if (_mirror.Mode != "net" || !Visible) return;
        var current = _netMonitor.Current;
        var smooth = _netMonitor.CurrentSmoothed;
        _mirror.NetHeaderDL = MirrorControl.SpeedText(smooth.Rx);
        _mirror.NetHeaderUL = MirrorControl.SpeedText(smooth.Tx);
        var (cpu, mem) = SystemStatsMonitor.Snapshot();
        _mirror.NetCPU = cpu;
        _mirror.NetMem = mem;
        _mirror.PushNetSample(current.Rx, current.Tx);
    }

    void Animate()
    {
        if (_lastInfo == null) return;
        var needsInput = _lastInfo.Effective == "claude" ? _mirror.Claude.NeedsInput
            : _lastInfo.Effective == "codex" ? _mirror.Codex.NeedsInput
            : _lastInfo.Effective == "dual" && (_mirror.Claude.NeedsInput || _mirror.Codex.NeedsInput);
        if (needsInput)
        {
            if (++_flashCounter >= 2) { _flashCounter = 0; _mirror.FlashOn = !_mirror.FlashOn; }
        }
        else _mirror.FlashOn = false;
        _mirror.ClaudeFrameIndex = _mirror.Claude.Status == "working" && _mirror.ClaudeFrames.Count > 0
            ? (_mirror.ClaudeFrameIndex + 1) % _mirror.ClaudeFrames.Count : 0;
        _mirror.CodexFrameIndex = _mirror.Codex.Status == "working" && _mirror.CodexFrames.Count > 0
            ? (_mirror.CodexFrameIndex + 1) % _mirror.CodexFrames.Count : 0;
        _mirror.Invalidate();
    }

    async void ModeChanged(object sender, EventArgs e)
    {
        if (_applyingMode || sender is not RadioButton { Checked: true, Tag: string mode }) return;
        try { await DeviceClient.SetDisplayMode(mode); } catch { }
        await Tick();
    }
}

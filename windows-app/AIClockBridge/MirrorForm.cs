using System.Drawing;
using System.Drawing.Drawing2D;
using System.Drawing.Imaging;
using System.Drawing.Text;

namespace AIClockBridge;

sealed class MirrorAgentState
{
    public string Status = "offline";
    public double? PrimaryPct;
    public int? PrimaryResetMin;
    public double? WeeklyPct;
    public int? WeeklyResetMin;
    public int Tokens;
    public bool NeedsInput;
}

sealed class SpriteCacheEntry
{
    public int Revision;
    public bool Custom;
    public string State = "";
    public List<Bitmap> Frames = new();
}

sealed class MirrorControl : Control
{
    const int LogicalWidth = 480;
    const int LogicalHeight = 272;
    const int NetColumns = 120;
    static readonly Color CodexAccent = Color.FromArgb(105, 214, 165);

    public string Mode = "codex";
    public bool DeviceOnline;
    public bool Stale = true;
    public bool FlashOn;
    public MirrorAgentState Codex = new();
    public List<Bitmap> CodexFrames = new();
    public int CodexFrameIndex;

    public int NetCPU = -1;
    public int NetMem = -1;
    public string NetHeaderDL = "0 B/s";
    public string NetHeaderUL = "0 B/s";
    double[] _netRx = new double[NetColumns];
    double[] _netTx = new double[NetColumns];

    public string MusicTitle = "";
    public string MusicArtist = "";
    public string MusicAlbum = "";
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

    public void SetNetHistory(IEnumerable<NetSpeedMonitor.Sample> history)
    {
        var samples = NetSpeedMonitor.Downsample(history.ToArray(), NetColumns);
        _netRx = new double[NetColumns];
        _netTx = new double[NetColumns];
        var offset = NetColumns - samples.Length;
        for (var index = 0; index < samples.Length; index++)
        {
            _netRx[offset + index] = samples[index].Rx;
            _netTx[offset + index] = samples[index].Tx;
        }
        Invalidate();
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
        g.Clear(Color.Black);

        switch (Mode)
        {
            case "codex": DrawAgent(g); break;
            case "net": DrawNet(g); break;
            case "music": DrawMusic(g); break;
            default: DrawAgent(g); break;
        }

        if (!DeviceOnline)
            DrawText(g, "设备离线", new RectangleF(0, 6, 480, 24), 14,
                Color.FromArgb(255, 69, 58), StringAlignment.Center, FontStyle.Bold);
    }

    void DrawAgent(Graphics g)
    {
        DrawText(g, "CODEX", new RectangleF(245, 24, 210, 38),
            28, CodexAccent, style: FontStyle.Bold);
        DrawSprite(g, CodexFrames, CodexFrameIndex, new Rectangle(42, 56, 150, 150));
        DrawAgentStatus(g, Codex, 245, 72, 210, 20);
        if (Codex.PrimaryPct.HasValue)
        {
            DrawQuotaRow(g, "5H", Codex.PrimaryPct, Codex.PrimaryResetMin, 245, 98, 210, CodexAccent);
            DrawQuotaRow(g, "WEEK", Codex.WeeklyPct, Codex.WeeklyResetMin, 245, 157, 210, CodexAccent);
        }
        else
        {
            DrawQuotaRow(g, "WEEK", Codex.WeeklyPct, Codex.WeeklyResetMin, 245, 108, 210, CodexAccent, true);
        }
        DrawText(g, $"TOKENS {Presentation.CompactTokenCount(Codex.Tokens)}",
            new RectangleF(245, 229, 210, 28), 20, Color.FromArgb(245, 247, 250),
            StringAlignment.Center, FontStyle.Bold);
    }

    static void DrawAgentStatus(Graphics g, MirrorAgentState agent, float x, float y,
                                float width, float fontSize = 14)
    {
        var color = agent.NeedsInput ? Color.FromArgb(255, 69, 58) : Color.FromArgb(245, 247, 250);
        DrawText(g, agent.Status,
            new RectangleF(x, y, width, fontSize + 8), fontSize, color);
    }

    static void DrawCompactQuotas(Graphics g, MirrorAgentState agent, float x, Color color)
    {
        if (agent.PrimaryPct.HasValue)
        {
            DrawText(g, QuotaText("5H", agent.PrimaryPct), new RectangleF(x, 187, 180, 13), 11,
                Color.FromArgb(127, 138, 152));
            DrawQuota(g, Presentation.RemainingQuotaPercent(agent.PrimaryPct), x, 201, 180, color);
            DrawText(g, QuotaText("WEEK", agent.WeeklyPct), new RectangleF(x, 211, 180, 13), 11,
                Color.FromArgb(127, 138, 152));
            DrawQuota(g, Presentation.RemainingQuotaPercent(agent.WeeklyPct), x, 225, 180, color);
        }
        else
        {
            DrawQuota(g, Presentation.RemainingQuotaPercent(agent.WeeklyPct), x, 201, 180, color);
            DrawText(g, QuotaText("WEEK", agent.WeeklyPct), new RectangleF(x, 218, 180, 20), 14,
                Color.FromArgb(127, 138, 152));
        }
    }

    static void DrawQuotaRow(Graphics g, string label, double? usedPct, int? resetMin,
                             float x, float y, float width, Color color, bool emphasized = false)
    {
        var remaining = Presentation.RemainingQuotaPercent(usedPct);
        DrawText(g, label, new RectangleF(x, y, 54, 18), emphasized ? 14 : 12,
            Color.FromArgb(142, 153, 167), style: FontStyle.Bold);
        DrawText(g, remaining.HasValue ? $"{remaining.Value:F0}%" : "--%",
            new RectangleF(x + 54, y - 4, width - 54, 28), emphasized ? 28 : 22,
            color, StringAlignment.Far, FontStyle.Bold);
        DrawQuota(g, remaining, x + 15, y + 25, width - 15, color);
        DrawText(g, ResetText(resetMin), new RectangleF(x, y + 34, width, 16), 11,
            Color.FromArgb(142, 153, 167), StringAlignment.Far);
    }

    static string QuotaText(string label, double? used) => Presentation.RemainingQuotaPercent(used) is double remaining
        ? $"{label} {remaining:F0}%" : $"{label} --";

    static string ResetText(int? minutes)
    {
        if (!minutes.HasValue || minutes.Value < 0) return "RESET --";
        var value = minutes.Value;
        if (value >= 1440) return $"RESET {value / 1440}d {(value % 1440) / 60}h";
        if (value >= 60) return $"RESET {value / 60}h {value % 60}m";
        return $"RESET {value}m";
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
        DrawText(g, "NOW PLAYING", new RectangleF(20, 14, 180, 20), 14,
            Color.FromArgb(105, 214, 165), style: FontStyle.Bold);
        var coverRect = new Rectangle(20, 45, 184, 184);
        if (MusicCover != null) DrawSprite(g, new List<Bitmap> { MusicCover }, 0, coverRect);
        else
        {
            using var background = new SolidBrush(Color.FromArgb(41, 49, 59));
            g.FillRectangle(background, coverRect);
            DrawText(g, "MUSIC", new RectangleF(20, 122, 184, 28), 20,
                Color.FromArgb(127, 138, 152), StringAlignment.Center, FontStyle.Bold);
        }
        DrawText(g, MusicTitle.Length > 0 ? MusicTitle : "No music", new RectangleF(224, 45, 232, 74),
            20, Color.FromArgb(245, 247, 250), style: FontStyle.Bold, wrap: true);
        DrawText(g, MusicArtist, new RectangleF(224, 128, 232, 22), 14, Color.FromArgb(170, 181, 194));
        DrawText(g, MusicAlbum, new RectangleF(224, 154, 232, 18), 12, Color.FromArgb(104, 116, 130));
        var fraction = MusicDuration > 0 ? Math.Clamp(MusicElapsed / MusicDuration, 0, 1) : 0;
        DrawQuota(g, fraction * 100, 224, 195, 232,
            MusicPlaying ? Color.FromArgb(105, 214, 165) : Color.Gray);
        DrawText(g, FormatMediaTime(MusicElapsed), new RectangleF(224, 212, 90, 20), 14,
            Color.FromArgb(170, 181, 194));
        DrawText(g, FormatMediaTime(MusicDuration), new RectangleF(366, 212, 90, 20), 14,
            Color.FromArgb(170, 181, 194), StringAlignment.Far);
    }

    static string FormatMediaTime(double value)
    {
        var seconds = Math.Max(0, (int)value);
        return $"{seconds / 60}:{seconds % 60:D2}";
    }

    static void DrawText(Graphics g, string text, RectangleF rect, float size, Color color,
                         StringAlignment alignment = StringAlignment.Near,
                         FontStyle style = FontStyle.Regular, bool wrap = false)
    {
        using var font = new Font("Microsoft YaHei UI", size, style, GraphicsUnit.Pixel);
        using var brush = new SolidBrush(color);
        using var format = new StringFormat
        {
            Alignment = alignment,
            LineAlignment = StringAlignment.Near,
            Trimming = StringTrimming.EllipsisCharacter,
            FormatFlags = wrap ? 0 : StringFormatFlags.NoWrap,
        };
        g.DrawString(text, font, brush, rect, format);
    }
}

sealed class ModeButton : RadioButton
{
    static readonly Color SelectedColor = Color.FromArgb(10, 132, 255);
    static readonly Color NormalColor = Color.FromArgb(58, 58, 60);

    public ModeButton()
    {
        Appearance = Appearance.Button;
        AutoSize = false;
        Cursor = Cursors.Hand;
        FlatStyle = FlatStyle.Flat;
        FlatAppearance.BorderSize = 0;
        TextAlign = ContentAlignment.MiddleCenter;
        UseVisualStyleBackColor = false;
        SetStyle(ControlStyles.UserPaint | ControlStyles.OptimizedDoubleBuffer, true);
    }

    protected override void OnPaint(PaintEventArgs e)
    {
        e.Graphics.SmoothingMode = SmoothingMode.AntiAlias;
        var rect = new RectangleF(0.5f, 0.5f, Width - 1, Height - 1);
        using var path = new GraphicsPath();
        var radius = Math.Min(Height / 2f, 8f * DeviceDpi / 96f);
        path.AddArc(rect.Left, rect.Top, radius * 2, radius * 2, 180, 90);
        path.AddArc(rect.Right - radius * 2, rect.Top, radius * 2, radius * 2, 270, 90);
        path.AddArc(rect.Right - radius * 2, rect.Bottom - radius * 2, radius * 2, radius * 2, 0, 90);
        path.AddArc(rect.Left, rect.Bottom - radius * 2, radius * 2, radius * 2, 90, 90);
        path.CloseFigure();

        using var background = new SolidBrush(Checked ? SelectedColor : NormalColor);
        e.Graphics.FillPath(background, path);
        TextRenderer.DrawText(e.Graphics, Text, Font, Rectangle.Round(rect), Color.White,
            TextFormatFlags.HorizontalCenter | TextFormatFlags.VerticalCenter | TextFormatFlags.SingleLine);
    }
}

sealed class MirrorForm : Form
{
    static readonly string[] Modes = { "codex", "net", "music" };
    static readonly string[] ModeLabels = { "Codex", "网速", "音乐" };
    readonly StatusService _service;
    readonly NetSpeedMonitor _netMonitor;
    readonly NowPlayingMonitor _nowPlaying;
    readonly MirrorControl _mirror = new();
    readonly ModeButton[] _modeButtons;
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
    int _consecutiveFailures;
    DateTime _lastDeviceSuccessAt = DateTime.MinValue;
    readonly SingleFlightGate _tickGate = new();

    public MirrorForm(StatusService service, NetSpeedMonitor netMonitor, NowPlayingMonitor nowPlaying)
    {
        _service = service;
        _netMonitor = netMonitor;
        _nowPlaying = nowPlaying;
        FormBorderStyle = FormBorderStyle.None;
        StartPosition = FormStartPosition.Manual;
        ShowInTaskbar = false;
        TopMost = true;
        AutoScaleDimensions = new SizeF(96, 96);
        AutoScaleMode = AutoScaleMode.Dpi;
        BackColor = Color.FromArgb(24, 24, 24);
        Padding = new Padding(1);
        ClientSize = new Size(520, 400);

        _mirror.SetBounds(20, 12, 480, 272);
        Controls.Add(_mirror);
        _modeButtons = new ModeButton[Modes.Length];
        const int buttonGap = 4;
        var segmentWidth = (480 - buttonGap * (Modes.Length - 1)) / Modes.Length;
        for (var i = 0; i < Modes.Length; i++)
        {
            var button = new ModeButton
            {
                Text = ModeLabels[i],
                Tag = Modes[i],
            };
            var width = i == Modes.Length - 1
                ? 480 - (segmentWidth + buttonGap) * i
                : segmentWidth;
            button.SetBounds(20 + i * (segmentWidth + buttonGap), 294, width, 30);
            button.CheckedChanged += ModeChanged;
            _modeButtons[i] = button;
            Controls.Add(button);
        }

        var sun = new Label { Text = "☀", TextAlign = ContentAlignment.MiddleCenter,
                              ForeColor = SystemColors.GrayText };
        sun.SetBounds(20, 330, 24, 26);
        Controls.Add(sun);
        _brightness.SetBounds(48, 330, 392, 26);
        _brightness.Scroll += (_, _) => OnBrightnessInput(false);
        _brightness.MouseUp += (_, _) => OnBrightnessInput(true);
        Controls.Add(_brightness);
        _brightnessValue.SetBounds(444, 330, 56, 26);
        _brightnessValue.TextAlign = ContentAlignment.MiddleRight;
        _brightnessValue.ForeColor = SystemColors.GrayText;
        _brightnessValue.Text = "100%";
        Controls.Add(_brightnessValue);
        _statusLabel.SetBounds(20, 364, 480, 28);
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
        if (!_tickGate.TryEnter()) return;
        try
        {
            DeviceInfo info;
            try { info = await DeviceClient.FetchInfo(); }
            catch
            {
                if (!Visible) return;
                _consecutiveFailures++;
                if (_consecutiveFailures < 3
                    || DateTime.UtcNow - _lastDeviceSuccessAt < TimeSpan.FromSeconds(5))
                {
                    _statusLabel.Text = $"连接波动，正在重试 {DeviceClient.Host}";
                    return;
                }
                _mirror.DeviceOnline = false;
                _mirror.Stale = true;
                _mirror.Invalidate();
                _statusLabel.Text = DeviceClient.Host.Length == 0
                    ? "未设置设备地址（右键托盘 → 设置设备地址）" : $"无法连接 {DeviceClient.Host}";
                return;
            }
            if (!Visible) return;
            _consecutiveFailures = 0;
            _lastDeviceSuccessAt = DateTime.UtcNow;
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
        finally { _tickGate.Exit(); }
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
        if (enteredNet) _mirror.SetNetHistory(_netMonitor.History(240));
        var snapshot = _service.Snapshot();
        _mirror.Codex = new MirrorAgentState
        {
            Status = snapshot.Codex.Status,
            PrimaryPct = snapshot.Codex.PrimaryPct,
            PrimaryResetMin = snapshot.Codex.PrimaryResetMin,
            WeeklyPct = snapshot.Codex.WeeklyPct,
            WeeklyResetMin = snapshot.Codex.WeeklyResetMin,
            Tokens = snapshot.Codex.TokensToday,
            NeedsInput = snapshot.Codex.NeedsInput,
        };
        if (info.Effective == "music")
        {
            var playing = _nowPlaying.Snapshot;
            _mirror.MusicTitle = playing.Title;
            _mirror.MusicArtist = playing.Artist;
            _mirror.MusicAlbum = playing.Album;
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
        string[] slots = info.Effective == "codex" ? new[] { "codex" } : Array.Empty<string>();
        foreach (var slot in slots)
        {
            var snapshot = _service.Snapshot();
            if (slot == "codex")
            {
                CodexDesktopPetSyncCoordinator.Shared.Update(snapshot, info.CodexFramesReady);
                var state = $"{snapshot.Codex.Status}|{snapshot.Codex.NeedsInput}";
                if (_spriteCache.TryGetValue(slot, out var officialCached)
                    && officialCached.State == state)
                {
                    ApplySprite(slot, officialCached.Frames);
                    continue;
                }
                var officialGif = CodexDesktopPetSyncCoordinator.Shared.Gif(snapshot);
                if (officialGif != null)
                {
                    StoreSprite(slot, officialGif, info.SpriteRev, true, state);
                    continue;
                }
            }
            var custom = info.CodexCustomSprite;
            if (_spriteCache.TryGetValue(slot, out var cached)
                && cached.Revision == info.SpriteRev && cached.Custom == custom)
            {
                ApplySprite(slot, cached.Frames);
                continue;
            }
            if (custom)
            {
                if (_fetchingSlots.Add(slot)) _ = LoadSprite(slot, info.SpriteRev);
            }
            else
            {
                ClearSprite(slot);
            }
        }
    }

    async Task LoadSprite(string slot, int revision)
    {
        try
        {
            var data = await DeviceClient.FetchSpriteGif(slot);
            StoreSprite(slot, data, revision, true, "");
        }
        catch { }
        finally { _fetchingSlots.Remove(slot); }
    }

    void ClearSprite(string slot)
    {
        if (_spriteCache.Remove(slot, out var old))
            foreach (var frame in old.Frames) frame.Dispose();
        if (slot != "codex" || _mirror.CodexFrames.Count == 0) return;
        _mirror.CodexFrames = new List<Bitmap>();
        _mirror.CodexFrameIndex = 0;
        _mirror.Invalidate();
    }

    void StoreSprite(string slot, byte[] data, int revision, bool custom, string state)
    {
        var frames = DecodeGif(data);
        if (frames.Count == 0) return;
        if (_spriteCache.TryGetValue(slot, out var old))
            foreach (var frame in old.Frames) frame.Dispose();
        var entry = new SpriteCacheEntry
        {
            Revision = revision,
            Custom = custom,
            State = state,
            Frames = frames,
        };
        _spriteCache[slot] = entry;
        ApplySprite(slot, frames);
    }

    void ApplySprite(string slot, List<Bitmap> frames)
    {
        _mirror.CodexFrames = frames;
        _mirror.Invalidate();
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
        var needsInput = _lastInfo.Effective == "codex" && _mirror.Codex.NeedsInput;
        if (needsInput)
        {
            if (++_flashCounter >= 2) { _flashCounter = 0; _mirror.FlashOn = !_mirror.FlashOn; }
        }
        else _mirror.FlashOn = false;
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

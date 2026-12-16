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
    public long Tokens;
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
    static readonly Color CodexAccent = Color.FromArgb(105, 214, 165);

    public string Mode = "codex";
    public bool DeviceOnline;
    public bool Stale = true;
    public bool FlashOn;
    public MirrorAgentState Codex = new();
    public List<Bitmap> CodexFrames = new();
    public int CodexFrameIndex;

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

    protected override void OnPaint(PaintEventArgs e)
    {
        var g = e.Graphics;
        g.SmoothingMode = SmoothingMode.AntiAlias;
        g.TextRenderingHint = TextRenderingHint.AntiAliasGridFit;
        g.ScaleTransform(Width / (float)LogicalWidth, Height / (float)LogicalHeight);
        g.Clear(Color.Black);

        DrawAgent(g);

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

sealed class MirrorForm : Form
{
    readonly StatusService _service;
    readonly MirrorControl _mirror = new();
    readonly Label _statusLabel = new();
    readonly TrackBar _brightness = new() { Minimum = 0, Maximum = 100, TickStyle = TickStyle.None };
    readonly Label _brightnessValue = new();
    readonly System.Windows.Forms.Timer _pollTimer = new() { Interval = 1000 };
    readonly System.Windows.Forms.Timer _animTimer = new() { Interval = 250 };
    readonly Dictionary<string, SpriteCacheEntry> _spriteCache = new();
    readonly HashSet<string> _fetchingSlots = new();
    DeviceInfo _lastInfo;
    Uri _displayTarget;
    readonly System.Windows.Forms.Timer _brightnessTimer = new() { Interval = 180 };
    int? _pendingBrightness;
    DateTime _lastBrightnessSentAt = DateTime.MinValue;
    int _flashCounter;
    int _consecutiveFailures;
    DateTime _lastDeviceSuccessAt = DateTime.MinValue;
    readonly SingleFlightGate _tickGate = new();

    public MirrorForm(StatusService service)
    {
        _service = service;
        FormBorderStyle = FormBorderStyle.None;
        StartPosition = FormStartPosition.Manual;
        ShowInTaskbar = false;
        TopMost = true;
        AutoScaleDimensions = new SizeF(96, 96);
        AutoScaleMode = AutoScaleMode.Dpi;
        BackColor = Color.FromArgb(24, 24, 24);
        Padding = new Padding(1);
        ClientSize = new Size(520, 364);

        _mirror.SetBounds(20, 12, 480, 272);
        Controls.Add(_mirror);
        var sun = new Label { Text = "☀", TextAlign = ContentAlignment.MiddleCenter,
                              ForeColor = SystemColors.GrayText };
        sun.SetBounds(20, 294, 24, 26);
        Controls.Add(sun);
        _brightness.SetBounds(48, 294, 392, 26);
        _brightness.Enabled = false;
        _brightnessTimer.Tick += async (_, _) => await SendBrightness();
        _brightness.Scroll += (_, _) => OnBrightnessInput(false);
        _brightness.MouseUp += (_, _) => OnBrightnessInput(true);
        Controls.Add(_brightness);
        _brightnessValue.SetBounds(444, 294, 56, 26);
        _brightnessValue.TextAlign = ContentAlignment.MiddleRight;
        _brightnessValue.ForeColor = SystemColors.GrayText;
        _brightnessValue.Text = "100%";
        Controls.Add(_brightnessValue);
        _statusLabel.SetBounds(20, 328, 480, 28);
        _statusLabel.TextAlign = ContentAlignment.MiddleCenter;
        _statusLabel.ForeColor = SystemColors.GrayText;
        _statusLabel.Text = "连接设备中…";
        _statusLabel.AutoEllipsis = true;
        Controls.Add(_statusLabel);

        _pollTimer.Tick += async (_, _) => await Tick();
        _animTimer.Tick += (_, _) => Animate();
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
        _ = Tick();
    }

    void HidePopup()
    {
        Hide();
        _pollTimer.Stop();
        _animTimer.Stop();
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
        _brightnessTimer.Stop();
        if (final) _ = SendBrightness();
        else _brightnessTimer.Start();
    }

    bool _sendingBrightness;
    async Task SendBrightness()
    {
        _brightnessTimer.Stop();
        if (_sendingBrightness) return;
        _sendingBrightness = true;
        try
        {
            while (_pendingBrightness is int level)
            {
                _pendingBrightness = null;
                var target = _displayTarget;
                if (target == null || target != DeviceClient.BaseUrl) return;
                _lastBrightnessSentAt = DateTime.Now;
                try { await DeviceClient.SetBrightness(level, target); }
                catch (Exception)
                {
                    if (target == DeviceClient.BaseUrl) _statusLabel.Text = "亮度设置失败，请重试";
                }
            }
        }
        finally { _sendingBrightness = false; }
    }

    async Task Tick()
    {
        var target = DeviceClient.BaseUrl;
        if (_displayTarget != target)
        {
            _displayTarget = target;
            _lastInfo = null;
            _pendingBrightness = null;
            _brightness.Enabled = false;
            _lastBrightnessSentAt = DateTime.MinValue;
            _lastDeviceSuccessAt = DateTime.MinValue;
            _consecutiveFailures = 0;
            _mirror.DeviceOnline = false;
            _statusLabel.Text = "连接设备中…";
            ClearSprite("codex");
            _mirror.Invalidate();
        }
        if (!_tickGate.TryEnter()) return;
        try
        {
            DeviceInfo info;
            try { info = await DeviceClient.FetchInfo(target); }
            catch
            {
                if (!Visible || target != DeviceClient.BaseUrl) return;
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
            if (!Visible || DeviceClient.BaseUrl != target) return;
            _consecutiveFailures = 0;
            _lastDeviceSuccessAt = DateTime.UtcNow;
            _lastInfo = info;
            _mirror.DeviceOnline = true;
            _mirror.Stale = info.LastUpdateS < 0 || info.LastUpdateS > 10;
            ApplyScene(info);
            EnsureSprites(info, target);
            _brightness.Enabled = true;
            SyncBrightness(info);
            var local = DeviceClient.LocalIPv4ForDevice(info.Ip);
            var expected = local == null ? null : $"{local}:{Program.Port}";
            _statusLabel.Text = $"{info.Ip} · {info.Diagnosis(expected)}";
        }
        finally { _tickGate.Exit(); }
    }

    void SyncBrightness(DeviceInfo info)
    {
        if (_sendingBrightness || _pendingBrightness != null || (DateTime.Now - _lastBrightnessSentAt).TotalSeconds < 2) return;
        var level = Math.Clamp(info.Brightness, 0, 100);
        _brightness.Value = level;
        _brightnessValue.Text = $"{level}%";
    }

    void ApplyScene(DeviceInfo info)
    {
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
        _mirror.Invalidate();
    }

    void EnsureSprites(DeviceInfo info, Uri target)
    {
        string[] slots = info.Effective == "codex" ? new[] { "codex" } : Array.Empty<string>();
        foreach (var slot in slots)
        {
            var snapshot = _service.Snapshot();
            if (slot == "codex")
            {
                _ = CodexDesktopPetSyncCoordinator.Shared.Update(snapshot, info.CodexFramesReady, target);
                var state = $"{CodexPetSettings.SelectedAvatarId()}|{snapshot.Codex.Status}|{snapshot.Codex.NeedsInput}";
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
                if (_fetchingSlots.Add(target.AbsoluteUri)) _ = LoadSprite(slot, info.SpriteRev, target);
            }
            else
            {
                ClearSprite(slot);
            }
        }
    }

    async Task LoadSprite(string slot, int revision, Uri target)
    {
        try
        {
            var data = await DeviceClient.FetchSpriteGif(slot, target);
            if (target != DeviceClient.BaseUrl || target != _displayTarget || _lastInfo?.SpriteRev != revision) return;
            if (_spriteCache.TryGetValue(slot, out var current) && current.State.Length > 0) return;
            StoreSprite(slot, data, revision, true, "");
        }
        catch { }
        finally { _fetchingSlots.Remove(target.AbsoluteUri); }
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

}

using System.Diagnostics;
using System.Drawing;

namespace AIClockBridge;

// Tray icon: the retro Macintosh device logo. Left click opens a live mirror
// of the ESP32-S3 screen (MirrorForm); right click opens the control menu with
// usage meters and device remote control. No quota text lives in the tray
// itself.
sealed class TrayAppContext : ApplicationContext
{
    readonly NotifyIcon _trayIcon;
    readonly StatusService _service;
    readonly UsageFetcher _usage;
    readonly int _port;
    readonly MirrorForm _mirror;
    readonly ContextMenuStrip _menu = new();

    readonly ToolStripMenuItem _codexUsageItem = new("Codex …") { Enabled = false };
    readonly ToolStripMenuItem _deviceInfoItem = new("设备：未设置") { Enabled = false };

    public TrayAppContext(StatusService service, UsageFetcher usage, NetSpeedMonitor netMonitor,
                          NowPlayingMonitor nowPlaying, int port)
    {
        _service = service;
        _usage = usage;
        _port = port;
        _mirror = new MirrorForm(service, netMonitor, nowPlaying);

        BuildMenu();
        _trayIcon = new NotifyIcon
        {
            Icon = TrayIconFromAsset(),
            Text = "AI Clock Bridge",
            Visible = true,
            ContextMenuStrip = _menu,
        };
        _trayIcon.MouseUp += (_, e) =>
        {
            if (e.Button == MouseButtons.Left) _mirror.Toggle();
        };
        _menu.Opening += (_, _) =>
        {
            _usage.Refresh();
            RefreshUsageLines();
            _ = RefreshDeviceSection();
        };
        _usage.OnUpdate = RefreshUsageLines;
    }

    /// User-supplied device logo (bezel + dark screen + smiley + green status
    /// dot). Full-color, matching the Mac menu-bar icon.
    static Icon TrayIconFromAsset()
    {
        using var bmp = new Bitmap(MirrorControl.LoadAsset("happy-mac.png"),
                                   new Size(32, 32));
        var handle = bmp.GetHicon();
        // clone so the icon owns its data; the GetHicon handle would leak
        // otherwise but a single tray icon for the app lifetime is fine
        return Icon.FromHandle(handle);
    }

    // MARK: - menu construction

    void BuildMenu()
    {
        _menu.Items.Add(_codexUsageItem);
        _menu.Items.Add(new ToolStripSeparator());

        _menu.Items.Add(_deviceInfoItem);
        _menu.Items.Add(MakeItem(BridgeMenuContract.VisibleCommands[0], async (_, _) => await AutoPairAction()));
        _menu.Items.Add(MakeItem(BridgeMenuContract.VisibleCommands[1], async (_, _) => await SetDeviceAddress()));
        _menu.Items.Add(MakeItem(BridgeMenuContract.VisibleCommands[2], async (_, _) => await PointBridgeHere()));
        _menu.Items.Add(new ToolStripSeparator());
        _menu.Items.Add(MakeItem(BridgeMenuContract.VisibleCommands[3], (_, _) => ShowAddress()));
        _menu.Items.Add(new ToolStripSeparator());
        _menu.Items.Add(MakeItem(BridgeMenuContract.VisibleCommands[4], (_, _) =>
        {
            _trayIcon.Visible = false;
            Application.Exit();
        }));
    }

    static ToolStripMenuItem MakeItem(string title, EventHandler onClick)
    {
        var item = new ToolStripMenuItem(title);
        item.Click += onClick;
        return item;
    }

    // MARK: - refresh

    void RefreshUsageLines()
    {
        _codexUsageItem.Text = UsageLine("Codex", _usage.Codex, "WEEK");
    }

    static string UsageLine(string name, ProviderUsage u, string weeklyLabel)
    {
        if (u.Error != null && u.PrimaryPct == null && u.WeeklyPct == null) return $"{name}：{u.Error}";
        var parts = new List<string>();
        if (Presentation.RemainingQuotaPercent(u.PrimaryPct) is double primary)
        {
            var part = $"5H {primary:F0}%";
            if (u.PrimaryResetMin.HasValue) part += $"（{FmtMin(u.PrimaryResetMin.Value)}后重置）";
            parts.Add(part);
        }
        if (Presentation.RemainingQuotaPercent(u.WeeklyPct) is double weekly)
        {
            var part = $"{weeklyLabel} {weekly:F0}%";
            if (u.WeeklyResetMin.HasValue) part += $"（{FmtMin(u.WeeklyResetMin.Value)}后重置）";
            parts.Add(part);
        }
        return parts.Count == 0 ? $"{name}：额度未知" : $"{name}　{string.Join(" · ", parts)}";
    }

    static string FmtMin(int min)
    {
        if (min >= 48 * 60) return $"{min / (24 * 60)}天";
        if (min >= 60) return $"{min / 60}h{(min % 60 > 0 ? $"{min % 60}m" : "")}";
        return $"{min}m";
    }

    async Task RefreshDeviceSection()
    {
        var host = DeviceClient.Host;
        if (host.Length == 0)
        {
            _deviceInfoItem.Text = "设备：未设置地址";
            return;
        }
        _deviceInfoItem.Text = $"设备：{host}（连接中…）";
        DeviceInfo info;
        try
        {
            info = await DeviceClient.FetchInfo();
        }
        catch (Exception)
        {
            _deviceInfoItem.Text = $"设备：{host}（无法连接）";
            // self-heal: the device may have moved to a new DHCP address;
            // if it recently polled us from a different IP, adopt that.
            var seen = DeviceClient.LastSeenIp;
            if (seen.Length > 0 && !host.StartsWith(seen) && await DeviceClient.VerifyDevice(seen))
            {
                DeviceClient.Host = seen;
                await RefreshDeviceSection();
            }
            return;
        }
        var sprites = new[] { info.CodexCustomSprite ? "X:自定义" : "X:默认" };
        var showing = info.Mode == "net" ? "网速"
            : info.Mode == "music" ? "音乐"
            : "Codex";
        var bridgeState = DeviceClient.IsCurrentDevicePolling(TimeSpan.FromSeconds(10))
            ? "桥接已连接"
            : "设备可访问，桥接未回连";
        _deviceInfoItem.Text =
            $"设备：{info.Ip} · {bridgeState} · 正在显示 {showing} · {string.Join(" ", sprites)}";
    }

    // MARK: - pairing

    async Task AutoPairAction()
    {
        _deviceInfoItem.Text = "设备：正在查找…";
        var ip = await DeviceClient.AutoPair(msg => _deviceInfoItem.Text = $"设备：{msg}");
        if (ip != null)
        {
            try
            {
                var (bridge, connected) = await PairBridgeHere();
                await ShowPairingResult(ip, bridge, connected);
            }
            catch (Exception e)
            {
                Toast("找到设备，但桥接设置失败", e.Message);
            }
        }
        else
        {
            Toast("未找到设备", """
                局域网内没有发现 ESP32-S3 时钟。请确认：
                1. 设备已通电并连上同一个 WiFi（首次使用需通过 AI-Clock-Setup 热点配网）
                2. 路由器未开启"客户端隔离"
                """);
        }
        await RefreshDeviceSection();
    }

    // MARK: - actions

    async Task SetDeviceAddress()
    {
        var input = InputDialog.Show(
            "设备地址",
            "ESP32-S3 时钟的 IP（设备开机时屏幕上会显示，例如 192.168.1.50）",
            DeviceClient.Host, "192.168.1.50");
        if (input == null) return;
        DeviceClient.Host = input.Trim();
        if (!await DeviceClient.VerifyDevice(DeviceClient.Host.Split(':')[0]))
        {
            Toast("连接失败", "该地址不是可访问的 ESP32-S3 时钟");
            await RefreshDeviceSection();
            return;
        }
        try
        {
            var (bridge, connected) = await PairBridgeHere();
            await ShowPairingResult(DeviceClient.BaseUrl?.Host ?? DeviceClient.Host, bridge, connected);
        }
        catch (Exception e)
        {
            Toast("设备可访问，但桥接设置失败", e.Message);
        }
        await RefreshDeviceSection();
    }

    void OpenDevicePage()
    {
        var url = DeviceClient.BaseUrl;
        if (url == null)
        {
            _ = SetDeviceAddress();
            return;
        }
        Process.Start(new ProcessStartInfo(url.ToString()) { UseShellExecute = true });
    }

    async Task SetDisplayMode(string mode)
    {
        try
        {
            await DeviceClient.SetDisplayMode(mode);
            await RefreshDeviceSection();
        }
        catch (Exception e)
        {
            Toast("切换失败", e.Message);
        }
    }

    void OpenPetPicker()
    {
        if (DeviceClient.Host.Length == 0) _ = SetDeviceAddress();
        PetPickerForm.ShowShared();
    }

    async Task ResetSprite(string slot)
    {
        try
        {
            await DeviceClient.ResetSprite(slot);
            await RefreshDeviceSection();
        }
        catch (Exception e)
        {
            Toast("恢复失败", e.Message);
        }
    }

    async Task PointBridgeHere()
    {
        try
        {
            var (bridge, connected) = await PairBridgeHere();
            await ShowPairingResult(DeviceClient.BaseUrl?.Host ?? DeviceClient.Host, bridge, connected);
        }
        catch (Exception e)
        {
            Toast("设置失败", e.Message);
        }
    }

    async Task<(string bridge, bool connected)> PairBridgeHere()
    {
        var ip = DeviceClient.LocalIPv4ForDevice(DeviceClient.Host);
        if (ip == null) throw new DeviceException("无法确定连接 ESP 所使用的本机局域网 IP");
        var bridge = $"{ip}:{_port}";
        var started = DateTime.UtcNow;
        await DeviceClient.SetBridgeHost(bridge);
        for (var i = 0; i < 8; i++)
        {
            await Task.Delay(500);
            if (DeviceClient.DevicePollAt >= started
                && DeviceClient.IsCurrentDevicePolling(TimeSpan.FromSeconds(5)))
                return (bridge, true);
        }
        return (bridge, false);
    }

    async Task ShowPairingResult(string device, string bridge, bool connected)
    {
        if (connected)
        {
            Toast("桥接成功", $"ESP {device} 已连接本机桥接 {bridge}");
            return;
        }

        var repair = MessageBox.Show(
            $"ESP 可以访问，但尚未连接本机 {bridge}。\n\n是否自动添加仅允许本地子网访问 TCP 8765 的 Windows 防火墙规则，然后重试？",
            "设备已配置，但桥接未回连",
            MessageBoxButtons.YesNo,
            MessageBoxIcon.Warning);
        if (repair != DialogResult.Yes) return;

        try
        {
            await AddFirewallRule();
            var (retryBridge, retryConnected) = await PairBridgeHere();
            if (retryConnected)
                Toast("桥接成功", $"ESP {device} 已连接本机桥接 {retryBridge}");
            else
                Toast("仍未回连", "防火墙规则已添加，但 ESP 仍未回连。请检查路由器是否开启了客户端隔离。");
        }
        catch (Exception e)
        {
            Toast("防火墙修复失败", e.Message);
        }
    }

    static async Task AddFirewallRule()
    {
        var program = (Environment.ProcessPath ?? "").Replace("'", "''");
        var script = "$program='" + program + "';"
            + "Get-NetFirewallApplicationFilter -PolicyStore ActiveStore |"
            + "Where-Object {$_.Program -ieq $program} |"
            + "Get-NetFirewallRule | Where-Object Action -eq Block | Remove-NetFirewallRule;"
            + "Get-NetFirewallRule -DisplayName 'AI Clock Bridge (LAN)' -ErrorAction SilentlyContinue | Remove-NetFirewallRule;"
            + "New-NetFirewallRule -DisplayName 'AI Clock Bridge (LAN)' -Direction Inbound -Action Allow "
            + "-Protocol TCP -LocalPort 8765 -RemoteAddress LocalSubnet -Profile Any | Out-Null";
        var encoded = Convert.ToBase64String(System.Text.Encoding.Unicode.GetBytes(script));
        var start = new ProcessStartInfo
        {
            FileName = "powershell.exe",
            Arguments = $"-NoProfile -NonInteractive -EncodedCommand {encoded}",
            UseShellExecute = true,
            Verb = "runas",
            WindowStyle = ProcessWindowStyle.Hidden,
        };
        using var process = Process.Start(start)
            ?? throw new DeviceException("无法启动 Windows 防火墙设置");
        await process.WaitForExitAsync();
        if (process.ExitCode != 0)
            throw new DeviceException($"Windows 防火墙设置未完成（错误码 {process.ExitCode}）");
    }

    void ShowAddress()
    {
        var ip = DeviceClient.LocalIPv4ForDevice(DeviceClient.Host) ?? "<本机局域网IP>";
        Toast("桥接服务地址",
              $"http://{ip}:{_port}/status\n\n设备端 Bridge host 填：{ip}:{_port}");
    }

    static void Toast(string title, string text)
    {
        MessageBox.Show(text, title, MessageBoxButtons.OK, MessageBoxIcon.Information);
    }
}

// Small modal prompt, the NSAlert-with-text-field equivalent.
static class InputDialog
{
    public static string Show(string title, string message, string value, string placeholder)
    {
        using var form = new Form
        {
            Text = title,
            FormBorderStyle = FormBorderStyle.FixedDialog,
            StartPosition = FormStartPosition.CenterScreen,
            MinimizeBox = false,
            MaximizeBox = false,
            ShowInTaskbar = false,
            Font = new Font("Microsoft YaHei UI", 9f),
            ClientSize = new Size(380, 140),
            TopMost = true,
        };
        var label = new Label { Text = message };
        label.SetBounds(14, 12, 352, 40);
        var textBox = new TextBox { Text = value, PlaceholderText = placeholder };
        textBox.SetBounds(14, 58, 352, 24);
        var ok = new Button { Text = "保存", DialogResult = DialogResult.OK };
        ok.SetBounds(196, 96, 80, 28);
        var cancel = new Button { Text = "取消", DialogResult = DialogResult.Cancel };
        cancel.SetBounds(286, 96, 80, 28);
        form.Controls.AddRange(new Control[] { label, textBox, ok, cancel });
        form.AcceptButton = ok;
        form.CancelButton = cancel;
        return form.ShowDialog() == DialogResult.OK ? textBox.Text : null;
    }
}

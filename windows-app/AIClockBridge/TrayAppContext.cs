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

    readonly ToolStripMenuItem _devices = new("已连接设备（0）");
    readonly System.Windows.Forms.Timer _deviceTimer = new() { Interval = 1000 };
    UpgradeSession _upgrade;
    readonly FirmwareFeed _feed = new();
    readonly System.Threading.Timer _checks;
    int _selectionVersion;
    readonly ToolStripMenuItem _codexUsageItem = new("Codex …") { Enabled = false };
    readonly ToolStripMenuItem _deviceInfoItem = new("设备：未设置") { Enabled = false };

    public TrayAppContext(StatusService service, UsageFetcher usage, int port)
    {
        _service = service;
        _usage = usage;
        _port = port;
        _mirror = new MirrorForm(service);

        _checks = new System.Threading.Timer(state => { _ = _feed.Check(); }, null, TimeSpan.Zero, TimeSpan.FromHours(6));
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
        Application.ApplicationExit += (_, _) =>
        {
            _upgrade?.Dispose();
            _checks.Dispose();
            _deviceTimer.Dispose();
            _trayIcon.Visible = false;
            _trayIcon.Dispose();
        };
        _menu.Opening += (_, _) =>
        {
            _usage.Refresh();
            RefreshUsageLines();
            RefreshDevices();
            _deviceTimer.Start();
            _ = RefreshDeviceSection();
        };
        _deviceTimer.Tick += (_, _) => RefreshDevices();
        _menu.Closed += (_, _) => _deviceTimer.Stop();
        _usage.OnUpdate = RefreshUsageLines;
        EventHandler firstIdle = null;
        firstIdle = async (_, _) =>
        {
            Application.Idle -= firstIdle;
            await AutoPairAction();
        };
        Application.Idle += firstIdle;
    }

    /// User-supplied device logo (bezel + dark screen + smiley + green status
    /// dot). Full-color, matching the Mac menu-bar icon.
    static Icon TrayIconFromAsset()
    {
        return Icon.ExtractAssociatedIcon(Environment.ProcessPath) ?? SystemIcons.Application;
    }

    // MARK: - menu construction

    void BuildMenu()
    {
        _menu.Items.Add(_codexUsageItem);
        _menu.Items.Add(new ToolStripSeparator());

        _menu.Items.Add(_deviceInfoItem);
        _menu.Items.Add(_devices);
        _menu.Items.Add(MakeItem(BridgeMenuContract.VisibleCommands[0], async (_, _) => await AutoPairAction(explicitRequest: true)));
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

    void RefreshDevices()
    {
        var rows = DeviceClient.Devices();
        _devices.Text = $"已连接设备（{rows.Count(row => row.Online)}）";
        var items = _devices.DropDownItems;
        if (rows.Count == 0)
        {
            if (items.Count == 0) items.Add(new ToolStripMenuItem("尚无 ESP 连接") { Enabled = false });
            return;
        }
        if (!items.Cast<ToolStripItem>().Select(item => item.Tag as string).SequenceEqual(rows.Select(row => row.Ip)))
        {
            foreach (var old in items.Cast<ToolStripItem>().ToArray()) old.Dispose();
            foreach (var row in rows)
            {
                var ip = row.Ip;
                var item = new ToolStripMenuItem(ip);
                var select = MakeItem("设为当前控制设备", SelectListedDevice);
                select.Tag = ip;
                string id = "";
                item.DropDownItems.Add(select);
                var version = new ToolStripMenuItem("正在读取版本…") { Enabled = false };
                item.DropDownItems.Add(version);
                item.DropDownItems.Add(MakeItem("查看设备日志", (_, _) => OpenLogs(ip, "logs")));
                item.DropDownItems.Add(MakeItem("下载设备日志", (_, _) => OpenLogs(ip, UpgradeSession.Valid(id) ? "api/logs/recent?download=1" : "logs#files")));
                string current = "";
                var update = MakeItem("检查固件更新…", async (_, _) =>
                {
                    var target = id;
                    var versionAtOpen = current;
                    if (!FirmwarePackage.ValidVersion(versionAtOpen))
                    {
                        MessageBox.Show("无法识别设备版本，请重新连接", "固件更新");
                        return;
                    }
                    if (_feed.Latest?.Newer(versionAtOpen) != true) await _feed.Check();
                    var package = _feed.Latest;
                    if (package?.Newer(versionAtOpen) == true) OpenUpgrade(ip, target, false, package);
                    else MessageBox.Show(_feed.Status == "已完成检查" ? "已是最新版本" : _feed.Status, "固件更新");
                });
                var manual = MakeItem("从文件更新…", (_, _) => OpenUpgrade(ip, id, false));
                var manage = MakeItem("管理升级授权…", (_, _) => OpenUpgrade(ip, id, true));
                item.DropDownItems.Add(update);
                var advanced = new ToolStripMenuItem("高级选项");
                advanced.DropDownItems.Add(manual);
                advanced.DropDownItems.Add(manage);
                item.DropDownItems.Add(advanced);
                item.DropDownOpening += async (_, _) =>
                {
                    update.Enabled = manual.Enabled = manage.Enabled = false;
                    try
                    {
                        var info = await DeviceClient.FetchInfo(new Uri($"http://{ip}/"));
                        if (item.IsDisposed) return;
                        id = info.OtaId;
                        version.Text = "固件版本  " + info.Firmware;
                        update.Enabled = manual.Enabled = manage.Enabled = UpgradeSession.Valid(id);
                        current = info.Firmware;
                        var latest = _feed.Latest;
                        update.Text = !update.Enabled ? "需要首次有线升级" :
                            latest?.Newer(current) == true ? $"有可用更新  {latest.Version}…" : "检查固件更新…";
                    }
                    catch { if (!item.IsDisposed) version.Text = "暂时无法读取版本"; }
                };
                item.Tag = row.Ip;
                items.Add(item);
            }
        }
        for (int i = 0; i < rows.Count; i++)
        {
            var row = rows[i];
            var item = (ToolStripMenuItem)items[i];
            var detail = DeviceClient.RecoveryStatus(row.Ip);
            item.Text = $"{row.Ip} · {row.Status}" + (!row.Online && detail.Length > 0 ? " · " + detail : "") + (row.Selected ? " · 当前控制" : "");
            item.Checked = row.Selected;
        }
    }

    static void OpenLogs(string ip, string fragment)
    {
        if (System.Net.IPAddress.TryParse(ip, out _))
            Process.Start(new ProcessStartInfo($"http://{ip}/{fragment}") { UseShellExecute = true });
    }

    void OpenUpgrade(string ip, string id, bool manage, FirmwarePackage package = null)
    {
        try
        {
            if (_upgrade?.Recent == true) throw new InvalidOperationException("已有升级任务，请等待完成或取消");
            _upgrade?.Dispose();
            _upgrade = new UpgradeSession(ip, id, manage, package);
        }
        catch (Exception e) { MessageBox.Show(e.Message, "固件升级"); }
    }

    async void SelectListedDevice(object sender, EventArgs args)
    {
        if (sender is not ToolStripMenuItem { Tag: string ip }) return;
        _selectionVersion++;
        var address = DeviceClient.BaseUrl?.Host == ip ? DeviceClient.Host : ip;
        DeviceClient.SelectManually(address);
        await RefreshDeviceSection();
    }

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
            if (DeviceClient.Host != host) return;
            _deviceInfoItem.Text = $"设备：{host}（无法连接）";
            var seen = DeviceClient.LastSeenIp;
            if (!DeviceClient.IsManuallySelected && seen.Length > 0
                && DeviceClient.BaseUrl?.Host != seen && await DeviceClient.VerifyDevice(seen)
                && DeviceClient.Host == host && DeviceClient.TryAdoptHost(seen))
                await RefreshDeviceSection();
            return;
        }
        if (DeviceClient.Host != host) return;
        var sprites = new[] { info.PetSpaceError ? "桌宠空间不足，请插入 SD 卡并重启" : info.CodexCustomSprite ? "X:自定义" : "X:默认" };
        var showing = "Codex";
        var local = DeviceClient.LocalIPv4ForDevice(host);
        var bridgeState = info.Diagnosis(local == null ? null : $"{local}:{_port}");
        if (bridgeState == "桥接已连接" && !DeviceClient.IsCurrentDevicePolling(DevicePollHistory.OnlineFor))
            bridgeState = "设备可访问，桥接未回连";
        _deviceInfoItem.Text =
            $"设备：{info.Ip} · {bridgeState} · 正在显示 {showing} · {string.Join(" ", sprites)}";
    }

    // MARK: - pairing

    async Task AutoPairAction(bool explicitRequest = false)
    {
        var version = ++_selectionVersion;
        if (explicitRequest) DeviceClient.EnableAutomaticSelection();
        _deviceInfoItem.Text = "设备：正在查找…";
        var ip = await DeviceClient.AutoPair(msg =>
        {
            if (version == _selectionVersion) _deviceInfoItem.Text = $"设备：{msg}";
        });
        if (version != _selectionVersion) return;
        if (ip != null)
        {
            if (DeviceClient.Host == ip && explicitRequest)
                await PointBridgeHere();
            else if (!explicitRequest)
                await DeviceClient.HealPairingIfNeeded(_port);
        }
        else if (explicitRequest)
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
        var version = ++_selectionVersion;
        var address = DeviceClient.DeviceUrl(input);
        if (address == null || address.Scheme != Uri.UriSchemeHttp || address.UserInfo.Length > 0
            || address.PathAndQuery != "/" || address.Fragment.Length > 0)
        {
            Toast("设备地址无效", "请输入 ESP 的 IP 地址，例如 192.168.1.50。");
            return;
        }
        var valid = await DeviceClient.VerifyDevice(input);
        if (version != _selectionVersion) return;
        if (!valid)
        {
            Toast("连接失败", "无法确认该地址是 ESP32-S3 时钟，已保留原设备。");
            return;
        }
        DeviceClient.SelectManually(input);
        await PointBridgeHere();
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

    async Task PointBridgeHere(bool interactive = true)
    {
        var version = _selectionVersion;
        var target = DeviceClient.BaseUrl;
        bool Current() => version == _selectionVersion && target == DeviceClient.BaseUrl;
        if (target == null)
        {
            if (interactive) Toast("未选择设备", "请先选择或设置设备地址。");
            return;
        }
        try
        {
            var ip = DeviceClient.LocalIPv4ForDevice(target.Host);
            if (ip == null) throw new DeviceException("无法确定连接 ESP 所使用的本机局域网 IP");
            var bridge = $"{ip}:{_port}";
            for (int attempt = 0; attempt < 2 && Current(); attempt++)
            {
                var started = DateTime.UtcNow;
                await DeviceClient.SetBridgeHost(bridge, target);
                for (int i = 0; i < 30 && Current(); i++)
                {
                    await Task.Delay(500);
                    if (!Current()) return;
                    if (DeviceClient.LastPollAt(target) < started) continue;
                    if (interactive) Toast("桥接成功", $"ESP {target.Host} 已连接本机桥接 {bridge}");
                    return;
                }
                if (!interactive || !Current()) return;
                if (attempt == 0 && !Program.EnsureNetworkAccess()) return;
            }
            if (Current()) Toast("设备尚未连接", $"尚未收到 {target.Host} 的数据请求，请检查 Wi-Fi 和网络权限。");
        }
        catch (Exception e)
        {
            if (interactive && Current()) Toast("设置失败", e.Message);
        }
    }

    void ShowAddress()
    {
        var ip = DeviceClient.LocalIPv4ForDevice(DeviceClient.Host) ?? "<本机局域网IP>";
        Toast("桥接服务地址",
              $"ESP 状态：http://{ip}:{_port}/status\n手表状态：http://{ip}:{_port}/watch/status\n\n设备端 Bridge host 填：{ip}:{_port}");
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

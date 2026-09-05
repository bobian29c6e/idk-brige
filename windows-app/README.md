# AIClockBridge for Windows

`mac-app/` 菜单栏桥接的 Windows 移植版：同一套功能、同一套设备协议（固件感知不到
桥接跑在哪个系统上），以系统托盘图标形式常驻。

功能与 Mac 版一致：

- **左键托盘图标** → ESP32-S3 的 480×272 屏幕镜像（Claude、Codex、双角色、
  网速和手动音乐页），底部提供五种固定模式切换
- **右键托盘图标** → Claude/Codex 周剩余额度、设备状态、自动查找并配对、设置设备地址、
  把本机设为设备桥接、桥接服务地址和退出
- 本地 HTTP 服务 `0.0.0.0:8765`：`/status`、`/snapshot*`、`/net`、`/music`、
  `/music/cover.jpg`、`/music/text.rle`、RAW 回退接口和 `POST /event`
- 数据来源同 Mac 版：`%USERPROFILE%\.claude\projects` / `%USERPROFILE%\.codex\sessions`
  的 JSONL 日志 + 各自官方用量接口（凭据读
  `%USERPROFILE%\.claude\.credentials.json` 和 `%USERPROFILE%\.codex\auth.json`，
  token 只发给各自官方 API）
- 音乐页读系统级 Now Playing（WinRT `GlobalSystemMediaTransportControlsSessionManager`，
  Spotify / 浏览器 / 本地播放器都能识别）；网速取物理网卡（以太网/WiFi）字节计数，
  4Hz 采样，排除 VPN/虚拟网卡
- Codex 桌宠读取官方 ChatGPT/Codex 桌面程序当前选择的 avatar，根据工作状态切换动画，
  并把同一套 GIF 和 RGB565 帧包同步给 ESP；读取失败时回退内置默认宠物
- Codex 生命周期每 250ms 最多读取一次最新日志尾部，完整日志扫描放在后台；额度每 60 秒刷新
- 自动发现或手动填写 ESP 地址后，会按访问 ESP 的实际路由选择本机 Wi-Fi 地址，立即把
  `IP:8765` 写回 ESP，并等待 ESP 反向连接确认；不会误用 Tailscale、ZeroTier 或 VMware 地址

平台差异：

- 无固件刷写入口（刷写请用网页版刷写工具）
- Windows 使用 WinForms、WinRT 和 ImageSharp 实现相同功能

## 构建 / 运行

开发和发布需要 [.NET 8 SDK](https://dotnet.microsoft.com/download/dotnet/8.0)；
发布出的单文件可直接在 Windows 10 19041+ / Windows 11 运行，无需安装 .NET：

```powershell
cd windows-app\AIClockBridge
dotnet run                # 前台运行（托盘出现小电脑图标）
dotnet publish -c Release
# 产物在 bin\Release\net8.0-windows10.0.19041.0\win-x64\publish\AIClockBridge.exe
```

首次启动 Windows 会弹防火墙授权（HTTP 服务监听 0.0.0.0:8765，设备要从局域网访问，
请选择允许“专用网络”。如果设备可访问但桥接未回连，程序可以在用户确认和 Windows UAC
授权后，自动添加仅允许本地子网访问 TCP 8765 的入站规则并重试配对。

**开机自启**：`Win+R` → `shell:startup` → 把 `AIClockBridge.exe` 的快捷方式放进去。

**Hooks 实时状态**（可选，同主 README §7）：Claude Code / Codex 的 hooks 往
`http://127.0.0.1:8765/event` POST 事件即可，Windows 下 curl 自带。

## 验证

```powershell
dotnet test ..\AIClockBridge.Tests\AIClockBridge.Tests.csproj
curl.exe -s http://localhost:8765/status | python -m json.tool
curl.exe -s http://localhost:8765/snapshot | python -m json.tool
```

macOS 交叉验证已通过纯逻辑单元测试、Windows 目标编译和 `win-x64` Release publish。
官方桌宠安装路径、WinRT 音乐源和 ESP 五页面仍必须在真实 Windows 机器上做最终验收。

配置持久化在 `%APPDATA%\AIClockBridge\settings.json`（设备地址等）。

## 代码结构

| 文件 | 对应 Mac 版 | 说明 |
|---|---|---|
| `Program.cs` | `main.swift` | 入口 + 路由表 + 被动发现 |
| `TrayAppContext.cs` | `MenuBarController.swift` | 托盘图标 + 控制菜单 |
| `MirrorForm.cs` | `MirrorPopover.swift` | 480×272 屏幕镜像弹窗 |
| `CodexDesktopPetSource.cs` | `CodexDesktopPetSource.swift` | 官方 avatar / ASAR / 状态动画同步 |
| `SpriteFramePackage.cs` | `SpriteFramePackage.swift` | ESP RGB565 动画帧包 |
| `StatusService.cs` | `StatusReader.swift` | JSONL 日志扫描 + hook 事件 |
| `UsageFetcher.cs` | `UsageFetcher.swift` | 官方额度接口 |
| `NetSpeedMonitor.cs` | `NetSpeedMonitor.swift` | 4Hz 网速采样环 |
| `NowPlayingMonitor.cs` | `NowPlayingMonitor.swift` | 系统 Now Playing + 封面/文字条 RGB565 |
| `DeviceClient.cs` | `DeviceClient.swift` | 设备 HTTP API + 自动配对/子网扫描 |
| `MiniHttpServer.cs` | `HTTPServer.swift` | 0.0.0.0:8765 极简 HTTP 服务 |
| `Rgb565.cs` | （MirrorPopover 内联） | RGB565 大端编解码 |

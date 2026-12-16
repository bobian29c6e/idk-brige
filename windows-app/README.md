# AIClockBridge for Windows

`mac-app/` 菜单栏桥接的 Windows 移植版：同一套功能、同一套设备协议（固件感知不到
桥接跑在哪个系统上），以系统托盘图标形式常驻。

功能与 Mac 版一致：

- **左键托盘图标** → Codex 的 480×272 屏幕镜像和亮度控制
- **右键托盘图标** → Codex 额度、设备状态、已连接设备、自动查找并配对、设置设备地址、
  把本机设为设备桥接、桥接服务地址和退出
- 本地 HTTP 服务 `0.0.0.0:8765`：`/status`、`/snapshot` 和 `POST /event`
- Codex 状态、tokens 和额度继续从本机记录与官方用量接口读取。
- 已移除网速、音乐页面及其后台采集、下载和 HTTP 接口；只支持 `codex` 模式。
- Codex 桌宠读取官方 ChatGPT/Codex 桌面程序当前选择的 avatar，根据工作状态切换动画，
  并把同一套 GIF 和 RGB565 帧包同步给 ESP；读取失败时回退内置默认宠物
- Codex 生命周期每 250ms 最多读取一次最新日志尾部，完整日志扫描放在后台；额度每 60 秒刷新
- 自动发现或手动填写 ESP 地址后，会按访问 ESP 的实际路由选择本机 Wi-Fi 地址，立即把
  `IP:8765` 写回 ESP，并等待 ESP 反向连接确认；不会误用 Tailscale、ZeroTier 或 VMware 地址

设备绑定与状态恢复：

- 手动地址（含 `http://IP:port`）不被发现结果覆盖；旧配置没有手动／自动标记时也先保护。点击“自动查找并配对”会显式恢复自动选择，保留 DHCP 换地址后的自动恢复。
- 右键打开“已连接设备”，查看最近 15 秒内发起请求的已验证设备数量。子菜单列出本次运行期间识别过的设备、离线时长和当前控制目标。点击地址可锁定控制目标。设备按 IP 区分，换 IP 后可能同时保留旧地址。
- /watch/status 提供只读手表状态。可选推送配置使用与 Mac 相同的字段，保存到 %APPDATA%\AIClockBridge\watch-push.json，私钥路径使用 Windows 路径。通过 /watch/push/status 查看配置状态，使用 POST /watch/push/register 注册。
- 多板轮询分别记时；宠物同步按设备缓存，整次 GIF／帧包上传固定目标，切换设备后的旧查询响应会丢弃。
- 生命周期以当前 Windows Session 内存活的 `codex` 进程最早启动时间为边界。明确开始的任务不会因 45 秒静默被判为空闲；45 秒只用于无生命周期标记的日志。进程退出后清除 live 状态和生命周期缓存。
- 日志没有可靠的所属 PID：同一进程运行期间缺少结束标记的孤儿仍可能显示 working。进程信息读取失败视为未知并保留显式状态，不凭任意 TTL 猜测任务结束。

平台差异：

- 无固件刷写入口（刷写请用网页版刷写工具）
- Windows 使用 WinForms 和 ImageSharp 实现相同功能

## 构建 / 运行

开发和发布需要 [.NET 8 SDK](https://dotnet.microsoft.com/download/dotnet/8.0)；
发布出的单文件可直接在 Windows 10 19041+ / Windows 11 运行，无需安装 .NET：

```powershell
cd windows-app\AIClockBridge
dotnet run                # 前台运行（托盘出现小电脑图标）
dotnet publish -c Release
# 产物在 bin\Release\net8.0-windows10.0.19041.0\win-x64\publish\AIClockBridge.exe
```

首次双击 exe，点击“连接设备”，再接受 Windows 管理员授权即可。程序在启动 HTTP
监听前检查网络权限，通过同一个 exe 的临时提权进程调用 Windows 原生防火墙接口：
仅清理当前 exe 与 TCP 8765 冲突的本地入站阻止规则，并添加限定当前 exe、本地子网、
TCP 8765 的规则（覆盖专用、公用和域网络）。不关闭防火墙，不更改 Wi-Fi 网络类型。
规则核查通过后，普通权限主进程才启动服务并自动查找、配对设备；收到 ESP 回连才显示
“桥接成功”。不需要用户运行命令或手动填写防火墙规则。

取消授权时不会启动监听。有效规则仍在时，下次启动不重复授权；移动或重命名 exe 后
会按新路径重新检查。公司策略限制、没有管理员权限或设备网络不通时仍可能无法连接，
此时显示失败提示，不把创建规则当作连接成功。

**开机自启**：`Win+R` → `shell:startup` → 把 `AIClockBridge.exe` 的快捷方式放进去。

**Hooks 实时状态**（可选，同主 README §7）：Codex 的 hooks 往
`http://127.0.0.1:8765/event` POST 事件即可，Windows 下 curl 自带。

## 验证

```powershell
dotnet test ..\AIClockBridge.Tests\AIClockBridge.Tests.csproj
curl.exe -s http://localhost:8765/status | python -m json.tool
curl.exe -s http://localhost:8765/snapshot | python -m json.tool
```

macOS 交叉验证已通过纯逻辑单元测试、Windows 目标编译和 `win-x64` Release publish。
官方桌宠安装路径和 ESP Codex 页面仍必须在真实 Windows 机器上做最终验收。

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
| `DeviceClient.cs` | `DeviceClient.swift` | 设备 HTTP API + 自动配对/子网扫描 |
| `MiniHttpServer.cs` | `HTTPServer.swift` | 0.0.0.0:8765 极简 HTTP 服务 |
| `Rgb565.cs` | （MirrorPopover 内联） | RGB565 大端编解码 |

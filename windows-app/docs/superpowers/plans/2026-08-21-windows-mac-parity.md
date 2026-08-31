# Windows 与 Mac 桥接功能对齐 Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** 让 Windows 桥接程序在协议、状态、额度、桌宠、音乐、网速、菜单和镜像方面与当前 Mac 版本一致。

**Architecture:** 保留 Windows 原生 C#/WinForms 实现，以 Mac 的数据契约和展示规则为基准。将协议组合、展示换算、Codex 资源发现和帧包编码拆成可独立测试的组件，再接入现有服务和 UI。

**Tech Stack:** .NET 8、WinForms、WinRT、System.Text.Json、ImageSharp、xUnit

**Spec:** `windows-app/docs/superpowers/specs/2026-08-21-windows-mac-parity-design.md`

## Global Constraints

- 只修改 `windows-app/`。
- Windows 10 19041+ / Windows 11，.NET 8。
- HTTP 和设备 JSON 必须兼容当前固件及 Mac 桥接。
- 官方 Codex 宠物读取失败时必须回退默认资源。
- 所有完成声明必须有 Windows 构建或明确标注尚未实机验证。

---

### Task 1: 测试工程和协议快照

**Files:**
- Create: `windows-app/AIClockBridge.Tests/AIClockBridge.Tests.csproj`
- Create: `windows-app/AIClockBridge.Tests/BridgeSnapshotTests.cs`
- Create: `windows-app/AIClockBridge/BridgeSnapshot.cs`
- Modify: `windows-app/AIClockBridge/Program.cs`

- [x] 添加失败测试，验证状态、网速和音乐只按请求模式嵌套。
- [x] 运行测试确认缺少 `BridgeSnapshot` 而失败。
- [x] 实现组合器及 `/snapshot*` 路由。
- [x] 运行测试确认通过。

### Task 2: 状态、额度和展示规则

**Files:**
- Modify: `windows-app/AIClockBridge/StatusService.cs`
- Modify: `windows-app/AIClockBridge/UsageFetcher.cs`
- Create: `windows-app/AIClockBridge/Presentation.cs`
- Create: `windows-app/AIClockBridge.Tests/StatusServiceTests.cs`
- Create: `windows-app/AIClockBridge.Tests/PresentationTests.cs`

- [x] 添加失败测试，覆盖 Codex 日志尾部、跨午夜 Token 差值、剩余额度和自适应单位。
- [x] 将完整扫描改为后台缓存，并增加 250ms 尾部生命周期探测。
- [x] 将额度自动刷新改为 60 秒，展示层统一使用剩余额度。
- [x] 运行状态和展示测试。

### Task 3: 设备协议和桌宠帧包

**Files:**
- Modify: `windows-app/AIClockBridge/DeviceClient.cs`
- Create: `windows-app/AIClockBridge/SpriteFramePackage.cs`
- Create: `windows-app/AIClockBridge.Tests/DeviceClientTests.cs`
- Create: `windows-app/AIClockBridge.Tests/SpriteFramePackageTests.cs`

- [x] 添加失败测试，覆盖 RGB565 帧包格式。
- [x] 实现独立 LAN HttpClient、`frames_ready`、帧包编码上传和缺帧自动同步。
- [x] 运行设备协议测试。

### Task 4: Windows 官方 Codex 桌宠同步

**Files:**
- Create: `windows-app/AIClockBridge/CodexDesktopPetSource.cs`
- Create: `windows-app/AIClockBridge.Tests/CodexDesktopPetSourceTests.cs`
- Modify: `windows-app/AIClockBridge/Program.cs`
- Modify: `windows-app/AIClockBridge/MirrorForm.cs`

- [x] 添加测试，覆盖配置选择和 ASAR 读取。
- [x] 实现 Windows 安装路径发现、资源读取、动画转换和同步去重。
- [x] 镜像和 ESP 都改用同一官方宠物来源，失败时回退默认 GIF。
- [x] 运行桌宠相关纯逻辑测试。

### Task 5: 音乐与网速

**Files:**
- Modify: `windows-app/AIClockBridge/NowPlayingMonitor.cs`
- Modify: `windows-app/AIClockBridge/NetSpeedMonitor.cs`
- Create: `windows-app/AIClockBridge/MusicAssetCodec.cs`
- Create: `windows-app/AIClockBridge.Tests/MusicAssetCodecTests.cs`
- Create: `windows-app/AIClockBridge.Tests/NetSpeedMonitorTests.cs`

- [x] 添加失败测试，覆盖 RGB565 RLE 和一分钟历史下采样基础逻辑。
- [x] 增加 baseline JPEG、压缩文字资源缓存和对应 HTTP 路由。
- [x] 进入网速页时加载已有历史，不重置曲线。
- [x] 运行音乐和网速纯逻辑测试。

### Task 6: 菜单和 480x272 镜像

**Files:**
- Modify: `windows-app/AIClockBridge/TrayAppContext.cs`
- Modify: `windows-app/AIClockBridge/MirrorForm.cs`
- Create: `windows-app/AIClockBridge.Tests/MenuContractTests.cs`

- [x] 添加失败测试，固定与 Mac 一致的菜单项目。
- [x] 删除 Windows 旧菜单项，对齐剩余额度、Token、音乐、网速和黑色背景布局。
- [x] 增加短暂请求失败容错，不使用红色外围边框。
- [x] 运行 UI 契约测试。

### Task 7: Windows 构建和端到端验收

**Files:**
- Modify: `windows-app/README.md`

- [ ] 在真实 Windows 执行 `dotnet test`。
- [x] 在 macOS 交叉执行 Release `win-x64` publish。
- [ ] 验证 `/status`、`/snapshot*`、音乐资源和 `/event`。
- [ ] 将 ESP 桥接地址切换到 Windows，验证五种页面和官方 Codex 宠物。
- [ ] 更新 README，只记录实际通过的验证结果。

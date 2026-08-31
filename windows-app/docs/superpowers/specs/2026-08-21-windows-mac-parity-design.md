# Windows 与 Mac 桥接功能对齐设计

## 目标

以当前 `mac-app` 为唯一功能基准，使 `windows-app` 对 ESP 暴露相同协议、产生相同状态语义，并提供相同菜单、镜像页面、额度、音乐、网速和 Codex 官方桌宠能力。

## 边界

- 只修改 `windows-app/`。
- 保留 C#、WinForms、WinRT 和 .NET 8，不重写 Mac 或固件。
- Windows 优先读取官方 Codex/ChatGPT 桌面程序当前选择的宠物；无法读取时回退内置默认宠物。
- Windows 特有路径和媒体 API 可以不同，但设备协议、状态语义和用户可见功能必须与 Mac 一致。

## 协议

Windows HTTP 服务补齐 `/snapshot`、`/snapshot/net`、`/snapshot/music`、`/music/cover.jpg` 和 `/music/text.rle`。组合快照与 Mac 使用相同 JSON 结构；ESP 仍可通过 RAW 接口回退。

设备客户端解析 `frames_ready`，支持 RGB565 帧包上传，并在设备丢失帧包时自动恢复。所有 ESP 局域网请求使用禁用代理的独立 `HttpClient`。

## 状态和额度

Codex 生命周期每 250ms 最多探测一次，只读取最新 JSONL 文件尾部 256KB，根据 `task_started`、`task_complete` 和 `turn_aborted` 更新状态。完整日志扫描异步执行，不阻塞 HTTP 请求。

Claude 和 Codex 只显示周剩余额度；用量接口继续提供已使用百分比，展示层统一转换为 `100 - used`。额度每 60 秒自动刷新。Token 按 Mac 相同规则统计并使用 K/M/B 自适应单位。

## 桌宠

新增 Windows Codex 桌面资源发现器，依次检查官方应用的用户配置、全局状态、安装目录和 Electron ASAR 资源，解析当前头像及动画帧。状态映射为 idle、running、waiting 三种视觉状态。读取不到官方资源时使用内置 Codex 默认动画。

桌面镜像和 ESP 使用同一动画来源；上传到 ESP 前转换成 120x120 RGB565 帧包，按资源版本和视觉状态去重同步。

## 音乐和网速

Now Playing 持续后台采集，不因页面切换才刷新。封面输出 baseline JPEG，日文等文字由 Windows 字体渲染成 RGB565 后进行 RLE 压缩。音乐页面切换只改变展示，不重新抓取媒体数据。

网速维持至少一分钟历史。进入网速页时下采样已有历史到 120 点，之后增量滚动，不清空曲线。

## 菜单和镜像

Windows 托盘菜单与当前 Mac 菜单项目一致：两行周额度、设备状态、自动查找并配对、设置设备地址、把本机设为设备桥接、桥接服务地址、退出。

480x272 镜像复用 Mac 的坐标、黑色背景、颜色、剩余额度进度条、重置时间、Token 文案、音乐布局、网速历史和离线提示。一次请求失败不立即清空已显示内容；离线状态由连续失败和最后成功时间共同判定。

## 验证

- Windows 单元测试覆盖组合快照、状态尾部解析、剩余额度、Token 格式、菜单项目、设备协议、帧包、音乐编码和网速历史。
- 在真实 Windows 上执行 `dotnet test` 和 `dotnet publish -c Release -r win-x64 --self-contained false`。
- 启动桥接后验证 8765 全部接口，再让 ESP 指向 Windows 地址，实测五种页面、Codex 官方宠物、额度、状态、音乐和网速。


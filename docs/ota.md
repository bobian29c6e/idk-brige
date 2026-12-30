# OtakuLink 局域网固件升级

## 日常操作

1. Mac 右键点击菜单栏的显示器图标，在「切换设备」中选中目标。Windows 在「已连接设备」中展开目标设备。
2. Bridge 启动时和每 6 小时自动检查一次 GitHub 正式发布，下载并验证签名后保留一份本地缓存。发现新版时，Mac 右键菜单或 Windows 设备子菜单显示「有可用更新」。也可点「检查固件更新…」。检查时不会向 GitHub 提交设备信息。
3. 核对设备和新版本，点「立即更新」。Mac 在右键菜单中显示进度，收起菜单后更新会继续，随时可以再次打开查看。断网时仍可使用已验证的缓存，电脑和设备需在局域网内互通。Windows 仍提供「高级选项 → 从文件更新…」。
4. 首次授权输入 ESP 屏幕的六位数字。保持供电，等到 Mac 菜单显示「更新完成」或 Windows 显示「升级成功，已确认」和新版本。写入达到 100% 后仍需等待重启和自检。
5. Windows 的「高级选项 → 管理升级授权…」可查看电脑密钥短 ID，已授权电脑可撤销自己或其他电脑。每板最多四台。撤销最后一台后需重新配对。配对码 120 秒失效，五次错误锁定五分钟。锁定保存在 RAM。
6. 「下载设备日志」下载近期日志。完整 SD 文件从「查看设备日志」按文件下载。旧版菜单跳到日志文件列表。

Mac 在菜单内处理配对和更新进度，内置 WebKit 离线执行签名检查和传输协议。Windows 需要本机浏览器支持 Web Crypto 与 BigInt，升级页在独立的 127.0.0.1 随机端口提供，约 15 分钟无活动后请重新打开。不要分享升级页地址。日常数据仍走原桥接服务。电脑切换控制目标不会重定向已经打开的升级任务。设备换 IP 后，Bridge 依次核实已知设备的唯一 ID。设备尚未重新出现时，先等待回连，不能通过 IP 猜测升级成功。

「需要首次有线升级」表示设备仍使用旧分区。此时原有 Bridge 功能可继续使用。请勿直接把升级文件写入旧板的 factory 地址。

## 生产与签名

在 ESP-IDF 5.2.5、ESP32-S3、4 MiB Flash 上使用。分区见 [partitions.csv](../firmware/partitions.csv)。每个应用槽 1600 KiB，LittleFS 704 KiB，NVS、PHY 和崩溃记录保持原地址。正式发布应由同一台离线签名主机管理发布历史。保管并离线备份签名密钥和版本记录。严禁把私钥和设备备份提交到仓库。

以下均为维护者命令。先激活 ESP-IDF 环境，再进入 firmware 目录。

```sh
./build-signed.sh
OTA_VERSION=1.0.1+2 ./build-signed.sh
```

第一条生成有线基础版 `build-ota/otakulink_JC4827W543_v1.bin`。第二条独立生成无线验收版 `build-ota-1.0.1+2/otakulink_JC4827W543_v1.bin`。两者代码相同，版本不同。只分发通过构建检查的签名应用。不要分发 unsigned、bootloader、分区表或全片备份。

- 签名私钥默认位于 `~/.otakulink/release.pem`，可用 `OTA_KEY` 指定匹配的私钥。仓库只保存公钥。构建验证 RSA-3072 签名、两端公钥、应用描述、配置以及至少 64 KiB 余量。
- 在 GitHub 仓库 bobian29c6e/idk-brige 的最新正式 Release 中上传签名后的 `otakulink_JC4827W543_v1.bin`，保留文件名。客户端按该附件的 SHA-256 和内置公钥核验，忽略预发布版，版本和构建号都必须高于当前设备。
- 正式发布时追加 `--release`。签名机在 `~/.otakulink/releases` 留存文件，要求语义版本和构建号都递增。更换签名机要同时迁移归档。测试构建不会占用正式发布编号。
- Bridge 在浏览器内用 RSA-PSS 校验，ESP 再由 ESP-IDF 软件签名机制独立验证。产品和布局写入签名覆盖的项目名。未启用硬件 Secure Boot、Flash 加密及 eFuse 防回退。物理写入者仍可改写设备。
- 传输使用 HTTP，不提供内容保密。使用 Protocomm Security 2 的 SRP6a 底层原语，应用层使用自定义二进制和 JSON 协议。配对码不离开两端。长期密钥源自通过双向证明的会话密钥，保存在 Keychain、DPAPI 和设备 NVS。升级页在本机使用密钥计算请求认证码。仅在可信电脑和局域网中使用。

## 首次 USB 迁移与救援

仅适用于原始 de2d462 分区、项目名 otakulink_bridge 的未加密 4 MiB 板。首次迁移改写 bootloader 与分区表，必须有稳定供电和可用 USB 恢复环境。先结束原通信长测，核对设备 MAC 与 USB 路径。记录原有版本、Wi-Fi、亮度、桥接地址、桌宠及 SD 日志。不要同时打开串口监视器。

在 firmware 下准备独立环境，以下命令不会访问设备。

```sh
python3.13 -m venv "$HOME/.otakulink/migration"
PY="$HOME/.otakulink/migration/bin/python"
"$PY" -m pip install -r tools/ota-requirements.txt
"$PY" -B tests/host/check_migration.py
```

设置 PORT、MAC、BACKUP 为复核后的串口、冒号分隔的芯片 MAC、仓库外全新目录。即使只做备份，进入串口下载模式也会重启板子。

```sh
"$PY" tools/migrate_ota.py --port "$PORT" --mac "$MAC" --backup "$BACKUP" --apply
```

省略 `--apply` 只执行双读、备份和预检。正式执行需另选全新目录。工具会复核芯片、容量、旧分区、原应用、备份 SHA-256、新分区和签名。存档含明文配置，按敏感数据保管。LittleFS 无法读取、含未知文件或旧桌宠放不下时，写入前停止并保留导出文件。首次迁移不自动将超大旧文件移至 SD。运行后日常更新在 Flash 空间不足时自动尝试 SD 卡的 otakulink-pets 目录，缺卡保留原资源。重新插卡后重启挂载。

工具写后逐段读回，并比对未改动的 NVS、PHY 和 coredump。核对设备重新上线、显示、亮度、原桌宠、日志、`/api/info` 与 `/api/ota/status` 后再开始无线验收。首次迁移失败且确认需要恢复原始快照时，使用相同 MAC 和同一备份目录。恢复会覆盖备份之后的所有板载 Flash 变更。

```sh
"$PY" tools/migrate_ota.py --port "$PORT" --mac "$MAC" --backup "$BACKUP" --restore
```

## 开发测试

```sh
sh tests/host/run.sh
python3 tests/host/check_ota.py
OTA_BROWSER=1 python3 tests/host/check_ota.py
"$PY" -B tests/host/check_migration.py
(cd ../mac-app && swift test)
(cd ../windows-app && dotnet test AIClockBridge.Tests)
```

OTA 联测需要 Node.js、CMake、C 编译器以及 IDF 源码。浏览器验收另需本地可加载的 playwright 和 Chrome。可通过 OTA_TEST_BIN 指定高于 1.0.0+1 的候选文件。测试使用实际页面、IDF SRP 和 mbedTLS、生产认证与写入逻辑。Flash、串口、NVS、设备重启、看门狗、HTTP 中转及密钥库在跨端模拟中由测试替身承担，另有两端独立回环服务器测试。

每次 POST 包含最多 32 KiB 固件。ESP 在 PSRAM 暂存一个请求，按 4 KiB 读写。上传认证覆盖一次性挑战、动作、偏移、总长度、全文件 SHA-256 和本块内容。最后一条空数据块为独立提交。断网或取消未提交任务后原固件继续运行，重新上传从零开始。试运行确认依赖本地启动、LCD 首帧和桥接任务启动，不要求路由器、桌面服务和 SD 卡在线。

实机顺序为先迁移 .168，Mac 和 Windows 各用不同递增版本升级，测试断网、断电、故障固件和自检回滚，再连续升级 20 次并记录内存与配置，升级后持续运行 24 小时。全部通过后再迁移对照板 .11，交叉核对两块设备的唯一 ID 和版本。

参考乐鑫 [OTA 与回滚](https://docs.espressif.com/projects/esp-idf/en/v5.2.5/esp32s3/api-reference/system/ota.html)、[软件签名验证](https://docs.espressif.com/projects/esp-idf/en/v5.2.5/esp32s3/security/secure-boot-v2.html)、[Protocomm](https://docs.espressif.com/projects/esp-idf/en/v5.2.5/esp32s3/api-reference/provisioning/protocomm.html)。

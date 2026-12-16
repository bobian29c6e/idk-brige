using System.Text;
using System.Text.Json;
using System.Diagnostics;
using System.ComponentModel;

namespace AIClockBridge;

// Entry point. Runs tray-only (no main window) and starts the /status HTTP
// server that the ESP32-S3 display polls — the same endpoints and JSON shapes as
// the Mac app, so the firmware can't tell which OS the bridge runs on.
// Headless smoke test for the petdex -> GIF -> device pipeline (same code the
// pet picker window uses): AIClockBridge --test-pet <slug> codex <host>
static class Program
{
    internal const int Port = 8765;

    [STAThread]
    static void Main(string[] args)
    {
        if (args.Length == 1 && args[0] == "--configure-network")
        {
            try { FirewallSetup.Configure(); }
            catch (Exception e)
            {
                MessageBox.Show(e.Message, "无法配置设备连接", MessageBoxButtons.OK, MessageBoxIcon.Warning);
                Environment.ExitCode = 1;
            }
            return;
        }
        if (args.Length >= 3 && args[0] == "--test-pet")
        {
            Environment.Exit(TestPet(args).GetAwaiter().GetResult());
            return;
        }

        ApplicationConfiguration.Initialize();

        using var instance = new Mutex(true, @"Local\OtakuLinkAIClockBridge", out var firstInstance);
        if (!firstInstance)
        {
            MessageBox.Show("Bridge 已在运行，请点击任务栏右侧的 Bridge 图标。", "AI Clock Bridge");
            return;
        }
        if (!EnsureNetworkAccess()) return;

        using var service = new StatusService();
        var usage = new UsageFetcher();
        service.Usage = usage;
        byte[] StatusPayload() => service.Snapshot().ToJson();
        var watch = new WatchPushService(Path.Combine(
            Environment.GetFolderPath(Environment.SpecialFolder.ApplicationData), "AIClockBridge"));
        using var watchTimer = watch.Configured ? new System.Threading.Timer(
            state => { _ = watch.Observe(service.Snapshot().Codex, DateTime.UtcNow); },
            null, TimeSpan.FromSeconds(2), TimeSpan.FromSeconds(2)) : null;
        using var server = new MiniHttpServer(Port,
            routes: new()
            {
                ["/watch/status"] = () => service.Snapshot().ToJson(watch: true),
                ["/watch/push/status"] = watch.Diagnostics,
                ["/"] = StatusPayload,
                ["/status"] = StatusPayload,
                ["/snapshot"] = StatusPayload,
            },
            postRoutes: new()
            {
                ["/watch/push/register"] = watch.Register,
                // Codex hooks push lifecycle events here (README §7).
                ["/event"] = body =>
                {
                    try
                    {
                        using var doc = JsonDocument.Parse(body);
                        var root = doc.RootElement;
                        if (root.TryGetProperty("agent", out var agent)
                            && root.TryGetProperty("event", out var ev)
                            && agent.ValueKind == JsonValueKind.String
                            && ev.ValueKind == JsonValueKind.String)
                        {
                            string message = null;
                            if (root.TryGetProperty("message", out var msg)
                                && msg.ValueKind == JsonValueKind.String)
                                message = msg.GetString();
                            service.RecordEvent(agent.GetString(), ev.GetString(), message);
                            return Encoding.UTF8.GetBytes("{\"ok\":true}");
                        }
                    }
                    catch
                    {
                        // malformed body
                    }
                    return Encoding.UTF8.GetBytes("{\"ok\":false}");
                },
            });
        // Passive discovery: the clock polls us, so its source IP identifies it.
        // Track polls per board; only automatic selection may follow a new address.
        server.OnRequest = DeviceClient.ObservePoll;
        // Active fallback for when the passive route can't fire at all (fresh /
        // erased device knows no bridge host, so it never polls anyone): if the
        // device stays silent, find it ourselves and hand it our address.
        using var pairingWatchdog = new System.Threading.Timer(
            state => { _ = DeviceClient.HealPairingIfNeeded(Port); }, null,
            TimeSpan.FromSeconds(5), TimeSpan.FromSeconds(5));
        using var spriteWatchdog = new System.Threading.Timer(
            _ =>
            {
                _ = DeviceClient.SyncMissingSpriteFrames(service.Snapshot);
            }, null,
            TimeSpan.FromSeconds(60), TimeSpan.FromSeconds(60));
        using var codexPetStateTimer = new System.Threading.Timer(_ =>
        {
            if (DeviceClient.Host.Length > 0)
                _ = CodexDesktopPetSyncCoordinator.Shared.Update(service.Snapshot());
        }, null, TimeSpan.FromSeconds(1), TimeSpan.FromSeconds(1));
        _ = Task.Run(async () =>
        {
            await Task.Delay(TimeSpan.FromSeconds(3));
            await DeviceClient.SyncMissingSpriteFrames(service.Snapshot);
        });

        try
        {
            server.Start();
            Console.Error.WriteLine($"[bridge] serving /status on 0.0.0.0:{Port}");
        }
        catch (Exception e)
        {
            Console.Error.WriteLine($"[bridge] failed to bind port {Port}: {e.Message}");
            MessageBox.Show("无法启动设备连接。请退出其他版本的 Bridge 后重试。", "启动失败",
                MessageBoxButtons.OK, MessageBoxIcon.Warning);
            return;
        }

        var context = new TrayAppContext(service, usage, Port);
        usage.StartAutoRefresh();
        Application.Run(context);
    }

    internal static bool EnsureNetworkAccess()
    {
        try
        {
            if (FirewallSetup.IsReady()) return true;
            var connect = new TaskDialogButton("连接设备");
            var choice = TaskDialog.ShowDialog(new TaskDialogPage
            {
                Caption = "AI Clock Bridge",
                Heading = "允许连接局域网设备",
                Text = "首次使用需要 Windows 授权。点击“连接设备”，然后在系统提示中选择“是”。\n\n程序只开放本机与局域网设备的通信，不会关闭防火墙。",
                Buttons = { connect, TaskDialogButton.Cancel },
            });
            if (choice != connect) return false;
            using var helper = Process.Start(new ProcessStartInfo
            {
                FileName = Environment.ProcessPath,
                Arguments = "--configure-network",
                UseShellExecute = true,
                Verb = "runas",
            }) ?? throw new InvalidOperationException("无法启动网络配置。");
            helper.WaitForExit();
            if (helper.ExitCode != 0) return false;
            if (!FirewallSetup.IsReady()) throw new InvalidOperationException("网络配置未生效，请联系电脑管理员。");
            return true;
        }
        catch (Win32Exception e) when (e.NativeErrorCode == 1223)
        {
            MessageBox.Show("未获得授权。需要连接设备时，请重新打开 Bridge。", "已取消连接");
        }
        catch (Exception e)
        {
            MessageBox.Show("无法准备设备连接：" + e.Message, "连接设置失败",
                MessageBoxButtons.OK, MessageBoxIcon.Warning);
        }
        return false;
    }

    static async Task<int> TestPet(string[] args)
    {
        var slug = args[1];
        var slot = args[2];
        if (args.Length >= 4) DeviceClient.SelectManually(args[3]);
        var (w, h) = (120, 120);
        var state = PetdexService.States.First(s => s.Id == "running");
        try
        {
            var pets = await PetdexService.LoadManifest();
            var pet = pets.FirstOrDefault(p => p.Slug == slug);
            if (pet == null)
            {
                Console.WriteLine("manifest load failed or slug not found");
                return 1;
            }
            Console.WriteLine($"pet: {pet.DisplayName} {pet.SpritesheetUrl}");
            using var sheet = await PetdexService.DownloadSpritesheet(pet);
            Console.WriteLine($"sheet: {sheet.Width}x{sheet.Height}");
            var gif = PetdexService.BuildGif(sheet, state, w, h);
            if (gif == null)
            {
                Console.WriteLine("gif build failed");
                return 1;
            }
            Console.WriteLine($"gif: {gif.Length} bytes, uploading to {DeviceClient.Host} slot {slot}...");
            await DeviceClient.UploadGif(gif, slot);
            Console.WriteLine("upload ok");
            return 0;
        }
        catch (Exception e)
        {
            Console.WriteLine($"failed: {e.Message}");
            return 1;
        }
    }
}

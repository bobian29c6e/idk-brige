using System.Diagnostics;
using System.Text;
using System.Text.RegularExpressions;
using SixLabors.ImageSharp;
using SixLabors.ImageSharp.Formats.Gif;
using SixLabors.ImageSharp.PixelFormats;
using SixLabors.ImageSharp.Processing;
using ImageSharpColor = SixLabors.ImageSharp.Color;
using ImageSharpImage = SixLabors.ImageSharp.Image;
using ImageSharpRectangle = SixLabors.ImageSharp.Rectangle;
using ImageSharpSize = SixLabors.ImageSharp.Size;

namespace AIClockBridge;

sealed record CodexPetState(string Id, int Row, int Frames, int DurationMs)
{
    public static readonly CodexPetState Idle = new("idle", 0, 6, 1100);
    public static readonly CodexPetState Running = new("running", 7, 6, 820);
    public static readonly CodexPetState Waiting = new("waiting", 6, 6, 1010);
    public static readonly CodexPetState Failed = new("failed", 5, 8, 1220);
    public static readonly CodexPetState Review = new("review", 8, 6, 1030);
    public static readonly CodexPetState Waving = new("waving", 3, 4, 700);
}

sealed record CodexPetAnimation(string PetId, string StateId, byte[] Gif, byte[] Frames);

class CodexDesktopPetSource
{
    const int FrameWidth = 192;
    const int FrameHeight = 208;
    const int Columns = 8;
    const int Rows = 11;
    static readonly Regex SpriteReference = new(
        "(?:\\.\\./|\\./|/)?(?:webview/assets/|assets/)?[a-z0-9-]+-spritesheet-v[0-9]+-[^\\\"'`)]+\\.webp",
        RegexOptions.Compiled | RegexOptions.IgnoreCase);
    MinimalAsarArchive _archive;
    string _archivePath;
    string _archiveVersion;
    DateTime _nextSearch;

    public virtual string SelectedAvatarId() => CodexPetSettings.SelectedAvatarId();

    public CodexPetState AnimationState(string status, bool needsInput)
    {
        if (needsInput) return CodexPetState.Waving;
        return status switch
        {
            "working" or "running" => CodexPetState.Running,
            "waiting" => CodexPetState.Waiting,
            "waving" => CodexPetState.Waving,
            "failed" or "error" => CodexPetState.Failed,
            "review" or "reviewing" or "thinking" => CodexPetState.Review,
            _ => CodexPetState.Idle,
        };
    }

    public virtual CodexPetAnimation Build(StatusSnapshot snapshot)
    {
        var petId = SelectedAvatarId();
        var state = AnimationState(snapshot.Codex.Status, snapshot.Codex.NeedsInput);
        var archive = Archive();
        using var sheet = LoadSheet(petId, archive);

        var frames = new List<Image<Rgba32>>();
        try
        {
            var count = Math.Min(state.Frames, SpriteFramePackage.MaxFrames);
            for (var index = 0; index < count; index++)
            {
                frames.Add(sheet.Clone(context => context
                    .Crop(new ImageSharpRectangle(index * FrameWidth, state.Row * FrameHeight,
                        FrameWidth, FrameHeight))
                    .Resize(new ResizeOptions
                    {
                        Size = new ImageSharpSize(SpriteFramePackage.Width, SpriteFramePackage.Height),
                        Mode = ResizeMode.Pad,
                        PadColor = ImageSharpColor.Black,
                    })));
            }
            var delayMs = Math.Max(50, state.DurationMs / Math.Max(1, count));
            var package = SpriteFramePackage.Encode(frames, delayMs)
                ?? throw new InvalidDataException("Codex pet frame encoding failed");
            var gif = EncodeGif(frames, delayMs);
            return new CodexPetAnimation(petId, state.Id, gif, package);
        }
        finally
        {
            foreach (var frame in frames) frame.Dispose();
        }
    }

    static Image<Rgba32> LoadSheet(string petId, MinimalAsarArchive archive)
    {
        var first = FindSpritePath(petId, archive);
        // New releases include a one-row preview alongside the full animation.
        var candidates = archive.FilePaths.Where(path =>
            CodexPetSettings.IsSpritePath(petId, path) && path != first);
        foreach (var path in candidates.Prepend(first))
        {
            var bytes = archive.ReadFile(path);
            var size = ImageSharpImage.Identify(bytes);
            if (size.Width >= FrameWidth * Columns && size.Height >= FrameHeight * Rows)
                return ImageSharpImage.Load<Rgba32>(bytes);
        }
        throw new InvalidDataException("Codex pet spritesheet dimensions are invalid");
    }

    MinimalAsarArchive Archive()
    {
        var path = AppAsarPath();
        var version = FileResourceVersion.Token(path);
        if (_archive != null && version == _archiveVersion) return _archive;
        _archive = new MinimalAsarArchive(path);
        _archiveVersion = version;
        return _archive;
    }

    public virtual string ResourceVersion() => FileResourceVersion.Token(AppAsarPath());

    string AppAsarPath()
    {
        if (File.Exists(_archivePath)) return _archivePath;
        if (DateTime.UtcNow >= _nextSearch)
        {
            _nextSearch = DateTime.UtcNow.AddSeconds(30);
            _archivePath = FindAppAsar();
            if (_archivePath != null)
            {
                var webview = Path.Combine(Path.GetDirectoryName(_archivePath)!, "webview.asar");
                if (File.Exists(webview)) _archivePath = webview;
            }
            if (_archivePath != null) return _archivePath;
        }
        throw new FileNotFoundException("未找到 ChatGPT/Codex 官方 app.asar");
    }

    static string FindAppAsar()
    {
        var overridePath = Environment.GetEnvironmentVariable("OTAKULINK_CODEX_APP_ASAR");
        if (File.Exists(overridePath)) return overridePath;
        foreach (var processName in new[] { "ChatGPT", "Codex" })
        {
            try
            {
                foreach (var process in Process.GetProcessesByName(processName))
                {
                    using (process)
                    {
                        var executable = process.MainModule?.FileName;
                        if (executable == null) continue;
                        var candidate = Path.Combine(Path.GetDirectoryName(executable)!, "resources", "app.asar");
                        if (File.Exists(candidate)) return candidate;
                    }
                }
            }
            catch { }
        }

        var local = Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData);
        var candidates = new[]
        {
            Path.Combine(local, "Programs", "ChatGPT", "resources", "app.asar"),
            Path.Combine(local, "Programs", "OpenAI", "ChatGPT", "resources", "app.asar"),
            Path.Combine(local, "Programs", "Codex", "resources", "app.asar"),
        };
        foreach (var candidate in candidates) if (File.Exists(candidate)) return candidate;
        var programFiles = Environment.GetFolderPath(Environment.SpecialFolder.ProgramFiles);
        foreach (var root in new[]
        {
            Path.Combine(local, "Programs"),
            Path.Combine(local, "Packages"),
            Path.Combine(programFiles, "ChatGPT"),
            Path.Combine(programFiles, "Codex"),
            Path.Combine(programFiles, "WindowsApps"),
        })
        {
            var found = AppAsarLocator.FindUnder(root);
            if (found != null) return found;
        }
        return null;
    }

    static string FindSpritePath(string avatarId, MinimalAsarArchive archive)
    {
        var paths = archive.FilePaths;
        var direct = CodexPetSettings.DirectSpritePath(avatarId, paths);
        if (direct != null) return direct;

        var existing = new HashSet<string>(paths, StringComparer.Ordinal);
        var discovered = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase);
        foreach (var modulePath in paths.Where(path => path.StartsWith("webview/assets/")
            && Path.GetFileName(path).StartsWith("codex-pet-assets-") && path.EndsWith(".js")))
        {
            var text = Encoding.UTF8.GetString(archive.ReadFile(modulePath));
            foreach (Match match in SpriteReference.Matches(text))
            {
                var path = NormalizeReference(match.Value, modulePath);
                if (!existing.Contains(path)) continue;
                var file = Path.GetFileName(path).ToLowerInvariant();
                foreach (var id in CodexPetSettings.KnownAvatarIds)
                {
                    if (file.StartsWith($"{id}-spritesheet-")) discovered[id] = path;
                    if (discovered.ContainsKey(id)) continue;
                    var start = Math.Max(0, match.Index - 260);
                    var prefix = text[start..match.Index];
                    if (prefix.Contains($"\"{id}\"") || prefix.Contains($"'{id}'")
                        || prefix.Contains($"{id}:") || prefix.Contains($"{id}\":")) discovered[id] = path;
                }
            }
        }
        if (discovered.TryGetValue(avatarId, out var selected)) return selected;
        if (discovered.TryGetValue("codex", out var fallback)) return fallback;
        direct = CodexPetSettings.DirectSpritePath("codex", paths);
        if (direct != null) return direct;
        throw new FileNotFoundException("未找到 Codex 官方宠物 spritesheet");
    }

    static string NormalizeReference(string reference, string modulePath)
    {
        var value = reference.Replace('\\', '/');
        while (value.StartsWith("./")) value = value[2..];
        while (value.StartsWith("../")) value = value[3..];
        value = value.TrimStart('/');
        if (value.StartsWith("webview/assets/")) return value;
        if (value.StartsWith("assets/")) return $"webview/{value}";
        var slash = modulePath.LastIndexOf('/');
        return slash < 0 ? value : $"{modulePath[..slash]}/{value}";
    }

    static byte[] EncodeGif(IReadOnlyList<Image<Rgba32>> frames, int delayMs)
    {
        using var gif = frames[0].Clone();
        while (gif.Frames.Count > 1) gif.Frames.RemoveFrame(1);
        for (var index = 1; index < frames.Count; index++)
            gif.Frames.AddFrame(frames[index].Frames.RootFrame);
        gif.Metadata.GetGifMetadata().RepeatCount = 0;
        foreach (var frame in gif.Frames)
            frame.Metadata.GetGifMetadata().FrameDelay = Math.Max(5, delayMs / 10);
        using var output = new MemoryStream();
        gif.SaveAsGif(output);
        return output.ToArray();
    }
}

sealed class CodexDesktopPetSyncCoordinator
{
    public static readonly CodexDesktopPetSyncCoordinator Shared = new(new CodexDesktopPetSource());
    readonly CodexDesktopPetSource _source;
    readonly object _lock = new();
    string _synced;
    bool _framesReady = true;
    Task _pending = Task.CompletedTask;
    readonly Func<Uri> _device;
    readonly Func<Uri, CodexPetAnimation, Task> _upload;
    CodexPetAnimation _cached;
    DateTime _nextAttempt = DateTime.MinValue;

    internal CodexDesktopPetSyncCoordinator(CodexDesktopPetSource source,
        Func<Uri> device = null, Func<Uri, CodexPetAnimation, Task> upload = null)
    {
        _source = source;
        _device = device ?? (() => DeviceClient.BaseUrl);
        _upload = upload ?? ((target, value) => DeviceClient.UploadAnimation(
            target, value.Gif, value.Frames, "codex"));
    }

    Uri _retryDevice;

    public Task Update(StatusSnapshot snapshot, bool? deviceFramesReady = null, Uri expectedDevice = null)
    {
        var device = _device();
        if (device == null || (expectedDevice != null && device != expectedDevice)) return Task.CompletedTask;
        var petId = _source.SelectedAvatarId();
        var state = _source.AnimationState(snapshot.Codex.Status, snapshot.Codex.NeedsInput);
        string target;
        try { target = $"{device.AbsoluteUri}|{petId}|{state.Id}|{_source.ResourceVersion()}"; }
        catch (Exception error)
        {
            Console.Error.WriteLine($"[pet] 未找到官方 Codex 宠物资源: {error.Message}");
            return Task.CompletedTask;
        }
        lock (_lock)
        {
            if (deviceFramesReady.HasValue) _framesReady = deviceFramesReady.Value;
            if (!_pending.IsCompleted || (_retryDevice == device && DateTime.UtcNow < _nextAttempt) || (_synced == target && _framesReady)) return _pending;
            return _pending = Task.Run(async () =>
            {
                try
                {
                    var animation = await OfficialPetSyncPipeline.Publish(
                        () => _source.Build(snapshot),
                        value =>
                        {
                            lock (_lock) _cached = value;
                        },
                        value => _upload(device, value));
                    lock (_lock)
                    {
                        _synced = target;
                        _framesReady = true;
                    }
                }
                catch (Exception error)
                {
                    Console.Error.WriteLine($"[pet] 官方 Codex 宠物同步失败: {error.Message}");
                    lock (_lock)
                    {
                        _retryDevice = device;
                        _nextAttempt = DateTime.UtcNow.AddSeconds(30);
                    }
                }
            });
        }
    }

    public byte[] Gif(StatusSnapshot snapshot)
    {
        var petId = _source.SelectedAvatarId();
        var state = _source.AnimationState(snapshot.Codex.Status, snapshot.Codex.NeedsInput);
        lock (_lock)
        {
            if (_cached?.PetId == petId && _cached.StateId == state.Id) return _cached.Gif;
        }
        return null;
    }
}

namespace AIClockBridge;

static class FileResourceVersion
{
    public static string Token(string path)
    {
        if (string.IsNullOrWhiteSpace(path) || !File.Exists(path)) return "";
        var info = new FileInfo(path);
        return $"{info.FullName}|{info.Length}|{info.LastWriteTimeUtc.Ticks}";
    }
}

static class AppAsarLocator
{
    public static string FindUnder(string root)
    {
        if (string.IsNullOrWhiteSpace(root) || !Directory.Exists(root)) return null;
        var pending = new Stack<string>();
        pending.Push(root);
        while (pending.Count > 0)
        {
            var directory = pending.Pop();
            try
            {
                foreach (var path in Directory.EnumerateFiles(directory, "app.asar"))
                {
                    if (path.Contains("chatgpt", StringComparison.OrdinalIgnoreCase)
                        || path.Contains("openai", StringComparison.OrdinalIgnoreCase)
                        || path.Contains("codex", StringComparison.OrdinalIgnoreCase)) return path;
                }
            }
            catch { }
            try
            {
                foreach (var child in Directory.EnumerateDirectories(directory))
                    if (!File.GetAttributes(child).HasFlag(FileAttributes.ReparsePoint)) pending.Push(child);
            }
            catch { }
        }
        return null;
    }
}

static class OfficialPetSyncPipeline
{
    public static async Task<T> Publish<T>(Func<T> build, Action<T> cache,
        Func<T, Task> upload)
    {
        var value = build();
        cache(value);
        await upload(value);
        return value;
    }
}

static class ArtworkChange
{
    public static bool ShouldDecode(int artworkHash, int previousHash) =>
        artworkHash != 0 && artworkHash != previousHash;
}

sealed class SingleFlightGate
{
    int _entered;

    public bool TryEnter() => Interlocked.CompareExchange(ref _entered, 1, 0) == 0;
    public void Exit() => Volatile.Write(ref _entered, 0);
}

sealed class LatestFileTracker : IDisposable
{
    readonly string _root;
    readonly string _filter;
    readonly object _lock = new();
    FileSystemWatcher _watcher;
    string _latestPath;
    DateTime _latestWrite = DateTime.MinValue;
    readonly Dictionary<string, DateTime> _observed = new(StringComparer.OrdinalIgnoreCase);
    readonly Dictionary<string, long> _observedLengths = new(StringComparer.OrdinalIgnoreCase);
    bool _scanned;

    public LatestFileTracker(string root, string filter)
    {
        _root = root;
        _filter = filter;
        EnsureWatcher();
    }

    public string LatestPath()
    {
        EnsureWatcher();
        lock (_lock)
        {
            if (_scanned && File.Exists(_latestPath)) return _latestPath;
            ScanLocked();
            return _latestPath;
        }
    }

    public void Observe(string path)
    {
        if (string.IsNullOrWhiteSpace(path) || !File.Exists(path)) return;
        DateTime write;
        long length;
        try
        {
            var info = new FileInfo(path);
            write = info.LastWriteTimeUtc;
            length = info.Length;
        }
        catch { return; }
        Observe(path, write, length);
    }

    internal void ObserveChange(string path)
    {
        long length;
        try { length = new FileInfo(path).Length; }
        catch { return; }
        Observe(path, DateTime.UtcNow, length);
    }

    void Observe(string path, DateTime write, long length)
    {
        lock (_lock)
        {
            if (_observedLengths.TryGetValue(path, out var previousLength)
                && previousLength != length)
                write = DateTime.UtcNow;
            _observedLengths[path] = length;
            if (_observed.TryGetValue(path, out var observed) && observed > write)
                write = observed;
            _observed[path] = write;
            if (write < _latestWrite) return;
            _latestWrite = write;
            _latestPath = path;
        }
    }

    public IReadOnlyList<string> RecentPaths(TimeSpan maxAge) => PathsSince(DateTime.UtcNow - maxAge);

    internal DateTime LastObservedAt(string path)
    {
        lock (_lock) return _observed.TryGetValue(path, out var at) ? at : DateTime.MinValue;
    }

    internal IReadOnlyList<string> PathsSince(DateTime cutoff)
    {
        EnsureWatcher();
        lock (_lock)
        {
            if (!_scanned) ScanLocked();
            return _observed.Where(entry => entry.Value >= cutoff && File.Exists(entry.Key))
                .Select(entry => entry.Key).ToArray();
        }
    }

    void ScanLocked()
    {
        _latestPath = null;
        _latestWrite = DateTime.MinValue;
        _observed.Clear();
        _observedLengths.Clear();
        if (Directory.Exists(_root))
        {
            try
            {
                foreach (var path in Directory.EnumerateFiles(_root, _filter,
                    SearchOption.AllDirectories))
                {
                    DateTime write;
                    long length;
                    try
                    {
                        var info = new FileInfo(path);
                        write = info.LastWriteTimeUtc;
                        length = info.Length;
                    }
                    catch { continue; }
                    _observed[path] = write;
                    _observedLengths[path] = length;
                    if (write < _latestWrite) continue;
                    _latestWrite = write;
                    _latestPath = path;
                }
            }
            catch { }
        }
        _scanned = true;
    }

    void EnsureWatcher()
    {
        lock (_lock)
        {
            if (_watcher != null || !Directory.Exists(_root)) return;
            try
            {
                _watcher = new FileSystemWatcher(_root, _filter)
                {
                    IncludeSubdirectories = true,
                    NotifyFilter = NotifyFilters.FileName | NotifyFilters.CreationTime
                        | NotifyFilters.LastWrite,
                    EnableRaisingEvents = true,
                };
                _watcher.Created += OnChanged;
                _watcher.Changed += OnChanged;
                _watcher.Renamed += OnRenamed;
                _watcher.Error += (_, _) =>
                {
                    lock (_lock) _scanned = false;
                };
            }
            catch
            {
                _watcher?.Dispose();
                _watcher = null;
            }
        }
    }

    void OnChanged(object sender, FileSystemEventArgs args) => ObserveChange(args.FullPath);
    void OnRenamed(object sender, RenamedEventArgs args) => ObserveChange(args.FullPath);

    public void Dispose()
    {
        lock (_lock)
        {
            _watcher?.Dispose();
            _watcher = null;
        }
    }
}

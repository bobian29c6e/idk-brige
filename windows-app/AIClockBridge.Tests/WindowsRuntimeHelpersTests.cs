using Xunit;

namespace AIClockBridge;

public class WindowsRuntimeHelpersTests
{
    [Fact]
    public void FileResourceVersionChangesWhenArchiveChanges()
    {
        var path = Path.GetTempFileName();
        try
        {
            File.WriteAllText(path, "v1");
            var first = FileResourceVersion.Token(path);
            File.WriteAllText(path, "version-two");
            File.SetLastWriteTimeUtc(path, DateTime.UtcNow.AddSeconds(2));

            Assert.NotEqual(first, FileResourceVersion.Token(path));
        }
        finally { File.Delete(path); }
    }

    [Fact]
    public void AppAsarLocatorFindsNestedOfficialArchive()
    {
        var root = Path.Combine(Path.GetTempPath(), $"asar-{Guid.NewGuid():N}");
        var expected = Path.Combine(root, "OpenAI", "ChatGPT", "resources", "app.asar");
        try
        {
            Directory.CreateDirectory(Path.GetDirectoryName(expected)!);
            File.WriteAllText(expected, "asar");

            Assert.Equal(expected, AppAsarLocator.FindUnder(root));
        }
        finally { Directory.Delete(root, true); }
    }

    [Fact]
    public async Task OfficialPetCacheIsPublishedBeforeUploadFailure()
    {
        string cached = null;

        await Assert.ThrowsAsync<IOException>(() => OfficialPetSyncPipeline.Publish(
            () => "official-pet",
            value => cached = value,
            _ => Task.FromException(new IOException("device offline"))));

        Assert.Equal("official-pet", cached);
    }

    [Fact]
    public void ArtworkDecodeOnlyRunsForNewNonEmptyContent()
    {
        Assert.False(ArtworkChange.ShouldDecode(0, 0));
        Assert.False(ArtworkChange.ShouldDecode(42, 42));
        Assert.True(ArtworkChange.ShouldDecode(43, 42));
    }

    [Fact]
    public void SingleFlightGateRejectsReentryUntilExit()
    {
        var gate = new SingleFlightGate();

        Assert.True(gate.TryEnter());
        Assert.False(gate.TryEnter());
        gate.Exit();
        Assert.True(gate.TryEnter());
    }

    [Fact]
    public void LatestFileTrackerSelectsNewestExistingLog()
    {
        var root = Path.Combine(Path.GetTempPath(), $"logs-{Guid.NewGuid():N}");
        try
        {
            Directory.CreateDirectory(root);
            var oldPath = Path.Combine(root, "old.jsonl");
            var newPath = Path.Combine(root, "nested", "new.jsonl");
            Directory.CreateDirectory(Path.GetDirectoryName(newPath)!);
            File.WriteAllText(oldPath, "old");
            File.SetLastWriteTimeUtc(oldPath, DateTime.UtcNow.AddMinutes(-1));
            File.WriteAllText(newPath, "new");

            using var tracker = new LatestFileTracker(root, "*.jsonl");

            Assert.Equal(newPath, tracker.LatestPath());
        }
        finally { Directory.Delete(root, true); }
    }

    [Fact]
    public void LatestFileTrackerKeepsChangeTimeWhenOpenFileMtimeIsStale()
    {
        var root = Path.Combine(Path.GetTempPath(), $"logs-{Guid.NewGuid():N}");
        var path = Path.Combine(root, "session.tmp");
        try
        {
            Directory.CreateDirectory(root);
            File.WriteAllText(path, "initial");
            File.SetLastWriteTimeUtc(path, DateTime.UtcNow.AddMinutes(-5));
            using var tracker = new LatestFileTracker(root, "*.tmp");
            tracker.LatestPath();

            File.AppendAllText(path, "changed");
            File.SetLastWriteTimeUtc(path, DateTime.UtcNow.AddMinutes(-5));
            tracker.Observe(path);

            Assert.Contains(path, tracker.RecentPaths(TimeSpan.FromSeconds(5)));
        }
        finally { Directory.Delete(root, true); }
    }
}

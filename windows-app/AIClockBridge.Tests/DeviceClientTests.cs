using Xunit;

namespace AIClockBridge;

public class DeviceClientTests
{
    [Theory]
    [InlineData(true)]
    [InlineData(false)]
    public async Task AutoPairNeverReplacesConfiguredDeviceWithAnotherBoard(bool configuredOnline)
    {
        var verified = new List<string>();
        var scanned = false;
        var selected = await DeviceClient.FindDevice("192.0.2.10", "192.0.2.11", host =>
        {
            verified.Add(host);
            return Task.FromResult(host == "192.0.2.10" ? configuredOnline : true);
        }, () => { scanned = true; return Task.FromResult("192.0.2.12"); });

        Assert.Equal(configuredOnline ? "192.0.2.10" : null, selected);
        Assert.Equal(new[] { "192.0.2.10" }, verified);
        Assert.False(scanned);
    }

    [Fact]
    public async Task UnconfiguredDeviceCanStillBeDiscovered()
    {
        Assert.Equal("192.0.2.11", await DeviceClient.FindDevice("", "192.0.2.11",
            _ => Task.FromResult(true), () => throw new Exception("unexpected scan")));
        Assert.Equal("192.0.2.12", await DeviceClient.FindDevice("", "192.0.2.11",
            _ => Task.FromResult(false), () => Task.FromResult("192.0.2.12")));
    }
    [Theory]
    [InlineData("192.0.2.10:8080")]
    [InlineData("http://192.0.2.10:8080")]
    public async Task SavedAddressKeepsSchemeAndPortDuringVerification(string host)
    {
        using var client = new HttpClient(new UploadHandler(uri =>
            Assert.Equal(new Uri("http://192.0.2.10:8080/api/info"), uri)));
        var selected = await DeviceClient.FindDevice(host, "192.0.2.11",
            address => DeviceClient.VerifyDevice(address, client: client),
            () => throw new Exception("unexpected scan"));
        Assert.Equal(host, selected);
    }

    [Fact]
    public async Task AutomaticBindingsFollowDhcpAndExplicitDiscoveryUnlocksOldBindings()
    {
        var values = new Dictionary<string, string> { ["device_host"] = "192.0.2.10" };
        var binding = new DeviceBinding(key => values.GetValueOrDefault(key), (key, value) => values[key] = value);
        Assert.True(binding.IsManual); // Legacy saved host, marker missing.
        Assert.False(binding.TryAdopt("192.0.2.11"));
        binding.EnableAutomaticSelection(); // Explicit menu action only, not startup.
        Assert.False(binding.IsManual);
        var found = await DeviceClient.FindDevice(binding.Host, "192.0.2.11",
            host => Task.FromResult(host == "192.0.2.11"), () => throw new Exception("unexpected scan"), binding.IsManual);
        Assert.True(binding.TryAdopt(found));
        Assert.Equal("192.0.2.11", binding.Host);
        Assert.True(binding.TryAdopt("192.0.2.12")); // Later passive DHCP migration.
        binding.SelectManually("192.0.2.20");
        Assert.False(binding.TryAdopt("192.0.2.13")); // Discovery callback begun before manual selection.
        Assert.Equal("192.0.2.20", binding.Host);
        binding.EnableAutomaticSelection();
        Assert.True(binding.TryAdopt("192.0.2.13"));
        Assert.False(binding.IsManual);
    }

    [Fact]
    public async Task PetSwitchResyncsAndBothUploadsKeepTheCapturedDevice()
    {
        var first = new Uri("http://192.0.2.10/");
        var second = new Uri("http://192.0.2.11/");
        var selected = first;
        var sent = new List<Uri>();
        using var client = new HttpClient(new UploadHandler(uri =>
        {
            sent.Add(uri);
            selected = second; // User changes binding after the GIF request.
        }));
        var sync = new CodexDesktopPetSyncCoordinator(new FixturePetSource(), () => selected,
            (target, value) => DeviceClient.UploadAnimation(target, value.Gif, value.Frames, "codex", client));
        var snapshot = new StatusSnapshot(new(), new() { Status = "idle" }, 1);

        await sync.Update(snapshot, true);
        Assert.Equal(new[] { new Uri(first, "sprite/codex"), new Uri(first, "sprite/codex/frames") }, sent);
        await sync.Update(snapshot, false, first); // A's delayed /api/info must not start B's sync.
        Assert.Equal(2, sent.Count);
        await sync.Update(snapshot, true); // B already has frames, but from another pet.
        Assert.Equal(4, sent.Count);
        Assert.All(sent.Skip(2), uri => Assert.Equal(second.Host, uri.Host));
        await sync.Update(snapshot, true);
        Assert.Equal(4, sent.Count); // Same device and state still deduplicate.
    }

    [Fact]
    public void AnotherBoardsPollNeitherDisconnectsNorHealsSelectedDevice()
    {
        var polls = new DevicePollHistory();
        var now = DateTime.UtcNow;
        polls.Observe("A", now);
        polls.Observe("B", now.AddSeconds(1));
        Assert.Equal(now, polls.LastPollAt("A"));
        Assert.True(now.AddSeconds(1) - polls.LastPollAt("A") <= TimeSpan.FromSeconds(10));
        polls.Observe("B", now.AddMinutes(4));
        Assert.True(now.AddMinutes(4) - polls.LastPollAt("A") > TimeSpan.FromMinutes(3));
        Assert.Equal(DateTime.MinValue, polls.LastPollAt("unknown"));
        polls.Observe("A", now.AddSeconds(-1)); // Late concurrent callback cannot move time backwards.
        Assert.Equal(now, polls.LastPollAt("A"));
    }

    sealed class UploadHandler(Action<Uri> sent) : HttpMessageHandler
    {
        protected override Task<HttpResponseMessage> SendAsync(HttpRequestMessage request, CancellationToken ct)
        {
            sent(request.RequestUri);
            return Task.FromResult(new HttpResponseMessage(System.Net.HttpStatusCode.OK)
            { Content = new StringContent("{\"mode\":\"codex\",\"sprite_rev\":1}") });
        }
    }

    sealed class FixturePetSource : CodexDesktopPetSource
    {
        public override string SelectedAvatarId() => "codex";
        public override string ResourceVersion() => "fixture";
        public override CodexPetAnimation Build(StatusSnapshot snapshot) =>
            new("codex", "idle", new byte[] { 1 }, new byte[] { 2 });
    }
}

using Xunit;

namespace AIClockBridge;

public class FirewallSetupTests
{
    const string Exe = @"C:\Users\test\Bridge.exe";
    static FirewallRule Allow => new(FirewallSetup.RuleName, Exe, true, 1, 7, 1, 6, "8765", "LocalSubnet");

    [Fact]
    public void RequiresAppScopedLocalSubnetRuleOnAllProfiles()
    {
        Assert.True(FirewallSetup.RulesReady(new[] { Allow }, Exe));
        Assert.False(FirewallSetup.RulesReady(Array.Empty<FirewallRule>(), Exe));
        foreach (var invalid in new[] { Allow with { Application = "" }, Allow with { Profiles = 2 },
            Allow with { Enabled = false }, Allow with { RemoteAddresses = "*" },
            Allow with { LocalPorts = "*" }, Allow with { Protocol = 17 } })
            Assert.False(FirewallSetup.RulesReady(new[] { invalid }, Exe));
    }

    [Theory]
    [InlineData("*", 6, true)]
    [InlineData("8700-8800", 6, true)]
    [InlineData("80,8765", 6, true)]
    [InlineData("*", 256, true)]
    [InlineData("80", 6, false)]
    [InlineData("8765", 17, false)]
    public void DetectsConflictingBlocksWithoutTouchingUnrelatedPorts(string ports, int protocol, bool blocks)
    {
        var block = Allow with { Name = "Windows generated", Action = 0, LocalPorts = ports, Protocol = protocol, Profiles = 4 };
        Assert.Equal(blocks, FirewallSetup.IsAppBlock(block, Exe.ToLowerInvariant()));
        Assert.Equal(!blocks, FirewallSetup.RulesReady(new[] { Allow, block }, Exe));
        Assert.False(FirewallSetup.IsAppBlock(block with { Application = @"C:\Other.exe" }, Exe));
        Assert.False(FirewallSetup.IsAppBlock(block with { Direction = 2 }, Exe));
    }
}

using Xunit;

namespace AIClockBridge;

public class CodexPetSettingsTests
{
    [Fact]
    public void ReadsOfficialSelectedAvatarFromConfig()
    {
        var config = """
            model = "gpt-5"
            selected-avatar-id = "hoots"
            """;

        Assert.Equal("hoots", CodexPetSettings.SelectedAvatarIdFromConfig(config));
    }

    [Theory]
    [InlineData("selected-avatar-id = \"unknown\"")]
    [InlineData("# selected-avatar-id = \"hoots\"")]
    public void RejectsUnknownOrCommentedAvatar(string config)
    {
        Assert.Null(CodexPetSettings.SelectedAvatarIdFromConfig(config));
    }

    [Fact]
    public void FindsCurrentOfficialSpriteWithoutLegacyAssetModule()
    {
        var paths = new[]
        {
            "webview/assets/codex-spritesheet-v6-a1b2c3.webp",
            "webview/assets/null-signal-spritesheet-v7-z9y8x7.webp",
        };

        Assert.Equal("webview/assets/null-signal-spritesheet-v7-z9y8x7.webp",
            CodexPetSettings.DirectSpritePath("null-signal", paths));
        Assert.Null(CodexPetSettings.DirectSpritePath("hoots", paths));
    }
}

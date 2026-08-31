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
}

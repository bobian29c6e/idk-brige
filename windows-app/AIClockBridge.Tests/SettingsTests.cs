using Xunit;

namespace AIClockBridge;

public class SettingsTests
{
    [Theory]
    [InlineData("same", "same", false)]
    [InlineData("old", "new", true)]
    [InlineData(null, "new", true)]
    public void ValueChangedOnlyWhenPersistenceIsNeeded(string current, string next, bool expected)
    {
        Assert.Equal(expected, Settings.ValueChanged(current, next));
    }
}

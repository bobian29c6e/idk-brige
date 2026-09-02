using Xunit;

namespace AIClockBridge;

public class PresentationTests
{
    [Theory]
    [InlineData(864, "864")]
    [InlineData(17_591, "17.6K")]
    [InlineData(1_240_000, "1.2M")]
    public void CompactTokenCountUsesAdaptiveUnits(int count, string expected)
    {
        Assert.Equal(expected, Presentation.CompactTokenCount(count));
    }

    [Theory]
    [InlineData(17, 83)]
    [InlineData(0, 100)]
    [InlineData(120, 0)]
    [InlineData(-5, 100)]
    public void RemainingQuotaConvertsAndClamps(double used, double expected)
    {
        Assert.Equal(expected, Presentation.RemainingQuotaPercent(used));
    }

    [Fact]
    public void RemainingQuotaPreservesUnknown()
    {
        Assert.Null(Presentation.RemainingQuotaPercent(null));
    }

    [Fact]
    public void QuotaWindowRequiresExplicitDuration()
    {
        Assert.Null(Presentation.QuotaWindow(null));
        Assert.Null(Presentation.QuotaWindow(24 * 3600));
        Assert.Equal("primary", Presentation.QuotaWindow(5 * 3600));
        Assert.Equal("weekly", Presentation.QuotaWindow(7 * 86400));
    }
}

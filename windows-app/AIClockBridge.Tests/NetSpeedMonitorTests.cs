using Xunit;

namespace AIClockBridge;

public class NetSpeedMonitorTests
{
    [Fact]
    public void OneMinuteHistoryDownsamplesAdjacentSamples()
    {
        var input = Enumerable.Range(0, 240)
            .Select(index => new NetSpeedMonitor.Sample(index, index * 2))
            .ToArray();

        var output = NetSpeedMonitor.Downsample(input, 120);

        Assert.Equal(120, output.Length);
        Assert.Equal(0.5, output[0].Rx);
        Assert.Equal(1, output[0].Tx);
        Assert.Equal(238.5, output[^1].Rx);
        Assert.Equal(477, output[^1].Tx);
    }
}

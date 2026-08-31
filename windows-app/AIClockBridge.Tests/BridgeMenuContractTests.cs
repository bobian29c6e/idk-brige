using Xunit;

namespace AIClockBridge;

public class BridgeMenuContractTests
{
    [Fact]
    public void WindowsMenuMatchesCurrentMacCommands()
    {
        Assert.Equal(new[]
        {
            "自动查找并配对设备",
            "设置设备地址…",
            "把本机设为设备桥接",
            "桥接服务地址",
            "退出",
        }, BridgeMenuContract.VisibleCommands);
    }
}

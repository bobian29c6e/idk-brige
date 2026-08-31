using System.Text;
using System.Text.Json.Nodes;

namespace AIClockBridge;

public static class BridgeSnapshot
{
    public static string Compose(string status, string net = null, string music = null)
    {
        JsonObject root;
        try
        {
            root = JsonNode.Parse(status) as JsonObject;
        }
        catch
        {
            return null;
        }
        if (root == null) return null;

        if (ParseObject(net) is { } netObject) root["net"] = netObject;
        if (ParseObject(music) is { } musicObject) root["music"] = musicObject;
        return root.ToJsonString();
    }

    public static byte[] Compose(byte[] status, byte[] net = null, byte[] music = null)
    {
        var json = Compose(Encoding.UTF8.GetString(status),
            net == null ? null : Encoding.UTF8.GetString(net),
            music == null ? null : Encoding.UTF8.GetString(music));
        return json == null ? null : Encoding.UTF8.GetBytes(json);
    }

    static JsonObject ParseObject(string json)
    {
        if (json == null) return null;
        try { return JsonNode.Parse(json) as JsonObject; }
        catch { return null; }
    }
}

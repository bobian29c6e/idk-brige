using System.Runtime.InteropServices;
using System.Runtime.Versioning;

namespace AIClockBridge;

internal record FirewallRule(string Name, string Application, bool Enabled, int Direction,
    int Profiles, int Action, int Protocol, string LocalPorts, string RemoteAddresses);

internal static class FirewallSetup
{
    internal const string RuleName = "AI Clock Bridge (LAN)";
    internal static bool IsAppBlock(FirewallRule rule, string exe) =>
        rule.Enabled && rule.Direction == 1 && rule.Action == 0 && (rule.Profiles & 7) != 0
        && string.Equals(rule.Application, exe, StringComparison.OrdinalIgnoreCase)
        && (rule.Protocol == 256 || (rule.Protocol == 6 && IncludesPort(rule.LocalPorts)));

    static bool IncludesPort(string ports) => string.IsNullOrWhiteSpace(ports)
        || ports.Split(',').Any(part =>
        {
            var range = part.Trim().Split('-');
            return part.Trim() == "*"
                || (range.Length == 1 && int.TryParse(range[0], out var port) && port == 8765)
                || (range.Length == 2 && int.TryParse(range[0], out var first)
                    && int.TryParse(range[1], out var last) && first <= 8765 && last >= 8765);
        });

    internal static bool RulesReady(IEnumerable<FirewallRule> rules, string exe)
    {
        var snapshot = rules.ToArray();
        return !snapshot.Any(rule => IsAppBlock(rule, exe)) && snapshot.Any(rule =>
            rule.Name == RuleName && rule.Enabled && rule.Direction == 1 && rule.Action == 1
            && (rule.Profiles & 7) == 7 && rule.Protocol == 6 && rule.LocalPorts == "8765"
            && string.Equals(rule.Application, exe, StringComparison.OrdinalIgnoreCase)
            && string.Equals(rule.RemoteAddresses, "LocalSubnet", StringComparison.OrdinalIgnoreCase));
    }

    [SupportedOSPlatform("windows")]
    static dynamic Policy() => Activator.CreateInstance(Type.GetTypeFromProgID("HNetCfg.FwPolicy2", true));

    [SupportedOSPlatform("windows")]
    static List<FirewallRule> ReadRules(dynamic policy)
    {
        var result = new List<FirewallRule>();
        dynamic rules = policy.Rules;
        try
        {
            foreach (dynamic rule in rules)
            {
                try
                {
                    int protocol = rule.Protocol;
                    result.Add(new FirewallRule((string)rule.Name, (string)rule.ApplicationName,
                        (bool)rule.Enabled, (int)rule.Direction, (int)rule.Profiles, (int)rule.Action,
                        protocol, protocol is 6 or 17 ? (string)rule.LocalPorts : "*", (string)rule.RemoteAddresses));
                }
                finally { Marshal.ReleaseComObject(rule); }
            }
        }
        finally { Marshal.ReleaseComObject(rules); }
        return result;
    }

    [SupportedOSPlatform("windows")]
    internal static bool IsReady()
    {
        dynamic policy = Policy();
        try
        {
            if ((int)policy.LocalPolicyModifyState != 0) return false;
            return RulesReady(ReadRules(policy), Environment.ProcessPath);
        }
        finally { Marshal.ReleaseComObject(policy); }
    }

    [SupportedOSPlatform("windows")]
    internal static void Configure()
    {
        var exe = Environment.ProcessPath ?? throw new InvalidOperationException("无法确定程序位置");
        dynamic policy = Policy();
        try
        {
            if ((int)policy.LocalPolicyModifyState != 0)
                throw new InvalidOperationException("电脑的安全策略不允许配置局域网连接，请联系管理员。");
            List<FirewallRule> snapshot = ReadRules(policy);
            dynamic rules = policy.Rules;
            try
            {
                // Remove only this executable's conflicting inbound blocks and our own old rule.
                foreach (var old in snapshot.Where(rule => IsAppBlock(rule, exe) || rule.Name == RuleName))
                    rules.Remove(old.Name);
                dynamic rule = Activator.CreateInstance(Type.GetTypeFromProgID("HNetCfg.FWRule", true));
                try
                {
                    rule.Name = RuleName;
                    rule.Description = "OtakuLink Bridge: local subnet TCP 8765 only";
                    rule.ApplicationName = exe;
                    rule.Protocol = 6;
                    rule.LocalPorts = "8765";
                    rule.RemoteAddresses = "LocalSubnet";
                    rule.Direction = 1;
                    rule.Profiles = 7;
                    rule.Action = 1;
                    rule.Enabled = true;
                    rules.Add(rule);
                }
                finally { Marshal.ReleaseComObject(rule); }
            }
            finally { Marshal.ReleaseComObject(rules); }
            if (!RulesReady(ReadRules(policy), exe))
                throw new InvalidOperationException("网络配置未生效，可能受到电脑安全策略限制。");
        }
        finally { Marshal.ReleaseComObject(policy); }
    }
}

namespace AIClockBridge;

public static class Presentation
{
    public static string CompactTokenCount(long count)
    {
        var value = Math.Max(0, count);
        if (value >= 1_000_000) return $"{value / 1_000_000.0:F1}M";
        if (value >= 1_000) return $"{value / 1_000.0:F1}K";
        return value.ToString();
    }

    public static double? RemainingQuotaPercent(double? usedPercent)
    {
        return usedPercent.HasValue
            ? 100 - Math.Clamp(usedPercent.Value, 0, 100)
            : null;
    }

    public static string QuotaWindow(double? seconds)
    {
        if (!seconds.HasValue) return null;
        if (seconds.Value >= 4 * 3600 && seconds.Value <= 6 * 3600) return "primary";
        return seconds.Value >= 2 * 86400 ? "weekly" : null;
    }

    public static string CodexQuotaLabel(double? primaryPct, double? weeklyPct)
    {
        return primaryPct.HasValue ? "5H" : weeklyPct.HasValue ? "WEEK" : "WEEK";
    }
}

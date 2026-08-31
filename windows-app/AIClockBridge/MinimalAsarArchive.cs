using System.Text.Json;

namespace AIClockBridge;

sealed class MinimalAsarArchive
{
    readonly record struct Entry(int Offset, int Size);
    readonly byte[] _data;
    readonly int _dataOffset;
    readonly Dictionary<string, Entry> _entries = new(StringComparer.Ordinal);

    public MinimalAsarArchive(string path) : this(File.ReadAllBytes(path)) { }

    public MinimalAsarArchive(byte[] data)
    {
        if (data.Length < 16) throw new InvalidDataException("ASAR header is incomplete");
        var headerSize = checked((int)ReadUInt32(data, 4));
        var jsonSize = checked((int)ReadUInt32(data, 12));
        if (headerSize < 8 || jsonSize <= 0 || 16 + jsonSize > data.Length
            || 8 + headerSize > data.Length) throw new InvalidDataException("ASAR header is invalid");
        using var document = JsonDocument.Parse(data.AsMemory(16, jsonSize));
        Walk(document.RootElement, "");
        _data = data;
        _dataOffset = 8 + headerSize;
    }

    public IReadOnlyCollection<string> FilePaths => _entries.Keys;

    public byte[] ReadFile(string path)
    {
        if (!_entries.TryGetValue(path, out var entry)) throw new FileNotFoundException(path);
        var start = checked(_dataOffset + entry.Offset);
        var end = checked(start + entry.Size);
        if (start < 0 || end > _data.Length) throw new InvalidDataException("ASAR entry is invalid");
        return _data[start..end];
    }

    void Walk(JsonElement node, string prefix)
    {
        if (!node.TryGetProperty("files", out var files) || files.ValueKind != JsonValueKind.Object) return;
        foreach (var property in files.EnumerateObject())
        {
            var child = property.Value;
            var path = prefix.Length == 0 ? property.Name : $"{prefix}/{property.Name}";
            if (child.TryGetProperty("files", out _))
            {
                Walk(child, path);
                continue;
            }
            if (!child.TryGetProperty("size", out var sizeElement)
                || !sizeElement.TryGetInt32(out var size)
                || !child.TryGetProperty("offset", out var offsetElement)) continue;
            var offset = offsetElement.ValueKind == JsonValueKind.String
                ? int.Parse(offsetElement.GetString()!) : offsetElement.GetInt32();
            _entries[path] = new Entry(offset, size);
        }
    }

    static uint ReadUInt32(byte[] data, int offset) =>
        (uint)(data[offset] | data[offset + 1] << 8 | data[offset + 2] << 16 | data[offset + 3] << 24);
}

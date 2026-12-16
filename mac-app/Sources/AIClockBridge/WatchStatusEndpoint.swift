import Foundation

/// A read-only view of the existing status cache. It never updates ESP pairing
/// or triggers pet uploads, and contains no transcript or account credentials.
enum WatchStatusEndpoint {
    static func data(_ snapshot: Snapshot) -> Data {
        var object = (try? JSONSerialization.jsonObject(with: snapshot.jsonData())) as? [String: Any] ?? [:]
        object["service"] = "aiclock-watch"
        object["version"] = 1
        return (try? JSONSerialization.data(withJSONObject: object)) ?? Data("{}".utf8)
    }
}

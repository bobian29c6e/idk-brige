import Foundation

struct BridgeSnapshot {
    static func compose(status: Data, net: Data? = nil, music: Data? = nil) -> Data? {
        guard var root = try? JSONSerialization.jsonObject(with: status) as? [String: Any] else {
            return nil
        }
        if let net,
           let object = try? JSONSerialization.jsonObject(with: net) as? [String: Any] {
            root["net"] = object
        }
        if let music,
           let object = try? JSONSerialization.jsonObject(with: music) as? [String: Any] {
            root["music"] = object
        }
        return try? JSONSerialization.data(withJSONObject: root)
    }
}

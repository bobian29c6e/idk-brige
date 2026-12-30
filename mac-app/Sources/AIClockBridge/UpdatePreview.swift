import Foundation

// Opt-in for a single launch. Exercise the real signed image and update UI
// against an in-memory device, without creating a network or Keychain session.
final class UpdatePreview {
    static let id = "001122334455"
    private let package: FirmwarePackage
    private var received = 0
    private var committed = false

    init(_ package: FirmwarePackage) { self.package = package }

    func respond(_ path: String, _ body: Data, reply: @escaping (Data) -> Void) {
        var data: [String:Any] = ["device_id":Self.id]
        switch path {
        case "status":
            data["version"] = committed ? package.version : "0.0.0+0"
            data["build"] = committed ? FirmwarePackage.parts(package.version)?.last : 0
            data["state"] = committed ? "success" : "idle"
            data["model"] = "JC4827W543"
            data["layout"] = 1
            data["capacity"] = 1638400
            data["bridge_block_size"] = 32768
            data["retry_upload"] = true
            data["clients"] = [["id":"66687aadf862bd77"]]
        case "key": data["key"] = String(repeating:"00",count:32)
        case "challenge": data["nonce"] = String(repeating:"10",count:32)
        case "cancel": received = 0
        case "upload":
            data["nonce"] = String(repeating:"10",count:32)
            let chunk = body.dropFirst(72)
            if body.count < 72 || !package.bytes.dropFirst(received).starts(with: chunk) {
                data["error"] = "演示数据不匹配"
            } else if chunk.isEmpty {
                committed = received == package.bytes.count
            } else {
                received += chunk.count
            }
            data["received"] = received
        default: data["error"] = "演示不支持此操作"
        }
        let result = (try? JSONSerialization.data(withJSONObject: data)) ?? Data()
        DispatchQueue.main.asyncAfter(deadline: .now() + (path == "upload" ? 0.22 : 0)) { reply(result) }
    }
}

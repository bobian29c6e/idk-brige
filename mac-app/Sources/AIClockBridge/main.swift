import AppKit

// Entry point. Runs as an "accessory" app (menu-bar only, no Dock icon, no main
// window) and starts the /status HTTP server that the ESP32-S3 display polls.
// Headless smoke test for the petdex -> GIF -> device pipeline (same code the
// pet picker window uses): AIClockBridge --test-pet <slug> codex <host>
if CommandLine.arguments.count >= 4, CommandLine.arguments[1] == "--test-pet" {
    let slug = CommandLine.arguments[2]
    let slot = CommandLine.arguments[3]
    if CommandLine.arguments.count >= 5 { DeviceClient.host = CommandLine.arguments[4] }
    let size = (w: 120, h: 120)
    let state = PetdexService.states.first { $0.id == "running" }!
    PetdexService.loadManifest { result in
        guard case let .success(pets) = result, let pet = pets.first(where: { $0.slug == slug }) else {
            print("manifest load failed or slug not found"); exit(1)
        }
        print("pet: \(pet.displayName) \(pet.spritesheetUrl)")
        PetdexService.downloadSpritesheet(pet) { result in
            guard case let .success(sheet) = result else { print("sheet download failed"); exit(1) }
            print("sheet: \(sheet.width)x\(sheet.height)")
            guard let gif = PetdexService.buildGif(sheet: sheet, state: state,
                                                   targetW: size.w, targetH: size.h) else {
                print("gif build failed"); exit(1)
            }
            print("gif: \(gif.count) bytes, uploading to \(DeviceClient.host) slot \(slot)...")
            DeviceClient.uploadGif(gif, slot: slot) { error in
                print(error.map { "upload failed: \($0.localizedDescription)" } ?? "upload ok")
                exit(error == nil ? 0 : 1)
            }
        }
    }
    RunLoop.main.run() // completions land on the main queue; exit() above ends us
    exit(0)
}

let port: UInt16 = 8765
let service = StatusService()
let usage = UsageFetcher()
let watchPush = WatchPushService()
service.usage = usage
func statusPayload() -> Data {
    let snapshot = service.snapshot()
    CodexDesktopPetSyncCoordinator.shared.update(snapshot: snapshot)
    return snapshot.jsonData()
}

let server = HTTPServer(port: port, routes: [
    "/watch/push/status": { watchPush.diagnostics() },
    "/watch/status": { WatchStatusEndpoint.data(service.snapshot()) },
    "/": { service.snapshot().jsonData() },
    "/status": { statusPayload() },
    "/snapshot": { statusPayload() },
], postRoutes: [
    "/watch/push/register": { watchPush.register($0) },
    // Codex hooks push lifecycle events here (see README §7).
    "/event": { body in
        if let obj = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
           let agent = obj["agent"] as? String, let event = obj["event"] as? String {
            service.recordEvent(agent: agent, event: event, message: obj["message"] as? String)
            return Data("{\"ok\":true}".utf8)
        }
        return Data("{\"ok\":false}".utf8)
    },
])
// Observe the same cached state used by the watch, even when no client polls.
Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { _ in
    watchPush.observe(service.snapshot().codex)
}
// Passive discovery: the clock polls us, so its source IP identifies it.
// Remember and adopt it so DHCP address changes heal without manual pairing.
server.onRequest = { path, ip in
    DispatchQueue.main.async { DeviceClient.observePoll(path: path, ip: ip) }
}
// Active fallback for when the passive route can't fire at all (fresh /
// erased device knows no bridge host, so it never polls anyone): if the
// device stays silent, find it ourselves and hand it our address.
Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { _ in
    DeviceClient.healPairingIfNeeded(port: port)
}
Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { _ in
    DeviceClient.syncMissingSpriteFrames { service.snapshot() }
}
DispatchQueue.main.asyncAfter(deadline: .now() + 3) {
    DeviceClient.syncMissingSpriteFrames { service.snapshot() }
}

do {
    try server.start()
    FileHandle.standardError.write(Data("[bridge] serving /status on 0.0.0.0:\(port)\n".utf8))
} catch {
    FileHandle.standardError.write(Data("[bridge] failed to bind port \(port): \(error)\n".utf8))
}

let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let menuBar = MenuBarController(service: service, usage: usage, port: port)
_ = menuBar // retain
usage.startAutoRefresh()
Task { @MainActor in FirmwareFeed.shared.start() }
app.run()

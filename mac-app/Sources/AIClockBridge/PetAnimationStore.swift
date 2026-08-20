import Foundation

enum PetVisualState: String, CaseIterable, Codable {
    case idle
    case working
    case needsInput = "needs_input"

    static func resolve(status: String, needsInput: Bool) -> PetVisualState {
        if needsInput { return .needsInput }
        return status == "working" ? .working : .idle
    }

    var petdexStateID: String {
        switch self {
        case .idle: return "idle"
        case .working: return "running"
        case .needsInput: return "waving"
        }
    }
}

struct PetAnimation {
    let gif: Data
    let frames: Data
}

struct PetSelectionMetadata: Codable {
    let petSlug: String
    let petName: String
    let revision: Int
}

final class PetAnimationStore {
    static let shared = PetAnimationStore()

    private let root: URL
    private let lock = NSLock()

    init(root: URL? = nil) {
        if let root {
            self.root = root
        } else {
            let support = FileManager.default.urls(for: .applicationSupportDirectory,
                                                   in: .userDomainMask).first!
            self.root = support.appendingPathComponent("AIClockBridge/Pets", isDirectory: true)
        }
    }

    func saveSelection(slot: String, petSlug: String, petName: String,
                       animations: [PetVisualState: PetAnimation]) throws {
        guard PetVisualState.allCases.allSatisfy({ animations[$0] != nil }) else {
            throw NSError(domain: "PetAnimationStore", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "桌宠状态动画不完整"])
        }
        lock.lock()
        defer { lock.unlock() }
        let directory = slotDirectory(slot)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let revision = (metadataUnlocked(slot: slot)?.revision ?? 0) + 1
        for state in PetVisualState.allCases {
            let animation = animations[state]!
            try animation.gif.write(to: fileURL(slot: slot, state: state, ext: "gif"),
                                    options: .atomic)
            try animation.frames.write(to: fileURL(slot: slot, state: state, ext: "spr"),
                                       options: .atomic)
        }
        let metadata = PetSelectionMetadata(petSlug: petSlug, petName: petName,
                                            revision: revision)
        try JSONEncoder().encode(metadata).write(to: metadataURL(slot), options: .atomic)
    }

    func animation(slot: String, state: PetVisualState) -> PetAnimation? {
        lock.lock()
        defer { lock.unlock() }
        guard let gif = try? Data(contentsOf: fileURL(slot: slot, state: state, ext: "gif")),
              let frames = try? Data(contentsOf: fileURL(slot: slot, state: state, ext: "spr")) else {
            return nil
        }
        return PetAnimation(gif: gif, frames: frames)
    }

    func metadata(slot: String) -> PetSelectionMetadata? {
        lock.lock()
        defer { lock.unlock() }
        return metadataUnlocked(slot: slot)
    }

    func hasCompleteSelection(slot: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return metadataUnlocked(slot: slot) != nil && PetVisualState.allCases.allSatisfy {
            FileManager.default.fileExists(atPath: fileURL(slot: slot, state: $0, ext: "gif").path) &&
            FileManager.default.fileExists(atPath: fileURL(slot: slot, state: $0, ext: "spr").path)
        }
    }

    private func metadataUnlocked(slot: String) -> PetSelectionMetadata? {
        guard let data = try? Data(contentsOf: metadataURL(slot)) else { return nil }
        return try? JSONDecoder().decode(PetSelectionMetadata.self, from: data)
    }

    private func slotDirectory(_ slot: String) -> URL {
        root.appendingPathComponent(slot, isDirectory: true)
    }

    private func metadataURL(_ slot: String) -> URL {
        slotDirectory(slot).appendingPathComponent("selection.json")
    }

    private func fileURL(slot: String, state: PetVisualState, ext: String) -> URL {
        slotDirectory(slot).appendingPathComponent("\(state.rawValue).\(ext)")
    }
}

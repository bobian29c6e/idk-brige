import Foundation
import XCTest
@testable import AIClockBridge

final class PetAnimationStoreTests: XCTestCase {
    func testVisualStateFollowsAgentStatus() {
        XCTAssertEqual(PetVisualState.resolve(status: "working", needsInput: false), .working)
        XCTAssertEqual(PetVisualState.resolve(status: "working", needsInput: true), .needsInput)
        XCTAssertEqual(PetVisualState.resolve(status: "idle", needsInput: false), .idle)
        XCTAssertEqual(PetVisualState.resolve(status: "offline", needsInput: false), .idle)
        XCTAssertEqual(PetVisualState.working.petdexStateID, "running")
        XCTAssertEqual(PetVisualState.needsInput.petdexStateID, "waving")
    }

    func testSelectionPersistsAllStatesAndIncrementsRevision() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = PetAnimationStore(root: root)
        let animations = Dictionary(uniqueKeysWithValues: PetVisualState.allCases.map {
            ($0, PetAnimation(gif: Data("gif-\($0.rawValue)".utf8),
                              frames: Data("frames-\($0.rawValue)".utf8)))
        })

        try store.saveSelection(slot: "codex", petSlug: "test-pet",
                                petName: "Test Pet", animations: animations)

        XCTAssertEqual(store.metadata(slot: "codex")?.petSlug, "test-pet")
        XCTAssertEqual(store.metadata(slot: "codex")?.revision, 1)
        XCTAssertEqual(store.animation(slot: "codex", state: .working)?.gif,
                       Data("gif-working".utf8))
        XCTAssertTrue(store.hasCompleteSelection(slot: "codex"))

        try store.saveSelection(slot: "codex", petSlug: "test-pet",
                                petName: "Test Pet", animations: animations)
        XCTAssertEqual(store.metadata(slot: "codex")?.revision, 2)
    }
}

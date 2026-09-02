import Foundation

final class PetAnimationCoordinator {
    static let shared = PetAnimationCoordinator()

    private struct Target: Equatable {
        let state: PetVisualState
        let revision: Int
    }

    private let store: PetAnimationStore
    private let lock = NSLock()
    private var desired: [String: Target] = [:]
    private var synced: [String: Target] = [:]
    private var inFlight = Set<String>()

    init(store: PetAnimationStore = .shared) {
        self.store = store
    }

    func update(_ snapshot: Snapshot) {
        update(slot: "claude", status: snapshot.claude.status,
               needsInput: snapshot.claude.needsInput)
        CodexDesktopPetSyncCoordinator.shared.update(snapshot: snapshot)
    }

    func selectionChanged(slot: String) {
        guard slot != "codex" else { return }
        lock.lock()
        synced.removeValue(forKey: slot)
        lock.unlock()
        syncIfNeeded(slot: slot)
    }

    private func update(slot: String, status: String, needsInput: Bool) {
        guard let metadata = store.metadata(slot: slot), store.hasCompleteSelection(slot: slot) else {
            return
        }
        let target = Target(state: .resolve(status: status, needsInput: needsInput),
                            revision: metadata.revision)
        lock.lock()
        desired[slot] = target
        lock.unlock()
        syncIfNeeded(slot: slot)
    }

    private func syncIfNeeded(slot: String) {
        lock.lock()
        guard let target = desired[slot], synced[slot] != target,
              !inFlight.contains(slot) else {
            lock.unlock()
            return
        }
        inFlight.insert(slot)
        lock.unlock()

        guard let animation = store.animation(slot: slot, state: target.state) else {
            lock.lock()
            inFlight.remove(slot)
            lock.unlock()
            return
        }
        DeviceClient.uploadAnimation(animation, slot: slot) { [weak self] error in
            guard let self else { return }
            self.lock.lock()
            self.inFlight.remove(slot)
            if error == nil { self.synced[slot] = target }
            let retry = self.desired[slot] != self.synced[slot]
            self.lock.unlock()
            if retry {
                DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
                    self.syncIfNeeded(slot: slot)
                }
            }
        }
    }
}

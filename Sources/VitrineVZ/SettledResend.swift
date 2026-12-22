import Foundation

/// One delayed send that a pause doesn't lose: if the VM isn't running when the delay ends, the
/// send is owed, and `vmIsRunning` starts a full delay again (the guest's clock stood still).
@MainActor
final class SettledResend {
    enum Step: Equatable { case send, wait, drop }

    private var owed: (() -> Task<Void, Never>)?

    @discardableResult
    func schedule(after delay: TimeInterval, step: @escaping @MainActor () -> Step,
                  send: @escaping @MainActor () -> Void) -> Task<Void, Never> {
        owed = nil
        return Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard let self else { return }
            switch step() {
            case .send: send()
            case .wait: self.owed = { [unowned self] in self.schedule(after: delay, step: step, send: send) }
            case .drop: break
            }
        }
    }

    /// The VM runs (again): an owed send gets its delay once more. Nil when none is owed.
    @discardableResult
    func vmIsRunning() -> Task<Void, Never>? { owed?() }
}

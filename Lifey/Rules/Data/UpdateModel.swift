import Foundation
import Observation
import UIKit

/// State of the rules data update controls.
@MainActor
@Observable
final class UpdateModel {
    enum Phase: Equatable {
        case idle
        case checking
        case upToDate
        case available(UpdateCheck)
        case updating(String)
        case finished
        case failed(String)
    }

    private(set) var phase: Phase = .idle
    /// Bumped after data changes so screens reload what they show.
    private(set) var dataVersion = 0
    private let updater = DataUpdater()
    private var task: Task<Void, Never>?

    var isBusy: Bool {
        switch phase {
        case .checking, .updating: true
        default: false
        }
    }

    func check() {
        guard !isBusy else { return }
        phase = .checking
        task = Task {
            do {
                let result = try await updater.check()
                phase = result.hasUpdate ? .available(result) : .upToDate
            } catch {
                phase = .failed(error.localizedDescription)
            }
        }
    }

    func install(_ check: UpdateCheck) {
        guard !isBusy else { return }
        phase = .updating("Starting…")
        // Lifey may already be keeping the screen awake for the game: put back what was there.
        let wasDisabled = UIApplication.shared.isIdleTimerDisabled
        UIApplication.shared.isIdleTimerDisabled = true
        task = Task {
            defer { UIApplication.shared.isIdleTimerDisabled = wasDisabled }
            do {
                try await updater.update(check) { stage in
                    await self.report(stage)
                }
                dataVersion += 1
                phase = .finished
            } catch is CancellationError {
                phase = .idle
            } catch let error as URLError where error.code == .cancelled {
                phase = .idle
            } catch {
                phase = .failed(error.localizedDescription)
            }
        }
    }

    func cancel() {
        task?.cancel()
        task = nil
    }

    func revert() {
        guard !isBusy else { return }
        task = Task {
            do {
                try await updater.revertToBundled()
                dataVersion += 1
                phase = .idle
            } catch {
                phase = .failed(error.localizedDescription)
            }
        }
    }

    private func report(_ stage: DataUpdater.Stage) {
        switch stage {
        case .downloading(let what): phase = .updating("Downloading \(what)…")
        case .building(let what): phase = .updating("Building \(what)…")
        case .installing: phase = .updating("Installing…")
        }
    }
}

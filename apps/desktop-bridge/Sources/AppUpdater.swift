import Combine
import Observation
import Sparkle
import SwiftUI

/// Single shared Sparkle 2 updater controller for all vzrmcp windows and menus.
@MainActor
@Observable
final class AppUpdater {
    static let shared = AppUpdater()

    private(set) var canCheckForUpdates = false
    private(set) var automaticallyChecksForUpdates = false
    let isConfigured: Bool

    @ObservationIgnored private let controller: SPUStandardUpdaterController?
    @ObservationIgnored private var subscriptions = Set<AnyCancellable>()
    @ObservationIgnored private var started = false

    private init() {
        let hasFeed = (Bundle.main.object(forInfoDictionaryKey: "SUFeedURL") as? String)
            .map { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty } ?? false
        isConfigured = hasFeed

        guard hasFeed else {
            controller = nil
            return
        }

        let updaterController = SPUStandardUpdaterController(
            startingUpdater: false,
            updaterDelegate: nil,
            userDriverDelegate: nil
        )
        controller = updaterController

        updaterController.updater.publisher(for: \.canCheckForUpdates)
            .sink { [weak self] value in
                Task { @MainActor in self?.canCheckForUpdates = value }
            }
            .store(in: &subscriptions)

        updaterController.updater.publisher(for: \.automaticallyChecksForUpdates)
            .sink { [weak self] value in
                Task { @MainActor in self?.automaticallyChecksForUpdates = value }
            }
            .store(in: &subscriptions)
    }

    func start() {
        guard !started,
              let controller,
              !CommandLine.arguments.contains("--snapshot"),
              ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil,
              NSClassFromString("XCTestCase") == nil else { return }
        started = true
        controller.startUpdater()
    }

    func checkForUpdates() {
        guard let controller, canCheckForUpdates else { return }
        controller.checkForUpdates(nil)
    }

    func setAutomaticallyChecksForUpdates(_ enabled: Bool) {
        guard let controller else { return }
        controller.updater.automaticallyChecksForUpdates = enabled
        automaticallyChecksForUpdates = enabled
    }
}

struct CheckForUpdatesButton: View {
    private let updater = AppUpdater.shared

    var body: some View {
        Button("Check for Updates…", action: updater.checkForUpdates)
            .disabled(!updater.isConfigured || !updater.canCheckForUpdates)
    }
}

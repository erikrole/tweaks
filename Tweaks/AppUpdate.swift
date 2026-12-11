import AppKit
import AppUpdater
import AppUpdaterSparkle

@MainActor
enum AppUpdate {
    static var busyReason: @MainActor @Sendable () -> String? = { nil }
    static let updater = StandardSparkleUpdater(busyReason: { busyReason() }, onDeferred: { reason in
        HUD.show(reason, symbol: "arrow.down.circle", duration: 4)
    })
    static let menuTitle = "Check for Updates…"
    nonisolated static let installOnQuitKey = "installUpdatesOnQuit"

    static var currentVersionText: String {
        let short = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? ""
        return build.isEmpty ? "Tweaks \(short)" : "Tweaks \(short) (\(build))"
    }

    static func checkOnLaunch() {
        #if !DEBUG
        guard ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil,
              NSClassFromString("XCTestCase") == nil else { return }
        let bundle = Bundle.main
        if let version = bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String {
            AppUpdater.finishClassicUpgrade(at: bundle.bundleURL, version: version)
        }
        updater.checkOnLaunch()
        #endif
    }

    static func performMenuAction() { updater.checkNow() }
}

import AppKit
import ScreenCaptureKit

private struct RegressionFailure: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

private func require(_ condition: @autoclosure () -> Bool, _ message: String) throws {
    if !condition() { throw RegressionFailure(message: message) }
}

@main
@MainActor
struct PermissionChecks {
    static func permissionInspection() throws {
        var granted = false
        var requests = 0
        var permission = ScreenCapturePermission(preflight: { granted }, request: { requests += 1; return false })
        permission.refresh()
        permission.refresh()
        try require(!permission.isGranted && requests == 0, "Checking status must never request authorization")
        granted = true
        permission.refresh()
        try require(permission.isGranted, "Status must refresh after returning from System Settings")
        permission.authorize()
        try require(requests == 0, "An already authorized app must not prompt again")
        granted = false
        permission.refresh()
        try require(!permission.isGranted, "Revoked access must be reflected")
        permission.captureSucceeded()
        try require(permission.refresh(), "A real capture must override a false legacy preflight result")
        permission.captureDenied()
        try require(!permission.isGranted && !permission.refresh(), "Actual denial must invalidate cached capture access")
    }

    static func permissionRequest() throws {
        var granted = false
        var requests = 0
        var permission = ScreenCapturePermission(preflight: { granted }, request: {
            requests += 1
            granted = true
            return true
        })
        try require(permission.authorize(), "New access must be usable without an unconditional restart")
        try require(permission.isGranted && requests == 1, "Request access exactly once")
        var delayed = ScreenCapturePermission(preflight: { false }, request: { true })
        try require(!delayed.authorize(), "An accepted request is not proof of live process access")
        try require(delayed.requestAccepted && !delayed.isGranted, "Expose the accepted-but-not-active state")
    }

    static func captureGeometry() throws {
        guard let region = CaptureRegion(selection: CGRect(x: 20, y: 30, width: 120, height: 80),
                                         displaySize: CGSize(width: 1440, height: 900), scale: 2) else {
            throw RegressionFailure(message: "Valid Retina region rejected")
        }
        try require(region.sourceRect == CGRect(x: 20, y: 790, width: 120, height: 80),
                    "Convert bottom-left AppKit coordinates to display-local top-left coordinates")
        try require(region.pixelWidth == 240 && region.pixelHeight == 160, "Retain Retina output resolution")
        let clipped = CaptureRegion(selection: CGRect(x: -20, y: 880, width: 80, height: 80),
                                    displaySize: CGSize(width: 1440, height: 900), scale: 1)
        try require(clipped?.sourceRect == CGRect(x: 0, y: 0, width: 60, height: 20),
                    "Clip selections at display boundaries")
        let fractional = CaptureRegion(selection: CGRect(x: 0, y: 0, width: 10.25, height: 5.25),
                                       displaySize: CGSize(width: 100, height: 100), scale: 2)
        try require(fractional?.pixelWidth == 21 && fractional?.pixelHeight == 11,
                    "Fractional point regions must not lose edge pixels")
        try require(CaptureRegion(selection: CGRect(x: 200, y: 0, width: 10, height: 10),
                                  displaySize: CGSize(width: 100, height: 100), scale: 1) == nil,
                    "Reject entirely off-screen selections")
        try require(CaptureRegion(selection: CGRect(x: 0, y: 0, width: 10, height: 10),
                                  displaySize: .zero, scale: 2) == nil, "Reject disconnected display sizes")
    }

    static func withModel(granted: Bool, run: (AppModel) throws -> Void) throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let model = AppModel(historyDirectory: directory,
                             permission: ScreenCapturePermission(preflight: { granted }, request: { false }))
        model.image = NSImage(size: NSSize(width: 100, height: 80))
        model.sourceText = "Unfinished OCR edits"
        model.translatedText = "尚未导出的译文"
        model.addMark(Mark(tool: .rectangle, points: [UnitPoint(x: 0.1, y: 0.2), UnitPoint(x: 0.7, y: 0.8)],
                           colorHex: "E45F3C"))
        try run(model)
    }

    static func deniedCapture() throws {
        try withModel(granted: false) { model in
            let original = model.image
            var selections = 0
            model.beginSelection = { _ in selections += 1 }
            model.capture()
            try require(selections == 1 && model.isBusy, "A false legacy preflight must not block the modern capture API")
            model.captureFailed(NSError(domain: SCStreamErrorDomain,
                                        code: SCStreamError.Code.userDeclined.rawValue))
            try require(!model.isBusy, "Actual permission denial must restore operation")
            try require(model.errorMessage?.contains("屏幕访问") == true, "Offer actionable permission guidance without a blocking sheet")
            try require(model.image === original && model.sourceText == "Unfinished OCR edits" &&
                        model.translatedText == "尚未导出的译文" && model.marks.count == 1 && model.canUndo,
                        "Denied capture must preserve the current document and undo stack")
        }
    }

    static func pendingCapture() throws {
        try withModel(granted: true) { model in
            let original = model.image
            var selections = 0
            model.beginSelection = { translate in
                selections += 1
                assert(translate)
            }
            model.capture(translate: true)
            model.capture()
            try require(selections == 1 && model.isBusy, "Ignore concurrent capture requests")
            try require(model.image === original && model.sourceText == "Unfinished OCR edits" &&
                        model.translatedText == "尚未导出的译文" && model.marks.count == 1,
                        "Keep the document until replacement capture succeeds")
            model.activity = nil
            try require(model.canUndo, "Canceling a selection must retain annotation undo")
        }
    }

    static func captureFailure() throws {
        try withModel(granted: false) { model in
            model.activity = "Capturing"
            model.captureFailed(NSError(domain: SCStreamErrorDomain,
                                        code: SCStreamError.Code.userDeclined.rawValue))
            try require(!model.isBusy && model.errorMessage?.contains("屏幕访问") == true,
                        "Permission failures must surface actionable guidance: busy=\(model.isBusy) " +
                        "help=\(model.showsPermissionHelp) error=\(model.errorMessage ?? "nil")")
            model.showsPermissionHelp = false
            model.activity = "Capturing"
            model.captureFailed(CaptureFailure.displayUnavailable)
            try require(!model.isBusy && !model.showsPermissionHelp &&
                        model.errorMessage?.contains("显示器") == true,
                        "Capture failures must not be mislabeled as cancellation or denial")
            try require(model.sourceText == "Unfinished OCR edits" && model.marks.count == 1,
                        "Capture errors must not erase the document")
            model.errorMessage = nil
            model.activity = "Capturing"
            model.captureFailed(CaptureFailure.timedOut)
            try require(!model.isBusy && !model.showsPermissionHelp &&
                        model.errorMessage?.contains("没有响应") == true,
                        "A hung capture must surface a timeout instead of staying busy forever")
        }
    }

    static func relaunchArguments() throws {
        let path = "/tmp/Chinese 空格 ' $(literal)/汪拍.app"
        let url = URL(fileURLWithPath: path)
        let arguments = ["NookBox"] + AppRelauncher.arguments(parentPID: 123, bundleURL: url)
        let parsed = AppRelauncher.target(from: arguments)
        try require(parsed?.pid == 123 && parsed?.url.path == path, "Preserve the exact bundle path without shell evaluation")
        try require(AppRelauncher.target(from: ["NookBox", AppRelauncher.helperFlag, "0", path]) == nil,
                    "Reject invalid parent process IDs")
        try require(AppRelauncher.target(from: ["NookBox", AppRelauncher.helperFlag, "123", "relative.app"]) == nil,
                    "Reject relative relaunch targets")
        var rejected = false
        do { try AppRelauncher.start(bundleURL: URL(fileURLWithPath: "/tmp/missing-nookbox.app"), parentPID: 123) }
        catch { rejected = true }
        try require(rejected, "Report helper launch errors before terminating the current app")

        let silentArgs = ["NookBox"] + AppRelauncher.silentArguments(parentPID: 456, bundleURL: url)
        let parsedSilent = AppRelauncher.silentTarget(from: silentArgs)
        try require(parsedSilent?.pid == 456 && parsedSilent?.url.path == path,
                    "Preserve exact bundle path for silent idle memory reset")
        try require(AppRelauncher.target(from: silentArgs) == nil,
                    "Silent helper arguments must not match interactive relaunch target")
        try require(AppRelauncher.silentTarget(from: arguments) == nil,
                    "Interactive helper arguments must not match silent relaunch target")
        var silentRejected = false
        do { try AppRelauncher.startSilent(bundleURL: URL(fileURLWithPath: "/tmp/missing-nookbox.app"), parentPID: 456) }
        catch { silentRejected = true }
        try require(silentRejected, "Silent relaunch must validate bundle executable before exit")
    }

    static func silentResetAndMenuBarCollapseStability() throws {
        let highBytes: UInt64 = 64 * 1024 * 1024
        let lowBytes: UInt64 = 32 * 1024 * 1024

        // Below threshold never resets even when locked.
        try require(
            !MemoryReclaimer.shouldPerformSilentMemoryReset(
                footprintBytes: lowBytes,
                hidIdleSeconds: 1200,
                isScreenLockedOrAsleep: true,
                hasActiveNativeMenuBarCollapse: false
            ),
            "Silent reset must not trigger below memory threshold"
        )
        // Awake + expanded: triggers after >= 45s.
        try require(
            !MemoryReclaimer.shouldPerformSilentMemoryReset(
                footprintBytes: highBytes,
                hidIdleSeconds: 30,
                isScreenLockedOrAsleep: false,
                hasActiveNativeMenuBarCollapse: false
            ) && MemoryReclaimer.shouldPerformSilentMemoryReset(
                footprintBytes: highBytes,
                hidIdleSeconds: 45,
                isScreenLockedOrAsleep: false,
                hasActiveNativeMenuBarCollapse: false
            ),
            "Awake expanded session should reset once HID idle reaches 45s"
        )
        // Awake + native menu bar collapsed: must NOT interrupt at 45s or 5 min; only >= 15 min AFK.
        try require(
            !MemoryReclaimer.shouldPerformSilentMemoryReset(
                footprintBytes: highBytes,
                hidIdleSeconds: 60,
                isScreenLockedOrAsleep: false,
                hasActiveNativeMenuBarCollapse: true
            ) && !MemoryReclaimer.shouldPerformSilentMemoryReset(
                footprintBytes: highBytes,
                hidIdleSeconds: 600,
                isScreenLockedOrAsleep: false,
                hasActiveNativeMenuBarCollapse: true
            ) && MemoryReclaimer.shouldPerformSilentMemoryReset(
                footprintBytes: highBytes,
                hidIdleSeconds: 900,
                isScreenLockedOrAsleep: false,
                hasActiveNativeMenuBarCollapse: true
            ),
            "Awake collapsed menu bar must defer silent reset until extended AFK (>= 15 min)"
        )
        // Screen locked/asleep + collapsed: resets silently after 4s debounce.
        try require(
            !MemoryReclaimer.shouldPerformSilentMemoryReset(
                footprintBytes: highBytes,
                hidIdleSeconds: 2,
                isScreenLockedOrAsleep: true,
                hasActiveNativeMenuBarCollapse: true
            ) && MemoryReclaimer.shouldPerformSilentMemoryReset(
                footprintBytes: highBytes,
                hidIdleSeconds: 5,
                isScreenLockedOrAsleep: true,
                hasActiveNativeMenuBarCollapse: true
            ),
            "Locked or sleeping screen should allow silent reset while menu bar is collapsed"
        )

        // Partial timed-out AX scan must preserve unobserved previously hidden apps,
        // while honoring apps explicitly observed on the visible right side.
        let partialResult = MenuBarCollapseState.resolvedHiddenBundlesAfterScan(
            scannedHidden: ["com.app.a"],
            observedBundles: ["com.app.a", "com.app.visible"],
            didTimeOut: true,
            previous: ["com.app.a", "com.app.b", "com.app.visible"],
            preservingPreviousOnEmpty: true
        )
        try require(
            partialResult == ["com.app.a", "com.app.b"],
            "Timed-out scan should preserve unobserved hidden bundles and drop apps observed as visible"
        )

        // Empty AX snapshot while collapsed must preserve previous hidden bundles instead of expanding.
        let emptySnapshot = MenuBarCollapseState.resolvedHiddenBundlesAfterScan(
            scannedHidden: [],
            observedBundles: [],
            didTimeOut: false,
            previous: ["com.app.a", "com.app.b"],
            preservingPreviousOnEmpty: true
        )
        try require(
            emptySnapshot == ["com.app.a", "com.app.b"],
            "Transient empty AX snapshot while collapsed must preserve previously hidden bundles"
        )

        // Clean non-empty AX scan where all icons are on the right clears the hidden list.
        let genuinelyEmpty = MenuBarCollapseState.resolvedHiddenBundlesAfterScan(
            scannedHidden: [],
            observedBundles: ["com.app.visible"],
            didTimeOut: false,
            previous: ["com.app.a"],
            preservingPreviousOnEmpty: true
        )
        try require(
            genuinelyEmpty.isEmpty,
            "Clean scan observing only visible icons should allow clearing hidden bundles"
        )
    }

    static func auditRegressionChecks() throws {
        // Hotkey minus key parsing.
        let cmdMinus = HotkeySettings.parseInput("⌘-")
        let wordCmdMinus = HotkeySettings.parseInput("Command+-")
        let optMinus = HotkeySettings.parseInput("⌥-")
        try require(
            cmdMinus?.key == "-" && cmdMinus?.command == true &&
            wordCmdMinus?.key == "-" && wordCmdMinus?.command == true &&
            optMinus?.key == "-" && optMinus?.option == true,
            "HotkeySettings.parseInput must parse minus key shortcuts (⌘-, Command+-, ⌥-)"
        )

        // APFS case-insensitive filename collision avoidance.
        let dir = URL(fileURLWithPath: "/tmp/organizer-test", isDirectory: true)
        let deduped = DesktopOrganizerLogic.uniqueDestinationURL(
            for: "report.pdf",
            in: dir,
            existingNames: ["Report.pdf"]
        )
        try require(
            deduped.lastPathComponent == "report (2).pdf",
            "uniqueDestinationURL must avoid case-insensitive APFS collisions"
        )

        // Launcher inline 'upper' routes to TextCaseTransformer while preserving VariableNamingStyle.fromCommand.
        try require(
            VariableNamingStyle.fromCommand("const") == .constantCase &&
            VariableNamingStyle.fromCommand("upper") == .constantCase,
            "VariableNamingStyle.fromCommand must preserve const/upper prefixes for VariableNameTransformer"
        )
        let upperParsed = TextCaseTransformer.parseInlineCommand("upper hello world")
        try require(
            upperParsed?.preferred == .uppercase && upperParsed?.input == "hello world",
            "TextCaseTransformer must parse inline 'upper' command"
        )

        // Newly launched apps after collapsing must stay excluded from the native
        // allow-list so they do not pop into the collapsed menu bar on wake/Space switch.
        let allowedAfterNewLaunch = MenuBarCollapseState.allowedBundleIDs(
            runningBundles: ["com.hidden.left", "com.visible.right", "com.newly.launched"],
            hiddenBundles: ["com.hidden.left"],
            ownBundleID: "dev.nookbox.screenshot",
            baselineAllowedBundles: ["com.visible.right", "dev.nookbox.screenshot"]
        )
        try require(
            allowedAfterNewLaunch.contains("com.visible.right") &&
            allowedAfterNewLaunch.contains("dev.nookbox.screenshot") &&
            !allowedAfterNewLaunch.contains("com.hidden.left") &&
            !allowedAfterNewLaunch.contains("com.newly.launched"),
            "Post-collapse newly launched apps must stay hidden until the menu bar is expanded"
        )
    }

    static func main() {
        let checks: [(String, () throws -> Void)] = [
            ("permission_check_is_read_only_and_refreshes", permissionInspection),
            ("permission_request_and_pending_access", permissionRequest),
            ("capture_geometry_and_retina_pixels", captureGeometry),
            ("legacy_preflight_does_not_block_capture_and_denial_preserves_document", deniedCapture),
            ("pending_capture_preserves_document_and_blocks_reentry", pendingCapture),
            ("capture_error_classification_and_recovery", captureFailure),
            ("relaunch_literal_path_and_preflight_failure", relaunchArguments),
            ("silent_reset_and_menu_bar_collapse_stability", silentResetAndMenuBarCollapseStability),
            ("audit_regression_checks", auditRegressionChecks)
        ]
        var failures = 0
        for (name, run) in checks {
            do { try run(); print("PASS \(name)") }
            catch { failures += 1; print("FAIL \(name): \(error.localizedDescription)") }
        }
        print("\(checks.count - failures)/\(checks.count) permission and capture checks passed")
        exit(failures == 0 ? 0 : 1)
    }
}

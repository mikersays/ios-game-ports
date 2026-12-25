import XCTest

/// Answers the questions of the save sync with real touches. Each game's UI
/// test target includes this file. shared/SaveSync/README.md explains the use.
///
/// SAVESYNC_FOLDER names a folder on the Mac that stands in for iCloud.
/// SAVESYNC_TAPS lists the buttons to tap, separated by "|". A last item that
/// starts with "?" only waits for that text.
final class SaveSyncUITests: XCTestCase {
    func testAnswers() throws {
        let settings = ProcessInfo.processInfo.environment
        guard let folder = settings["SAVESYNC_FOLDER"], let taps = settings["SAVESYNC_TAPS"] else {
            throw XCTSkip("Set SAVESYNC_FOLDER and SAVESYNC_TAPS.")
        }
        XCUIDevice.shared.orientation = .landscapeLeft
        let app = XCUIApplication()
        app.launchEnvironment["SAVESYNC_FOLDER"] = folder
        app.launch()
        for name in taps.split(separator: "|").map(String.init) {
            let text = name.hasPrefix("?") ? String(name.dropFirst()) : name
            let kind: XCUIElement.ElementType = name.hasPrefix("?") ? .any : .button
            let match = app.descendants(matching: kind).matching(NSPredicate(format: "label CONTAINS %@", text)).firstMatch
            XCTAssertTrue(match.waitForExistence(timeout: 25), "Missing: \(text)")
            Thread.sleep(forTimeInterval: 1) // The alert finishes its animation.
            let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
            shot.name = text
            shot.lifetime = .keepAlways
            add(shot)
            if kind == .button { match.tap() }
        }
        Thread.sleep(forTimeInterval: 5) // The game starts and the sync settles.
    }
}

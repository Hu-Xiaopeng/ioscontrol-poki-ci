import XCTest
@testable import Poki

/// Launching by name without a live app list: iOS 27 answers nothing to the private install lookup,
/// and a phone-only setup never reaches the computer's app list. A known app's id and the list kept
/// at launch still resolve; an unknown name still does not.
final class LaunchResolutionTests: XCTestCase {
    override func setUp() {
        super.setUp()
        DynamicApps.set([], current: true)
    }

    func testAnExplicitBundleIdResolvesWithoutALiveAppList() {
        XCTAssertEqual(KnownApps.installedLaunchID("com.tencent.xin", isInstalled: { _ in false }),
                       "com.tencent.xin")
    }

    func testAKnownChineseNameResolvesToItsBundleId() {
        XCTAssertEqual(KnownApps.installedLaunchID("微信", isInstalled: { _ in false }),
                       "com.tencent.xin")
        XCTAssertEqual(KnownApps.installedLaunchID("WeChat", isInstalled: { _ in false }),
                       "com.tencent.xin")
    }

    func testANameFromTheListKeptAtLaunchStillResolves() {
        DynamicApps.set([.init(id: "com.example.park", name: "ParkMe", user: true)])
        XCTAssertEqual(KnownApps.installedLaunchID("ParkMe", isInstalled: { _ in false }),
                       "com.example.park")
    }

    func testACurrentListEntryResolvesByItsId() {
        DynamicApps.set([.init(id: "com.example.park", name: "ParkMe", user: true)], current: true)
        XCTAssertEqual(KnownApps.installedLaunchID("com.example.park", isInstalled: { _ in false }),
                       "com.example.park")
    }

    func testAnUnknownNameStaysUnknown() {
        XCTAssertNil(KnownApps.installedLaunchID("Nonesuch", isInstalled: { _ in false }))
        XCTAssertNil(KnownApps.installedLaunchID("", isInstalled: { _ in false }))
    }
}

/// app_list and launch must keep working from the list the app kept at launch when the phone's live
/// list cannot be read (no loopback), instead of answering "not available".
@MainActor
final class InstalledAppsCacheTests: XCTestCase {
    override func setUp() async throws {
        try? FileManager.default.removeItem(at: InstalledApps.cacheFile)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: InstalledApps.cacheFile)
        DynamicApps.set([])
    }

    func testTheKeptListAnswersWhenThePhoneCannotBeReached() async throws {
        let kept = #"[{"id":"com.tencent.xin","name":"微信","bundle_name":"WeChat","type":"User"}]"#
        try FileManager.default.createDirectory(at: InstalledApps.cacheFile.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        try Data(kept.utf8).write(to: InstalledApps.cacheFile)
        // Kept by an earlier run: older than the five minutes that count as current.
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-600)],
                                              ofItemAtPath: InstalledApps.cacheFile.path)

        let apps = InstalledApps()
        apps.phone = { nil }
        let inventory = await apps.list()

        XCTAssertEqual(inventory?.apps.map(\.id), ["com.tencent.xin"])
        XCTAssertEqual(inventory?.fresh, false, "a kept list never claims to be current")
        XCTAssertNotEqual(inventory?.readAt, Date.distantPast, "its age is the file's, not a made-up one")
        // The kept list's id is also what a launch by name resolves to.
        XCTAssertEqual(KnownApps.installedLaunchID("微信", isInstalled: { _ in false }), "com.tencent.xin")
    }
}

import XCTest
@testable import Poki

/// The L0 tools the Huawei capsule drives: they must be in the registration arrays, calendar_query
/// must collapse the duplicates EventKit returns, and music_play must not claim playback it cannot
/// see. These are pure-function tests; the tools themselves need the phone's stores.
final class SceneToolsTests: XCTestCase {

    // MARK: Registration

    func testLocalToolsExposeTheCapsuleTools() {
        let names = Set(LocalTools.all.map(\.name))
        for name in ["clipboard_get", "clipboard_set", "calendar_query",
                     "music_play", "music_control", "music_now_playing"] {
            XCTAssertTrue(names.contains(name), "LocalTools.all is missing \(name)")
        }
    }

    func testPhotoToolsExposeTheGalleryTools() {
        let names = Set(PhotoTools.all.map(\.name))
        for name in ["photo_albums", "photo_search", "photo_thumb", "photo_thumbs",
                     "photo_original", "photo_share", "photo_delete"] {
            XCTAssertTrue(names.contains(name), "PhotoTools.all is missing \(name)")
        }
        let thumbs = PhotoTools.all.first { $0.name == "photo_thumbs" }
        XCTAssertNotNil(thumbs)
        XCTAssertTrue(thumbs?.schemaJSON.contains("\"maxItems\":60") == true,
                      "photo_thumbs must accept a 60-tile first screen")
    }

    func testLinkToolsExposeTheHandoffTools() {
        let names = Set(LinkTools.all.map(\.name))
        for name in ["open_url", "maps_search", "maps_route",
                     "place_call", "sms_compose", "maps_open_route"] {
            XCTAssertTrue(names.contains(name), "LinkTools.all is missing \(name)")
        }
    }

    // MARK: calendar_query de-duplication

    private let start = Date(timeIntervalSince1970: 1_800_000_000)
    private var end: Date { start.addingTimeInterval(1800) }

    private func row(_ id: String, title: String = "Standup", start: Date? = nil,
                     end: Date? = nil, calendar: String = "Work",
                     location: String = "Room A", allDay: Bool = false) -> LocalTools.CalendarEventRow {
        LocalTools.CalendarEventRow(id: id, title: title, start: start ?? self.start,
                                    end: end ?? self.end, calendar: calendar,
                                    location: location, allDay: allDay)
    }

    func testIdenticalRowsFromTwoSourcesCollapse() {
        let result = LocalTools.dedupeCalendarEvents([
            row("E1"), row("E2"), row("E3"),
        ])
        XCTAssertEqual(result.rows.map(\.id), ["E1"])
        XCTAssertEqual(result.duplicatesRemoved, 2)
    }

    func testRepeatedIdentifierCollapsesEvenWhenFieldsDiffer() {
        let result = LocalTools.dedupeCalendarEvents([
            row("E1"),
            row("E1", location: "Room B"),
        ])
        XCTAssertEqual(result.rows.count, 1)
        XCTAssertEqual(result.duplicatesRemoved, 1)
    }

    func testDifferentTimesOrTitlesStaySeparate() {
        let result = LocalTools.dedupeCalendarEvents([
            row("E1"),
            row("E2", start: end),                       // back to back: a legal second event
            row("E3", title: "Review"),                  // same time, other title
            row("E4", allDay: true),                     // same time, other all-day flag
            row("E5", location: "Room B"),               // same time, other place
        ])
        XCTAssertEqual(result.rows.map(\.id), ["E1", "E2", "E3", "E4", "E5"])
        XCTAssertEqual(result.duplicatesRemoved, 0)
    }

    func testDuplicateKeepsFilledIdAndCalendarFields() {
        let result = LocalTools.dedupeCalendarEvents([
            row("", calendar: "Work"),
            row("E9", calendar: ""),
        ])
        XCTAssertEqual(result.rows.count, 1)
        XCTAssertEqual(result.rows[0].id, "E9")
        XCTAssertEqual(result.rows[0].calendar, "Work")
        XCTAssertEqual(result.duplicatesRemoved, 1)
    }

    // MARK: calendar_query window (all-day vs timed)

    /// A date on the phone's own calendar, so these tests hold in any time zone.
    private func local(_ day: Int, _ hour: Int = 0, _ minute: Int = 0) -> Date {
        Calendar.current.date(from: DateComponents(year: 2026, month: 12, day: day,
                                                   hour: hour, minute: minute))!
    }

    private func calendarRow(_ id: String, start: Date, end: Date, allDay: Bool) -> LocalTools.CalendarEventRow {
        LocalTools.CalendarEventRow(id: id, title: "IOSControl验收", start: start, end: end,
                                    calendar: "Work", location: "", allDay: allDay)
    }

    func testTodaysAllDayEventIsInADayQuery() {
        // The query runs at 02:30, after the event's midnight start: it is still today.
        let window = LocalTools.calendarWindow(now: local(5, 2, 30), days: 1)
        let today = calendarRow("A1", start: local(5), end: local(6), allDay: true)
        XCTAssertTrue(LocalTools.calendarEventOverlaps(today, in: window))
    }

    func testTomorrowsAllDayEventIsNotInADayQuery() {
        let window = LocalTools.calendarWindow(now: local(5, 2, 30), days: 1)
        let tomorrow = calendarRow("A2", start: local(6), end: local(7), allDay: true)
        XCTAssertFalse(LocalTools.calendarEventOverlaps(tomorrow, in: window))
    }

    func testAMultiDayAllDayEventIsInTheWindowOnce() {
        let window = LocalTools.calendarWindow(now: local(5, 2, 30), days: 7)
        let span = calendarRow("M1", start: local(4), end: local(8), allDay: true)
        XCTAssertTrue(LocalTools.calendarEventOverlaps(span, in: window))
        // The same event returned twice by EventKit is still one row.
        let copy = calendarRow("M2", start: local(4), end: local(8), allDay: true)
        let deduped = LocalTools.dedupeCalendarEvents([span, copy])
        XCTAssertEqual(deduped.rows.count, 1)
        XCTAssertTrue(LocalTools.calendarEventOverlaps(deduped.rows[0], in: window))
    }

    func testTimedEventsKeepTheirInstantOverlap() {
        let window = LocalTools.calendarWindow(now: local(5, 2, 30), days: 1)
        let ongoing = calendarRow("T1", start: local(4, 23), end: local(5, 10), allDay: false)
        XCTAssertTrue(LocalTools.calendarEventOverlaps(ongoing, in: window))
        let finished = calendarRow("T2", start: local(5, 0), end: local(5, 1), allDay: false)
        XCTAssertFalse(LocalTools.calendarEventOverlaps(finished, in: window))
        let laterToday = calendarRow("T3", start: local(5, 15), end: local(5, 16), allDay: false)
        XCTAssertTrue(LocalTools.calendarEventOverlaps(laterToday, in: window))
    }

    func testAnAllDaySummarySaysAllDayInsteadOfMidnight() {
        XCTAssertEqual(LocalTools.whenText(local(5), allDay: true), "12月5日 全天")
        XCTAssertEqual(LocalTools.whenText(local(5), allDay: false), "12月5日 00:00")
    }

    func testAllDayBoundsUseLocalDaysAndAnExclusiveEnd() {
        let one = LocalTools.allDayBounds(start: local(5, 10), end: local(5, 11))
        XCTAssertEqual(one.start, local(5))
        XCTAssertEqual(one.end, local(6))
        let three = LocalTools.allDayBounds(start: local(5), end: local(7, 9))
        XCTAssertEqual(three.start, local(5))
        XCTAssertEqual(three.end, local(7))
        let noEnd = LocalTools.allDayBounds(start: local(5), end: nil)
        XCTAssertEqual(noEnd.start, local(5))
        XCTAssertEqual(noEnd.end, local(6))
    }

    // MARK: music_play matching and honesty

    func testArtistAndTitleAreReadFromTheChinesePossessive() {
        let plans = LocalTools.musicSearchPlans("周杰伦的晴天")
        XCTAssertEqual(plans, [LocalTools.MusicSearchPlan(title: "晴天", artist: "周杰伦")])
    }

    func testSpacedArtistAndTitleTryBothOrders() {
        let plans = LocalTools.musicSearchPlans("晴天 周杰伦")
        XCTAssertEqual(plans, [
            LocalTools.MusicSearchPlan(title: "周杰伦", artist: "晴天"),
            LocalTools.MusicSearchPlan(title: "晴天", artist: "周杰伦"),
        ])
    }

    func testSingleWordIsOneLooseToken() {
        XCTAssertEqual(LocalTools.musicSearchPlans("晴天"),
                       [LocalTools.MusicSearchPlan(title: "晴天", artist: nil)])
    }

    func testThreeWordsTryTheLastTwoAsTheTitle() {
        XCTAssertTrue(LocalTools.musicSearchPlans("Taylor Swift Love Story").contains(
            LocalTools.MusicSearchPlan(title: "Love Story", artist: "Taylor Swift")))
    }

    func testPlaybackVerdictNeedsTheMatchedTrackPlaying() {
        XCTAssertTrue(LocalTools.musicPlaybackVerdict(
            playerState: "playing", nowPlayingTitle: "晴天", expectedTitle: "晴天").ok)
        XCTAssertEqual(LocalTools.musicPlaybackVerdict(
            playerState: "paused", nowPlayingTitle: "晴天", expectedTitle: "晴天").code,
            "playback_unconfirmed")
        XCTAssertEqual(LocalTools.musicPlaybackVerdict(
            playerState: "playing", nowPlayingTitle: "稻香", expectedTitle: "晴天").code,
            "playback_mismatch")
        XCTAssertEqual(LocalTools.musicPlaybackVerdict(
            playerState: "playing", nowPlayingTitle: "", expectedTitle: "晴天").code,
            "playback_unconfirmed")
    }

    // MARK: clipboard

    func testClipboardReadTellsBackgroundFromAnEmptyClipboard() {
        XCTAssertEqual(LocalTools.clipboardRead(text: nil, hasStrings: false, isActive: false),
                       .unavailable("Poki 不在前台，iOS 不允许读取剪贴板。请在 iPhone 上打开 Poki 后再读取剪贴板"))
        XCTAssertEqual(LocalTools.clipboardRead(text: nil, hasStrings: false, isActive: true), .empty)
        XCTAssertEqual(LocalTools.clipboardRead(text: "hello", hasStrings: true, isActive: true), .text("hello"))
        if case .unavailable = LocalTools.clipboardRead(text: nil, hasStrings: true, isActive: true) {
        } else {
            XCTFail("a clipboard iOS will not hand over is not an empty one")
        }
    }
}

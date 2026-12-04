import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { dirname, join } from 'node:path';
import test from 'node:test';
import { fileURLToPath } from 'node:url';

const root = join(dirname(fileURLToPath(import.meta.url)), '..');
const read = (path) => readFileSync(join(root, path), 'utf8');

const localTools = read('native/ios-app/Poki/Sessions/LocalTools.swift');
const photoTools = read('native/ios-app/Poki/Sessions/PhotoTools.swift');
const linkTools = read('native/ios-app/Poki/Sessions/LinkTools.swift');
const askPoki = read('native/ios-app/Poki/Sessions/AskPoki.swift');
const core = read('native/ios/PokiCore/Sources/PokiCore/Core.swift');
const gallery = read('native/ios-app/Poki/Runtime/LocalGalleryServer.swift');
const installedApps = read('native/ios-app/Poki/App/InstalledApps.swift');
const dynamicApps = read('native/ios-app/Shared/DynamicApps.swift');
const computer = read('native/ios/PokiCore/Sources/PokiCore/Computer.swift');

/** The body of a `static let all: [HostTool] = [...]` array. */
function registered(source, file) {
  const match = source.match(/static let all: \[HostTool\] = \[([\s\S]*?)\]/);
  assert.ok(match, `${file} has no HostTool.all registration array`);
  return match[1];
}

function assertExposes(source, file, symbol, name) {
  const body = registered(source, file);
  assert.match(body, new RegExp(`\\b${symbol}\\b`), `${file}: ${symbol} is not in all`);
  assert.match(source, new RegExp(`name: "${name}"`), `${file}: no tool named ${name}`);
}

test('the capsule tools are really in the registration arrays', () => {
  for (const [symbol, name] of [
    ['clipboardGet', 'clipboard_get'],
    ['clipboardSet', 'clipboard_set'],
    ['calendarQuery', 'calendar_query'],
    ['musicNowPlaying', 'music_now_playing'],
    ['musicControl', 'music_control'],
    ['musicPlay', 'music_play'],
  ]) {
    assertExposes(localTools, 'LocalTools.swift', symbol, name);
  }
  for (const [symbol, name] of [
    ['albums', 'photo_albums'],
    ['search', 'photo_search'],
    ['thumb', 'photo_thumb'],
    ['thumbs', 'photo_thumbs'],
    ['original', 'photo_original'],
    ['share', 'photo_share'],
    ['remove', 'photo_delete'],
  ]) {
    assertExposes(photoTools, 'PhotoTools.swift', symbol, name);
  }
  for (const [symbol, name] of [
    ['openURL', 'open_url'],
    ['mapSearch', 'maps_search'],
    ['mapRoute', 'maps_route'],
    ['placeCall', 'place_call'],
    ['smsCompose', 'sms_compose'],
    ['mapsOpenRoute', 'maps_open_route'],
  ]) {
    assertExposes(linkTools, 'LinkTools.swift', symbol, name);
  }
  assert.match(askPoki, /LocalTools\.all \+ PhotoTools\.all \+ LinkTools\.all/,
    'AskPoki.refresh must publish all three tool families to tools/list');
});

test('calendar_query collapses EventKit duplicates and reports the count', () => {
  assert.match(localTools, /static func dedupeCalendarEvents/);
  assert.match(localTools, /timeIntervalSince1970\.bitPattern/, 'the key must compare exact instants');
  assert.match(localTools, /row\.allDay/, 'the key includes all_day');
  assert.match(localTools, /row\.location/, 'the key includes location');
  assert.match(localTools, /seenIDs\.insert\(row\.id\)/, 'a repeated eventIdentifier is dropped');
  assert.match(localTools, /"duplicates_removed": deduped\.duplicatesRemoved/);
  assert.match(localTools, /"raw_count": fetched\.count/);
  const dedupeAt = localTools.indexOf('let deduped = dedupeCalendarEvents(fetched');
  const limitAt = localTools.indexOf('deduped.rows.prefix(limit)');
  assert.ok(dedupeAt > 0 && limitAt > dedupeAt, 'limit applies after de-duplication');
});

test('calendar_query keeps an all-day event that began before now', () => {
  assert.match(localTools, /static func calendarEventOverlaps/);
  assert.match(localTools, /row\.end > window\.start && row\.start < window\.end/,
    'timed events overlap as instants');
  assert.match(localTools, /calendar\.startOfDay\(for: row\.start\) < window\.lastDay/,
    'all-day events compare local days');
  assert.match(localTools, /value: -1, to: window\.firstDay/,
    'the fetch starts the day before the window so midnight events are candidates');
  assert.match(localTools, /static func allDayBounds/);
  assert.match(localTools, /"all_day":\{"type":"boolean"\}/, 'create takes all_day');
  assert.match(localTools, /event\.isAllDay = allDay/);
  assert.match(localTools, /static func whenText/);
  assert.match(localTools, /"12月5日 全天"|dayText\(start\)\) 全天/, 'the summary says 全天');
  assert.match(localTools, /whenText\(event\.startDate, allDay: event\.isAllDay\)/,
    'create/update summaries use the all-day wording');
  assert.match(localTools, /whenText\(start, allDay: allDay\)/, 'delete uses it too');
});

test('music_play requires an artist and title to match together and never claims unseen playback', () => {
  assert.match(localTools, /static func musicSearchPlans/);
  assert.match(localTools, /MPMediaItemPropertyTitle[\s\S]{0,400}MPMediaItemPropertyArtist/,
    'the combined search filters title and artist');
  assert.doesNotMatch(localTools, /for token in \[raw\] \+ parts/,
    'the old loose per-token fallback (which could play another song) is gone');
  assert.match(localTools, /static func musicPlaybackVerdict/);
  for (const code of ['no_match', 'permission_denied', 'playback_unconfirmed', 'playback_mismatch']) {
    assert.ok(localTools.includes(`"${code}"`), `missing music failure code ${code}`);
  }
  assert.match(localTools, /state": "playing_requested"/,
    'a queued request keeps the state the Huawei client checks');
});

test('photo_thumbs accepts 60 tiles, bounds concurrency and keeps the slot order', () => {
  assert.match(photoTools, /name: "photo_thumbs"/);
  assert.match(photoTools, /"maxItems":60/, 'photo_thumbs schema must allow 60 ids');
  assert.match(photoTools, /\(1\.\.\.60\)\.contains\(ids\.count\)/);
  assert.match(photoTools, /let concurrent = 6/);
  assert.match(photoTools, /zip\(ids, results\)/, 'rows stay in request order');
  assert.match(photoTools, /row\["imageIndex"\] = images\.count/);
  assert.match(photoTools, /guard !images\.isEmpty else/, 'a batch with no image must fail');
  assert.match(photoTools, /no thumbnails could be read/);
});

test('photo_search refuses an unknown album and a settled content miss', () => {
  assert.match(photoTools, /no photo album named/);
  assert.match(photoTools, /matched\.isEmpty, !progress\.building/);
  assert.match(photoTools, /code: "no_match"/);
});

test('the LAN gallery caches thumbnails and bounds PhotoKit concurrency', () => {
  assert.match(gallery, /NSCache<NSString, NSData>/);
  assert.match(gallery, /imageCache\.countLimit/);
  assert.match(gallery, /GalleryGate\(limit: 8\)/);
  assert.match(gallery, /private var inflight: \[String: Task<Data\?, Never>\]/);
  assert.match(gallery, /Cache-Control/);
});

test('an unknown tool answers a structured error with the available catalog', () => {
  assert.match(core, /"code": \.string\("unknown_tool"\)/);
  assert.match(core, /"available_tools": \.array\(available\.map/);
  assert.match(core, /"tool": \.string\(name\)/);
  assert.doesNotMatch(core, /unknown tool \\\(name\); the tools are/,
    'the bare prose answer is replaced by JSON');
});

test('handoff links wait for iOS and never report an unconfirmed open', () => {
  assert.doesNotMatch(linkTools, /openAfterResponse/, 'the deferred open is gone');
  assert.match(linkTools, /UIApplication\.shared\.open\(url, options: \[:\]\) \{ opened in/,
    'the open waits for iOS completionHandler');
  assert.match(linkTools, /answer\.finish\(opened\)/, 'the completion decides the answer');
  assert.match(linkTools, /guard state != \.background else \{ return false \}/,
    'a background app cannot open URLs and fails at once');
  assert.match(linkTools, /private final class OpenAnswer: @unchecked Sendable/,
    'the continuation is resumed once (completion or timeout)');
  for (const code of ['dialer_unconfirmed', 'composer_unconfirmed', 'route_unconfirmed', 'open_failed']) {
    assert.ok(linkTools.includes(`"${code}"`) || linkTools.includes(`code: "${code}"`), `missing ${code}`);
  }
  assert.match(linkTools, /guard await open\(url\) else \{\s*return failure\([\s\S]{0,200}code: "dialer_unconfirmed"\)/);
  // A refused open keeps ok=false and no handoff state.
  assert.match(linkTools, /"ok": false, "error": message[\s\S]{0,120}if let code \{ object\["code"\] = code \}/);
});

test('clipboard_get separates a background refusal from an empty clipboard', () => {
  assert.match(localTools, /enum ClipboardRead/);
  assert.match(localTools, /static func clipboardRead\(text: String\?, hasStrings: Bool, isActive: Bool\)/);
  assert.match(localTools, /UIApplication\.shared\.applicationState == \.active/);
  assert.match(localTools, /code: "clipboard_unavailable"/);
  assert.match(localTools, /Poki 不在前台/);
  assert.match(localTools, /the clipboard does not contain text/);
});

test('app_list answers the kept app list instead of failing without the computer', () => {
  assert.match(installedApps, /last = \(apps: saved, at: Self\.savedAt \?\? Date\.distantPast\)/,
    'the kept list counts as the last read');
  assert.match(localTools, /"fresh": inventory\.fresh, "source": inventory\.fresh \? "phone" : "cache"/);
  assert.match(localTools, /code: "app_list_unavailable"/);
  assert.doesNotMatch(localTools, /bring Poki to the foreground and try again/);
});

test('launch resolves a bundle id and a known name without a live app list', () => {
  assert.match(computer, /static func looksLikeBundleID/);
  assert.match(computer, /if Self\.looksLikeBundleID\(text\) \{ return text \}/,
    'an explicit bundle id reaches the runner instead of being refused');
  assert.match(dynamicApps, /if let known = find\(name\)/);
  assert.match(dynamicApps, /return known\.id/, 'a known app resolves without install evidence');
  assert.match(dynamicApps, /return DynamicApps\.id\(forName: name\)/, 'the kept list resolves its names');
});

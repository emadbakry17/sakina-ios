import Foundation
import AVFoundation
import AppIntents
import MediaPlayer
import WidgetKit
import UserNotifications
import UIKit

// Shared between app + widget extension. Widget media buttons are
// AudioPlaybackIntents: iOS runs them in the app process in the background
// WITHOUT opening the app UI (iOS 17+).
enum SakinaShared {
    /// App Group resolution (1.2.7, exact spec): AltStore records the
    /// granted group in ALTAppGroups and rewrites it with the signing
    /// team suffix (base + "." + TEAMID). Candidates, ordered and
    /// deduplicated: (1) this process's Bundle.main ALTAppGroups,
    /// limited to exact base or base + "." + <10 uppercase
    /// alphanumeric team ID>; (2) base; (3) base + "." + teamID when
    /// the containing app's bundle ID exactly matches
    /// org.neocities.alsakina.sakina.<10-character team ID>. In the
    /// widget the containing .app is read from Bundle.main.bundleURL
    /// deleting two components — never the last component of the
    /// widget bundle ID (it ends in .widget). No team ID is
    /// hard-coded. The first candidate whose containerURL returns a
    /// URL AND UserDefaults(suiteName:) succeeds is the one shared
    /// ID used by every shared reader/writer in both targets. If
    /// none works there is explicitly no shared container and the
    /// fallbacks stay separate. ALTAppGroups metadata alone is not
    /// a grant; a resolver cannot open a missing entitlement.
    static let appGroupBase = "group.org.neocities.alsakina.sakina"
    private static func isTeamID(_ s: Substring) -> Bool {
        s.count == 10 && s.allSatisfy {
            $0.isASCII && ($0.isNumber || ($0.isLetter && $0.isUppercase))
        }
    }
    static let altAppGroups: [String] =
        Bundle.main.object(forInfoDictionaryKey: "ALTAppGroups")
            as? [String] ?? []
    static let appGroupCandidates: [String] = {
        var out: [String] = []
        func add(_ g: String) { if !out.contains(g) { out.append(g) } }
        for g in altAppGroups {
            if g == appGroupBase { add(g); continue }
            let prefix = appGroupBase + "."
            if g.hasPrefix(prefix), isTeamID(g.dropFirst(prefix.count)) {
                add(g)
            }
        }
        add(appGroupBase)
        let appBundleID: String? = {
            if Bundle.main.bundleURL.pathExtension == "appex" {
                let appURL = Bundle.main.bundleURL
                    .deletingLastPathComponent()
                    .deletingLastPathComponent()
                return Bundle(url: appURL)?.bundleIdentifier
            }
            return Bundle.main.bundleIdentifier
        }()
        let appPrefix = "org.neocities.alsakina.sakina."
        if let appBundleID, appBundleID.hasPrefix(appPrefix) {
            let team = appBundleID.dropFirst(appPrefix.count)
            if isTeamID(team) { add(appGroupBase + "." + team) }
        }
        return out
    }()
    /// Per-candidate probe result for diagnostics: did the
    /// container open and the suite succeed in THIS process?
    static let appGroupProbe: [(id: String, opened: Bool)] =
        appGroupCandidates.map { id in
            (id, FileManager.default.containerURL(
                forSecurityApplicationGroupIdentifier: id) != nil
                && UserDefaults(suiteName: id) != nil)
        }
    /// The single validated shared group, or nil when no candidate
    /// opened — explicitly no shared container in that case.
    static let sharedAppGroup: String? =
        appGroupProbe.first(where: { $0.opened })?.id
    /// Kept for existing call sites: the validated group when one
    /// opened, otherwise base (suite/container calls then fail
    /// safely and the separate fallbacks carry the data).
    static let appGroup: String = sharedAppGroup ?? appGroupBase
    static var hasSharedContainer: Bool { sharedAppGroup != nil }
    /// Fresh, process-specific diagnostics: native version/build,
    /// bundle ID, ALTAppGroups, candidates checked and whether
    /// each opened, and the resolved group (empty = none).
    static var groupDiagnostics: [String: Any] {
        ["resolved": sharedAppGroup ?? "",
         "candidates": appGroupCandidates,
         "candidateOpened": Dictionary(uniqueKeysWithValues:
            appGroupProbe.map { ($0.id, $0.opened) }),
         "containerOpen": hasSharedContainer,
         "bundleID": Bundle.main.bundleIdentifier ?? "",
         "altAppGroups": altAppGroups,
         "version": Bundle.main.object(
            forInfoDictionaryKey: "CFBundleShortVersionString")
            as? String ?? "",
         "build": Bundle.main.object(
            forInfoDictionaryKey: "CFBundleVersion") as? String ?? ""]
    }
    /// Dual-write store: every write lands in BOTH the validated
    /// App Group suite (shared app↔widget, when one opened) and
    /// this process's standard defaults, and reads fall back to
    /// standard (backfilling the suite). With no shared container
    /// the suite is nil and local defaults carry everything.
    static let defaults = SakinaDefaults(suiteName: sharedAppGroup)
    static let sharedPrayerDefaults: UserDefaults? =
        sharedAppGroup.flatMap { UserDefaults(suiteName: $0) }
    /// Fixed POSIX/Gregorian formatter for machine dates (AlAdhan URL,
    /// cache keys, dateKey). Without it, a device set to a Hijri
    /// calendar or Arabic-Indic digits produces a different string
    /// than the API/cache expects.
    static func posixFormatter(_ format: String) -> DateFormatter {
        let f = DateFormatter()
        f.calendar = Calendar(identifier: .gregorian)
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = format
        return f
    }
}

/// Widget kind identifiers, exactly as declared in SakinaWidget.swift.
/// Reloads are targeted by what actually changed instead of
/// reloadAllTimelines() everywhere, which burned the widget refresh
/// budget on unrelated widgets (audit 2026-12-25, high 21).
enum SakinaWidgetKinds {
    static let nextPrayer = "SakinaNextPrayerWidget"
    static let allTimes = "SakinaAllTimesWidget"
    static let resume = "SakinaResumeWidget"
    static let prayerAdhan = "SakinaPrayerAdhanWidget"
    static let mediaPlayer = "SakinaMediaPlayerWidget"
    static let combined = "SakinaCombinedWidget"
    static let todayTasks = "SakinaTodayTasksWidget"
    /// Widgets showing the player (track / position / playing state).
    static let player = [resume, mediaPlayer, combined]
    /// Widgets showing prayer times / adhan / adhkar settings.
    static let prayer = [nextPrayer, allTimes, resume, prayerAdhan,
                         mediaPlayer, combined]
    static func reload(_ kinds: [String]) {
        for kind in kinds {
            WidgetCenter.shared.reloadTimelines(ofKind: kind)
        }
    }
    static func reloadPlayer() { reload(player) }
    static func reloadPrayer() { reload(prayer) }
    static func reloadTasks() { reload([todayTasks]) }
}

/// Plain wrapper — deliberately NOT a UserDefaults subclass. Apple does
/// not support subclassing UserDefaults; the previous subclass (added in
/// 1.2) is the prime suspect for the immediate launch crash, because the
/// first settings read happens during startup scheduling. This wrapper
/// exposes the same small API over two real UserDefaults instances.
final class SakinaDefaults: @unchecked Sendable {
    private let suite: UserDefaults?
    private let local: UserDefaults = .standard
    /// Marker keys for App Group reconciliation. Every settings write
    /// stamps `updatedMarkerKey` (ms since epoch) on each side it can
    /// reach, plus a per-key stamp in `keyMarkerKey`, so a later launch
    /// can tell which side is newer *for that key* instead of one
    /// global marker letting a stale side resurrect a deleted value
    /// or overwrite a newer one (audit 2026-12-25, high 22).
    static let updatedMarkerKey = "sakina-store-updatedAt"
    static let keyMarkerKey = "sakina-store-keyUpdatedAt"
    static let migrationDoneKey = "sakina-group-migration-v2"
    /// Playback state is ephemeral and rewritten while playing: it
    /// never stamps markers (that was several extra dual writes per
    /// position tick). If the group was unreachable for a playback
    /// write, reconciliation may keep the suite's older resume spot —
    /// a stale spot, never a lost setting.
    static let ephemeralKeys: Set<String> = ["queue", "index", "position",
        "isPlaying", "duration", "updatedAt", "repeatOne", "nativeActive"]
    init(suiteName: String?) {
        // No validated shared group (signing/entitlement mismatch):
        // the suite is nil and everything still works via local
        // defaults, explicitly separate from the other process.
        suite = suiteName.flatMap { UserDefaults(suiteName: $0) }
        guard let suite else { return }
        let suiteMark = (suite.object(forKey: Self.updatedMarkerKey)
            as? NSNumber)?.doubleValue ?? 0
        let localMark = (local.object(forKey: Self.updatedMarkerKey)
            as? NSNumber)?.doubleValue ?? 0
        let suiteKeyMarks = suite.object(forKey: Self.keyMarkerKey)
            as? [String: NSNumber] ?? [:]
        let localKeyMarks = local.object(forKey: Self.keyMarkerKey)
            as? [String: NSNumber] ?? [:]
        // Per key: the side with the strictly newer per-key stamp
        // wins, including its deletions (tombstone: stamp present,
        // value absent). Keys with no per-key stamp on either side
        // are legacy pre-marker state and fall back to the global
        // marker rule: newer side wins, equal/absent markers let the
        // shared suite win conflicts and union-fill missing keys
        // (nothing is deleted on a guess).
        let localIsNewer = localMark > suiteMark
        let strictlyNewer = localMark != suiteMark
        var keys = Set(SakinaDefaults.knownKeys)
        for key in suite.dictionaryRepresentation().keys
        where key.hasPrefix("timings-cache-") { keys.insert(key) }
        for key in local.dictionaryRepresentation().keys
        where key.hasPrefix("timings-cache-") { keys.insert(key) }
        var mergedKeyMarks: [String: NSNumber] = [:]
        for key in keys {
            let inSuite = suite.object(forKey: key)
            let inLocal = local.object(forKey: key)
            let sMark = suiteKeyMarks[key]?.doubleValue
            let lMark = localKeyMarks[key]?.doubleValue
            if let m = [sMark, lMark].compactMap({ $0 }).max() {
                mergedKeyMarks[key] = NSNumber(value: m)
            }
            if sMark != nil || lMark != nil {
                if (lMark ?? 0) > (sMark ?? 0) {
                    if let inLocal { suite.set(inLocal, forKey: key) }
                    else if inSuite != nil {
                        suite.removeObject(forKey: key)
                    }
                } else if let inSuite {
                    local.set(inSuite, forKey: key)
                } else if inLocal != nil, (sMark ?? 0) > (lMark ?? 0) {
                    local.removeObject(forKey: key)
                } else if let inLocal {
                    suite.set(inLocal, forKey: key)
                }
            } else if localIsNewer {
                if let inLocal { suite.set(inLocal, forKey: key) }
                else if strictlyNewer, inSuite != nil {
                    suite.removeObject(forKey: key)
                }
            } else {
                if let inSuite { local.set(inSuite, forKey: key) }
                else if strictlyNewer, inLocal != nil {
                    local.removeObject(forKey: key)
                } else if let inLocal {
                    suite.set(inLocal, forKey: key)
                }
            }
        }
        // Reconciled: both sides now hold the winning values. Stamp
        // both with the winning markers and flag the migration done so
        // no later launch re-runs it as a legacy union-fill. Writes
        // are skipped when already equal, so a clean launch writes
        // nothing at all.
        let mark = max(suiteMark, localMark)
        if mark > 0 {
            if suiteMark != mark {
                suite.set(mark, forKey: Self.updatedMarkerKey)
            }
            if localMark != mark {
                local.set(mark, forKey: Self.updatedMarkerKey)
            }
        }
        if !mergedKeyMarks.isEmpty {
            if (suite.object(forKey: Self.keyMarkerKey)
                    as? [String: NSNumber]) != mergedKeyMarks {
                suite.set(mergedKeyMarks, forKey: Self.keyMarkerKey)
            }
            if (local.object(forKey: Self.keyMarkerKey)
                    as? [String: NSNumber]) != mergedKeyMarks {
                local.set(mergedKeyMarks, forKey: Self.keyMarkerKey)
            }
        }
        if suite.object(forKey: Self.migrationDoneKey) as? Bool != true {
            suite.set(true, forKey: Self.migrationDoneKey)
        }
        if local.object(forKey: Self.migrationDoneKey) as? Bool != true {
            local.set(true, forKey: Self.migrationDoneKey)
        }
    }
    private func stampMarker(forKey key: String) {
        guard !Self.ephemeralKeys.contains(key) else { return }
        let now = Date().timeIntervalSince1970 * 1000
        suite?.set(now, forKey: Self.updatedMarkerKey)
        local.set(now, forKey: Self.updatedMarkerKey)
        // Per-key stamp, written directly (never through set(), which
        // would recurse into stamping). Only known settings keys are
        // tracked; timings-cache entries reconcile by global marker.
        guard Self.knownKeys.contains(key) else { return }
        var marks = (suite?.object(forKey: Self.keyMarkerKey)
            as? [String: NSNumber])
            ?? (local.object(forKey: Self.keyMarkerKey)
                as? [String: NSNumber]) ?? [:]
        marks[key] = NSNumber(value: now)
        suite?.set(marks, forKey: Self.keyMarkerKey)
        local.set(marks, forKey: Self.keyMarkerKey)
    }
    static let knownKeys = ["adhanMaster", "adhan-muezzin", "salawat-interval", "salawat-anchor", "salawat-voice", "salawat-scheduled-voice",
        "adhan-Fajr", "adhan-Dhuhr", "adhan-Asr", "adhan-Maghrib", "adhan-Isha",
        "adhkar-morning", "adhkar-evening",
        "adhkar-morning-hour", "adhkar-morning-minute",
        "adhkar-evening-hour", "adhkar-evening-minute",
        "loc-lat", "loc-lng", "loc-city", "loc-updatedAt", "loc-timezone",
        "pre-prayer-minutes", "prayer-lat", "prayer-lng", "prayer-city",
        "today-tasks-reminders", "today-tasks-done", "today-tasks-state",
        "smart-wird", "critical-alerts-enabled", "salawat-scheduled-audible", "custom-adhkar",
        "adhkar-schedule",
        "prayer-method", "prayer-school",
        "prayer-context-v3", "prayer-context-updatedAt",
        "queue", "index", "position", "isPlaying", "duration",
        "updatedAt", "repeatOne", "nativeActive"]
    /// A value is storable only if every number inside it is finite
    /// (NaN/Infinity handed to UserDefaults can throw, and Int(NaN)
    /// in the widget crashes) and its size is sane. Central guard for
    /// every write, whatever the caller (bridge, intents, scheduler).
    static func isStorable(_ value: Any, depth: Int = 0) -> Bool {
        guard depth <= 4 else { return false }
        switch value {
        case let n as NSNumber:
            // Bool NSNumbers are finite by construction.
            return n.doubleValue.isFinite
        case let d as Data:
            return d.count <= 8_000_000
        case let str as String:
            return str.count <= 1_000_000
        case let dict as [String: Any]:
            return dict.count <= 1000 && dict.values.allSatisfy {
                isStorable($0, depth: depth + 1)
            }
        case let arr as [Any]:
            return arr.count <= 1000 && arr.allSatisfy {
                isStorable($0, depth: depth + 1)
            }
        default:
            return true
        }
    }
    func object(forKey defaultName: String) -> Any? {
        // Pure read: no backfill write, no marker stamp. A key only
        // in local defaults is merged into the suite at next init's
        // reconciliation; until then the fallback below serves it.
        if let suite { return suite.object(forKey: defaultName) }
        return local.object(forKey: defaultName)
    }
    func set(_ value: Any?, forKey defaultName: String) {
        // Explicit nil = remove on both sides (never hand nil to
        // UserDefaults.set, whose nil behaviour is not a contract).
        guard let value else { removeObject(forKey: defaultName); return }
        guard Self.isStorable(value) else { return }
        // Skip no-op writes: the page re-syncs the same settings and
        // playback state constantly, and each write is dual-store.
        let current = object(forKey: defaultName)
        if let current, (current as AnyObject).isEqual(value) { return }
        suite?.set(value, forKey: defaultName)
        local.set(value, forKey: defaultName)
        stampMarker(forKey: defaultName)
    }
    func dictionary(forKey defaultName: String) -> [String: Any]? {
        object(forKey: defaultName) as? [String: Any]
    }
    /// All keys with a prefix, union of suite + local (cache pruning).
    func keys(withPrefix prefix: String) -> [String] {
        var out = Set<String>()
        if let suite {
            for key in suite.dictionaryRepresentation().keys
            where key.hasPrefix(prefix) { out.insert(key) }
        }
        for key in local.dictionaryRepresentation().keys
        where key.hasPrefix(prefix) { out.insert(key) }
        return Array(out)
    }
    func removeObject(forKey defaultName: String) {
        let existed = object(forKey: defaultName) != nil
        suite?.removeObject(forKey: defaultName)
        local.removeObject(forKey: defaultName)
        // Stamp even a no-op removal of a known key: the stamp is the
        // tombstone that stops the other side resurrecting the value.
        if existed || Self.knownKeys.contains(defaultName) {
            stampMarker(forKey: defaultName)
        }
    }
    func bool(forKey defaultName: String) -> Bool {
        object(forKey: defaultName) as? Bool ?? false
    }
    func integer(forKey defaultName: String) -> Int {
        // Never Int(non-finite / out-of-range): clamp through Double.
        guard let n = object(forKey: defaultName) as? NSNumber,
              n.doubleValue.isFinite else { return 0 }
        return Int(min(max(n.doubleValue, -1_000_000_000),
                       1_000_000_000))
    }
    func double(forKey defaultName: String) -> Double {
        guard let n = object(forKey: defaultName) as? NSNumber,
              n.doubleValue.isFinite else { return 0 }
        return n.doubleValue
    }
    func data(forKey defaultName: String) -> Data? {
        object(forKey: defaultName) as? Data
    }
    func string(forKey defaultName: String) -> String? {
        object(forKey: defaultName) as? String
    }
    @discardableResult func synchronize() -> Bool {
        // Deprecated and unnecessary since iOS 12 (writes are already
        // persisted by the system); kept as a no-op so existing call
        // sites stay valid without paying for a forced flush.
        true
    }
}

struct SakinaTrack: Codable, Equatable {
    var title: String
    var reciter: String
    var url: String
    var artwork: String? // cover-art URL from the page's media session
}

enum SakinaState {
    /// Hard caps for anything arriving from the page bridge or an
    /// intent: a queue is at most a few hundred tracks, a track is
    /// at most 48 hours, text fields are display strings.
    static let maxQueueCount = 500
    static let maxTrackSeconds: Double = 48 * 3600
    static func cleanSeconds(_ v: Double) -> Double {
        v.isFinite ? min(max(v, 0), maxTrackSeconds) : 0
    }
    static func cleanTrack(_ t: SakinaTrack) -> SakinaTrack? {
        guard t.url.count <= 2048, let u = URL(string: t.url),
              u.scheme == "https" || u.scheme == "http" else { return nil }
        var out = t
        out.title = String(t.title.prefix(300))
        out.reciter = String(t.reciter.prefix(200))
        if let art = t.artwork {
            out.artwork = (art.count <= 2048
                && URL(string: art)?.scheme == "https") ? art : nil
        }
        return out
    }
    static var queue: [SakinaTrack] {
        get {
            guard let d = SakinaShared.defaults.data(forKey: "queue"),
                  let q = try? JSONDecoder().decode([SakinaTrack].self, from: d) else { return [] }
            return Array(q.prefix(maxQueueCount))
        }
        set {
            let clean = Array(newValue.prefix(maxQueueCount))
                .compactMap(cleanTrack)
            SakinaShared.defaults.set(try? JSONEncoder().encode(clean), forKey: "queue")
        }
    }
    static var index: Int {
        get { SakinaShared.defaults.integer(forKey: "index") }
        set { SakinaShared.defaults.set(min(max(newValue, 0), maxQueueCount),
                                        forKey: "index") }
    }
    static var position: Double {
        get { cleanSeconds(SakinaShared.defaults.double(forKey: "position")) }
        set { SakinaShared.defaults.set(cleanSeconds(newValue), forKey: "position") }
    }
    static var isPlaying: Bool {
        get { SakinaShared.defaults.bool(forKey: "isPlaying") }
        set { SakinaShared.defaults.set(newValue, forKey: "isPlaying") }
    }
    static var duration: Double {
        get { cleanSeconds(SakinaShared.defaults.double(forKey: "duration")) }
        set { SakinaShared.defaults.set(cleanSeconds(newValue), forKey: "duration") }
    }
    static var updatedAt: Double {
        get {
            let v = SakinaShared.defaults.double(forKey: "updatedAt")
            return v.isFinite && v > 0 ? v : 0
        }
        set {
            guard newValue.isFinite, newValue > 0 else { return }
            SakinaShared.defaults.set(newValue, forKey: "updatedAt")
        }
    }
    /// True while the native engine (widget/lock screen) owns playback.
    /// Web track-sync messages must not overwrite this state; the page
    /// mirrors it instead (see __sakinaNativePlayback in the web UI).
    static var nativeActive: Bool {
        get { SakinaShared.defaults.bool(forKey: "nativeActive") }
        set { SakinaShared.defaults.set(newValue, forKey: "nativeActive") }
    }
    /// Position right now: stored position plus elapsed while playing,
    /// so reopening the app mid-surah shows the real spot.
    static var livePosition: Double {
        var p = position
        if isPlaying, updatedAt > 0 {
            let elapsed = Date().timeIntervalSince1970 - updatedAt
            if elapsed.isFinite { p += max(0, elapsed) }
        }
        if duration > 0 { p = min(p, duration) }
        return cleanSeconds(p)
    }
    static var repeatOne: Bool {
        get { SakinaShared.defaults.bool(forKey: "repeatOne") }
        set { SakinaShared.defaults.set(newValue, forKey: "repeatOne") }
    }
    static var current: SakinaTrack? {
        let q = queue
        return q.indices.contains(index) ? q[index] : q.first
    }
    static func save(track: SakinaTrack, queue newQueue: [SakinaTrack]?,
                     position pos: Double, playing: Bool, duration dur: Double = 0) {
        let cleanPos = cleanSeconds(pos)
        let trackChanged = current?.url != track.url
            || current?.title != track.title
        if let newQueue, !newQueue.isEmpty {
            // Only rewrite the queue (JSON + dual-store write) when it
            // actually changed; the bridge re-sends it every tick.
            if newQueue != queue { queue = newQueue }
            // Queue items carry no artwork, so full equality with the
            // current track (which has artwork) never matched and the
            // index reset to 0 on every sync. Match by url + title.
            let newIndex = newQueue.firstIndex {
                $0.url == track.url && $0.title == track.title
            } ?? newQueue.firstIndex { $0.url == track.url } ?? 0
            if newIndex != index { index = newIndex }
        } else if current?.url != track.url {
            queue = [track]; index = 0
        }
        // Position ticks arrive every few seconds while playing and
        // livePosition extrapolates from updatedAt, so persisting
        // every tick is waste: write on track/play-state change, on
        // pause (the exact resume spot matters), or when the stored
        // spot is at least 15s behind the reported one.
        let playingChanged = playing != isPlaying
        if trackChanged || playingChanged || !playing
            || abs(cleanPos - position) >= 15 {
            position = cleanPos
            updatedAt = Date().timeIntervalSince1970
        }
        if playingChanged { isPlaying = playing }
        if dur > 0, abs(cleanSeconds(dur) - duration) > 0.5 {
            duration = dur
        }
    }
}

/// Last native location fix (App Group), written only after the user
/// grants When-In-Use permission in the app. Prayer scheduler + widgets
/// use it so adhan/widget times follow the user's city instead of the
/// Riyadh fallback. Coordinates never leave the device except to the
/// prayer-times API (AlAdhan), same as the web page already does.
enum SakinaLocation {
    static var coordinate: (latitude: Double, longitude: Double)? {
        let d = SakinaShared.defaults
        guard d.object(forKey: "loc-lat") != nil,
              d.object(forKey: "loc-lng") != nil else { return nil }
        let lat = d.double(forKey: "loc-lat"), lng = d.double(forKey: "loc-lng")
        guard (-90...90).contains(lat), (-180...180).contains(lng),
              !(lat == 0 && lng == 0) else { return nil }
        return (lat, lng)
    }
    /// ~11 m at 4 decimals: far more precision than prayer times
    /// need, and the stored/sent coordinate is never the raw GPS fix.
    static func rounded(_ v: Double) -> Double {
        (v * 10000).rounded() / 10000
    }
    static func save(latitude rawLat: Double, longitude rawLng: Double,
                     city: String? = nil, zone: String? = nil) {
        guard rawLat.isFinite, rawLng.isFinite,
              (-90...90).contains(rawLat),
              (-180...180).contains(rawLng),
              !(rawLat == 0 && rawLng == 0) else { return }
        let latitude = rounded(rawLat), longitude = rounded(rawLng)
        let d = SakinaShared.defaults
        // A fix far from the previous one with no city name must not
        // keep showing the old city next to the new coordinates, and
        // a far move without a fresh zone must not keep the old
        // loc-timezone: the GPS prayer context is built from it, so
        // a stale zone would compute another city's times.
        if let old = coordinate,
           (abs(old.latitude - latitude) > 0.01
            || abs(old.longitude - longitude) > 0.01) {
            if city == nil { d.removeObject(forKey: "loc-city") }
            if zone == nil { d.removeObject(forKey: "loc-timezone") }
        }
        if let zone, TimeZone(identifier: zone) != nil {
            d.set(zone, forKey: "loc-timezone")
        }
        d.set(latitude, forKey: "loc-lat")
        d.set(longitude, forKey: "loc-lng")
        if let city, !city.isEmpty {
            d.set(String(city.prefix(100)), forKey: "loc-city")
        }
        d.set(Date().timeIntervalSince1970, forKey: "loc-updatedAt")
        d.synchronize()
    }
    static var city: String? { SakinaShared.defaults.string(forKey: "loc-city") }
    /// IANA zone of the last GPS fix (from reverse geocoding), the
    /// zone a "gps" PrayerContext is built with.
    static var timeZoneID: String? {
        SakinaShared.defaults.string(forKey: "loc-timezone")
    }
    /// Method/school come from the one PrayerContext (defaults only
    /// until the page first syncs a context).
    static var prayerMethod: Int { PrayerContext.current.method }
    static var prayerSchool: Int { PrayerContext.current.school }
}

/// One selected location and one stored context for the app, widgets
/// and notifications (1.2.4): the page picks manual/gps/unset, native
/// stores exactly that context, and every surface — in-app card
/// (via the sharedPrayer reply), widget timelines and
/// adhan/pre-prayer notifications — computes from it and its zone.
/// 1.2.6, no-App-Group survival: `current` is a fallback chain
/// (shared suite -> dual defaults / pasteboard sync, newest stamp
/// wins -> saved loc-* -> Rafha default) and is never nil, so the
/// widget always fetches real times from the network itself even
/// when the App Group container does not open in its process.
/// The Rafha default is a real place with real fetched times, not
/// invented sample times; it only shows until the app first syncs
/// the user's own pick (manual/gps) through any channel.
struct PrayerContext: Codable, Equatable {
    let source: String
    let latitude: Double
    let longitude: Double
    let city: String
    let zone: String
    let method: Int
    let school: Int

    static func make(source: String, latitude: Double, longitude: Double,
                     city: String, zone: String, method: Int,
                     school: Int) -> PrayerContext? {
        guard ["manual", "gps", "default"].contains(source),
              latitude.isFinite, longitude.isFinite,
              (-90...90).contains(latitude),
              (-180...180).contains(longitude),
              !(latitude == 0 && longitude == 0),
              !city.isEmpty, TimeZone(identifier: zone) != nil,
              [1, 2, 3, 4, 5, 8, 9, 10, 11, 13].contains(method),
              [0, 1].contains(school)
        else { return nil }
        return PrayerContext(
            source: source,
            latitude: (latitude * 1e6).rounded() / 1e6,
            longitude: (longitude * 1e6).rounded() / 1e6,
            city: String(city.prefix(100)), zone: zone,
            method: method, school: school)
    }
    /// Re-validate a decoded context: storage/pasteboard content is
    /// untrusted (another process, an older build, corruption).
    static func validated(_ c: PrayerContext?) -> PrayerContext? {
        guard let c else { return nil }
        return make(source: c.source, latitude: c.latitude,
                    longitude: c.longitude, city: c.city, zone: c.zone,
                    method: c.method, school: c.school)
    }
    private static func stored(
        in store: UserDefaults?) -> (PrayerContext, Double)? {
        guard let store,
              let data = store.data(forKey: "prayer-context-v3"),
              let decoded = try? JSONDecoder()
                .decode(PrayerContext.self, from: data),
              let context = validated(decoded) else { return nil }
        let stamp = (store.object(forKey: "prayer-context-updatedAt")
            as? NSNumber)?.doubleValue ?? 0
        return (context, stamp.isFinite ? stamp : 0)
    }
    /// The explicit stored context (shared suite, then dual
    /// defaults, then the pasteboard sync channel), newest stamp
    /// wins; ties keep that order. Nil only when nothing was ever
    /// stored, or a newer clear() arrived over the pasteboard.
    static var explicit: (context: PrayerContext, updatedAt: Double)? {
        var candidates: [(PrayerContext, Double, Int)] = []
        if let s = stored(in: SakinaShared.sharedPrayerDefaults) {
            candidates.append((s.0, s.1, 0))
        }
        // Dual defaults: suite + this process's standard defaults.
        // In the app that is the app's own store; in the widget it
        // is the extension's, which only the pasteboard merge and
        // its own writes can fill — hence the channel below.
        if let data = SakinaShared.defaults
            .data(forKey: "prayer-context-v3"),
           let decoded = try? JSONDecoder()
            .decode(PrayerContext.self, from: data),
           let context = validated(decoded) {
            let stamp = SakinaShared.defaults
                .double(forKey: "prayer-context-updatedAt")
            candidates.append((context, stamp.isFinite ? stamp : 0, 1))
        }
        var clearedAt: Double = 0
        if let env = SakinaPasteboardSync.read() {
            if let context = validated(env.context) {
                candidates.append((context, env.contextUpdatedAt, 2))
            } else {
                clearedAt = env.contextUpdatedAt
            }
        }
        let best = candidates.sorted {
            $0.1 != $1.1 ? $0.1 > $1.1 : $0.2 < $1.2
        }.first
        guard let best, best.1 >= clearedAt else { return nil }
        return (best.0, best.1)
    }
    /// Context built from the saved native location fix (loc-*),
    /// for when no explicit context reached this process.
    static var fromSavedLocation: PrayerContext? {
        guard let coordinate = SakinaLocation.coordinate else {
            return nil
        }
        let zone = SakinaLocation.timeZoneID.flatMap {
            TimeZone(identifier: $0) != nil ? $0 : nil
        } ?? TimeZone.current.identifier
        // integer(forKey:) clamps; a corrupt huge stored number
        // must never reach Int() directly. Absent = defaults 4/0;
        // present-but-invalid makes make() reject to the Rafha
        // fallback rather than silently changing the method.
        let d = SakinaShared.defaults
        let method = d.object(forKey: "prayer-method") == nil
            ? 4 : d.integer(forKey: "prayer-method")
        let school = d.object(forKey: "prayer-school") == nil
            ? 0 : d.integer(forKey: "prayer-school")
        return make(source: "gps", latitude: coordinate.latitude,
                    longitude: coordinate.longitude,
                    city: SakinaLocation.city ?? "موقعي الحالي",
                    zone: zone, method: method, school: school)
    }
    /// Last-resort context: Rafha (the owner's city), Umm al-Qura
    /// method, Shafi'i school. Real fetched times, never samples.
    static let fallback = PrayerContext(
        source: "default", latitude: 29.6333, longitude: 43.5167,
        city: "رفحاء", zone: "Asia/Riyadh", method: 4, school: 0)
    /// Never nil (1.2.6): shared -> dual/pasteboard -> loc-* ->
    /// Rafha default. Every surface can always compute/fetch.
    static var current: PrayerContext {
        explicit?.context ?? fromSavedLocation ?? fallback
    }
    /// Current context with the stamp a sync publish should carry:
    /// the explicit stamp, the location-fix time for a loc-derived
    /// context, or 0 for the Rafha default (anything real beats it).
    static var currentWithStamp: (context: PrayerContext, updatedAt: Double) {
        if let explicit { return explicit }
        if let loc = fromSavedLocation {
            let fix = SakinaShared.defaults.double(forKey: "loc-updatedAt")
            return (loc, fix.isFinite && fix > 0 ? fix * 1000 : 0)
        }
        return (fallback, 0)
    }
    /// Returns true when the stored context actually changed.
    /// Writes the shared suite AND the dual defaults, stamps both,
    /// and publishes to the pasteboard sync channel, so the widget
    /// sees the pick even with no working App Group.
    static func update(_ value: PrayerContext?) -> Bool {
        // A failed request must never erase a valid stored context;
        // only explicit clear() (user unset) removes it (1.2.5).
        guard let value, let value = validated(value) else { return false }
        if let existing = explicit, existing.context == value {
            // Same pick already known (maybe only via pasteboard
            // after a reinstall): backfill the local stores with
            // the existing stamp, but report no change so callers
            // do not reload/reschedule on every page request.
            if let data = try? JSONEncoder().encode(value) {
                if let store = SakinaShared.sharedPrayerDefaults,
                   stored(in: store)?.0 != value {
                    store.set(data, forKey: "prayer-context-v3")
                    store.set(existing.updatedAt,
                              forKey: "prayer-context-updatedAt")
                }
                if SakinaShared.defaults
                    .data(forKey: "prayer-context-v3") == nil {
                    SakinaShared.defaults.set(
                        data, forKey: "prayer-context-v3")
                    SakinaShared.defaults.set(
                        existing.updatedAt,
                        forKey: "prayer-context-updatedAt")
                }
            }
            return false
        }
        guard let data = try? JSONEncoder().encode(value)
        else { return false }
        let stamp = Date().timeIntervalSince1970 * 1000
        if let store = SakinaShared.sharedPrayerDefaults {
            store.set(data, forKey: "prayer-context-v3")
            store.set(stamp, forKey: "prayer-context-updatedAt")
            store.synchronize()
        }
        SakinaShared.defaults.set(data, forKey: "prayer-context-v3")
        SakinaShared.defaults.set(stamp,
                                  forKey: "prayer-context-updatedAt")
        SakinaShared.defaults.synchronize()
        SakinaPasteboardSync.publish(tasks: SakinaTodayTasks.load(),
                                     context: value,
                                     contextUpdatedAt: stamp)
        return true
    }
    static func clear() {
        if let store = SakinaShared.sharedPrayerDefaults {
            store.removeObject(forKey: "prayer-context-v3")
            store.removeObject(forKey: "prayer-context-updatedAt")
            store.synchronize()
        }
        SakinaShared.defaults.removeObject(forKey: "prayer-context-v3")
        SakinaShared.defaults.removeObject(
            forKey: "prayer-context-updatedAt")
        SakinaShared.defaults.synchronize()
        // Publish the clear with a fresh stamp so a widget holding
        // the old context in its own defaults drops it too; its
        // chain then falls to loc-*/Rafha like everywhere else.
        SakinaPasteboardSync.publish(
            tasks: SakinaTodayTasks.load(), context: nil,
            contextUpdatedAt: Date().timeIntervalSince1970 * 1000)
    }
    var calendar: Calendar {
        var c = Calendar(identifier: .gregorian)
        if let tz = TimeZone(identifier: zone) { c.timeZone = tz }
        return c
    }
    var key: String {
        let lat = Int((latitude * 1e6).rounded())
        let lon = Int((longitude * 1e6).rounded())
        return "\(source)-\(lat)-\(lon)-\(zone)-m\(method)s\(school)"
    }
    func civilDate(_ date: Date, format: String = "yyyy-MM-dd") -> String {
        let f = SakinaShared.posixFormatter(format)
        f.timeZone = calendar.timeZone
        return f.string(from: date)
    }
    func prayerTime(_ raw: String, day: Date) -> Date? {
        let p = raw.split(separator: " ").first?
            .split(separator: ":").compactMap { Int($0) } ?? []
        guard p.count == 2, (0...23).contains(p[0]),
              (0...59).contains(p[1]) else { return nil }
        var c = calendar.dateComponents([.year, .month, .day], from: day)
        c.hour = p[0]; c.minute = p[1]; c.second = 0
        return calendar.date(from: c)
    }
    func timingsURL(_ date: Date) -> URL? {
        var c = URLComponents()
        c.scheme = "https"; c.host = "api.aladhan.com"
        c.path = "/v1/timings/" + civilDate(date, format: "dd-MM-yyyy")
        c.queryItems = [
            .init(name: "latitude", value: String(latitude)),
            .init(name: "longitude", value: String(longitude)),
            .init(name: "method", value: String(method)),
            .init(name: "school", value: String(school)),
            .init(name: "timezonestring", value: zone),
        ]
        return c.url
    }
}

/// Alternate app<->widget sync channel for when the App Group does
/// not open (AltStore signing, 1.2.6): a named UIPasteboard private
/// to Sakina carrying today's-tasks state + the prayer context.
/// The app publishes on every pushNativeState, every tasks save
/// (page sync, notification «تم», widget task button) and every
/// context update/clear; the widget reads it in its timelines and
/// merges by updatedAt, newest wins. Every publish also merges
/// field-wise against the existing envelope, so a stale writer can
/// never overwrite a newer tasks state or context.
///
/// Honest limits: a named pasteboard is system-wide storage — any
/// app that knew the exact name could read it (tasks checks + the
/// prayer city/coords), and iOS may refuse pasteboard access from
/// the widget extension on some versions. Both are why this is a
/// fallback channel only: the App Group / dual defaults remain the
/// primary store, and if the channel fails everything keeps
/// working from those exactly as before.
enum SakinaPasteboardSync {
    static let pasteboardName = UIPasteboard.Name(
        rawValue: "org.neocities.alsakina.sakina.sync.v1")
    static let dataType = "org.neocities.alsakina.sakina.sync"
    struct Envelope: Codable {
        var version: Int = 1
        /// Envelope write time, ms since epoch.
        var updatedAt: Double
        var tasks: SakinaTodayTasks
        var context: PrayerContext?
        /// When `context` was stored/cleared, ms since epoch.
        var contextUpdatedAt: Double
    }
    private static let lock = NSLock()
    private static var cached: Envelope?
    private static var cachedAt = Date.distantPast
    private static var lastPublished: Envelope?

    /// Read the channel (2s in-process cache: PrayerContext.current
    /// and tasks load() consult it often). Nil = channel empty or
    /// unavailable; callers fall back to their existing storage.
    static func read(force: Bool = false) -> Envelope? {
        lock.lock()
        if !force, Date().timeIntervalSince(cachedAt) < 2 {
            let hit = cached; lock.unlock(); return hit
        }
        lock.unlock()
        var envelope: Envelope?
        if let board = UIPasteboard(name: pasteboardName, create: false),
           let data = board.data(forPasteboardType: dataType),
           data.count <= 65_536,
           let decoded = try? JSONDecoder().decode(Envelope.self,
                                                   from: data),
           decoded.version == 1,
           decoded.updatedAt.isFinite,
           decoded.contextUpdatedAt.isFinite,
           decoded.tasks.updatedAt.isFinite {
            envelope = decoded
            envelope?.tasks = decoded.tasks.sanitized()
            envelope?.context = PrayerContext.validated(decoded.context)
        }
        lock.lock(); cached = envelope; cachedAt = Date(); lock.unlock()
        return envelope
    }

    /// Publish tasks + context, merging against the existing
    /// envelope so the newest field always survives. Identical
    /// re-publishes (pushNativeState fires often) write nothing.
    static func publish(tasks: SakinaTodayTasks,
                        context: PrayerContext?,
                        contextUpdatedAt: Double) {
        var mergedTasks = tasks.sanitized()
        var mergedContext = PrayerContext.validated(context)
        var mergedContextAt = contextUpdatedAt
        if let existing = read(force: true) {
            if existing.tasks.date == mergedTasks.date,
               existing.tasks.updatedAt > mergedTasks.updatedAt {
                mergedTasks = existing.tasks
            }
            if existing.contextUpdatedAt > mergedContextAt {
                mergedContext = existing.context
                mergedContextAt = existing.contextUpdatedAt
            }
        }
        // Skip only when the channel already holds exactly this;
        // a per-process memory alone would never refill a channel
        // that was cleared outside the app.
        if let existing = read(force: true),
           existing.tasks == mergedTasks,
           existing.context == mergedContext,
           existing.contextUpdatedAt == mergedContextAt {
            lock.lock(); lastPublished = existing; lock.unlock()
            return
        }
        let envelope = Envelope(
            updatedAt: Date().timeIntervalSince1970 * 1000,
            tasks: mergedTasks, context: mergedContext,
            contextUpdatedAt: mergedContextAt)
        guard let data = try? JSONEncoder().encode(envelope),
              data.count <= 65_536,
              let board = UIPasteboard(name: pasteboardName,
                                       create: true)
        else { return }
        board.setData(data, forPasteboardType: dataType)
        lock.lock()
        cached = envelope; cachedAt = Date(); lastPublished = envelope
        lock.unlock()
    }

    /// Publish whatever this process currently holds (app push).
    static func publishCurrent() {
        let current = PrayerContext.currentWithStamp
        publish(tasks: SakinaTodayTasks.load(),
                context: current.context,
                contextUpdatedAt: current.updatedAt)
    }
}

/// Native audio engine used by widget intents (and lock-screen commands).
/// The web UI remains the in-app player; the bridge keeps this state in sync
/// so the widget can take over playback without opening the app.
extension Notification.Name {
    /// Posted after every native playback change so the app can push
    /// the fresh state into the web UI (__sakinaNativePlayback).
    static let sakinaPlaybackChanged = Notification.Name("sakinaPlaybackChanged")
}

final class NativePlayer: NSObject, @unchecked Sendable {
    static let shared = NativePlayer()
    private var player: AVPlayer?
    private var itemStatusObservation: NSKeyValueObservation?
    private var artworkCache: [String: MPMediaItemArtwork] = [:]
    private var endObserver: NSObjectProtocol?
    private var stallObserver: NSObjectProtocol?
    private var failObserver: NSObjectProtocol?
    private var remoteConfigured = false
    private var sessionObserversConfigured = false
    /// True only when an interruption (call etc.) paused us, so the
    /// matching interruption-ended may resume — a user pause never does.
    private var resumeAfterInterruption = false
    /// Native sleep timer for widget-owned playback (1.2.4): the
    /// page's own timer cannot stop the native engine once the app
    /// is closed, so "minutes"/"surah" are enforced here. Pausing
    /// freezes the countdown; playing resumes it.
    private var sleepMode = "off"
    private var sleepTotal: TimeInterval = 0
    private var sleepRemaining: TimeInterval = 0
    private var sleepUntil: TimeInterval?
    private var sleepTask: Task<Void, Never>?

    var sleepSnapshot: [String: Any] {
        guard sleepMode != "off" else { return [:] }
        var state: [String: Any] = ["mode": sleepMode,
                                    "total": sleepTotal,
                                    "remaining": sleepRemaining]
        if let sleepUntil {
            let remaining = max(
                0, sleepUntil - ProcessInfo.processInfo.systemUptime)
            state["remaining"] = remaining
            state["deadline"] =
                Date().timeIntervalSince1970 + remaining
        }
        return state
    }
    @MainActor
    func setSleep(mode: String, seconds: Double) {
        // Only the native engine's own playback can be sleep-timed;
        // web-owned playback keeps the page's timer.
        guard SakinaState.nativeActive else { return }
        clearSleep()
        if mode == "surah" { sleepMode = mode }
        if mode == "minutes", seconds.isFinite,
           (1...7200).contains(seconds) {
            sleepMode = mode
            sleepTotal = seconds; sleepRemaining = seconds
            if SakinaState.isPlaying { startSleepCountdown() }
        }
        notifyChanged()
    }
    @MainActor
    private func clearSleep() {
        sleepTask?.cancel(); sleepTask = nil
        sleepMode = "off"; sleepTotal = 0
        sleepRemaining = 0; sleepUntil = nil
    }
    @MainActor
    private func pauseSleepCountdown() {
        guard let sleepUntil else { return }
        sleepRemaining = max(
            0, sleepUntil - ProcessInfo.processInfo.systemUptime)
        self.sleepUntil = nil
        sleepTask?.cancel(); sleepTask = nil
    }
    @MainActor
    private func startSleepCountdown() {
        guard sleepMode == "minutes", sleepUntil == nil else { return }
        if sleepRemaining <= 0 { clearSleep(); pause(); return }
        sleepUntil = ProcessInfo.processInfo.systemUptime
            + sleepRemaining
        let nanoseconds = UInt64(sleepRemaining * 1e9)
        sleepTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(nanoseconds: nanoseconds)
            } catch { return }
            guard let self, !Task.isCancelled else { return }
            self.clearSleep(); self.pause()
            SakinaWidgetKinds.reloadPlayer()
        }
    }

    /// Interruption (phone call) + route change (headphones unplugged):
    /// without these the stored state kept claiming "playing" while iOS
    /// had paused the player, and playback never resumed after a call.
    @MainActor
    private func configureSessionObservers() {
        guard !sessionObserversConfigured else { return }
        sessionObserversConfigured = true
        let center = NotificationCenter.default
        center.addObserver(forName: AVAudioSession.interruptionNotification,
                           object: AVAudioSession.sharedInstance(),
                           queue: .main) { [weak self] note in
            guard let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey]
                    as? UInt,
                  let type = AVAudioSession.InterruptionType(rawValue: raw)
            else { return }
            let optionsRaw = note.userInfo?[AVAudioSessionInterruptionOptionKey]
                as? UInt ?? 0
            let shouldResume = AVAudioSession.InterruptionOptions(
                rawValue: optionsRaw).contains(.shouldResume)
            Task { @MainActor in
                guard let self else { return }
                switch type {
                case .began:
                    if self.player?.timeControlStatus == .playing
                        || SakinaState.isPlaying {
                        self.pause()
                        // After pause(): a later user pause clears this.
                        self.resumeAfterInterruption = true
                    }
                case .ended:
                    if self.resumeAfterInterruption, shouldResume {
                        self.resumeAfterInterruption = false
                        self.play()
                    } else {
                        self.resumeAfterInterruption = false
                    }
                @unknown default: break
                }
            }
        }
        center.addObserver(forName: AVAudioSession.routeChangeNotification,
                           object: AVAudioSession.sharedInstance(),
                           queue: .main) { [weak self] note in
            guard let raw = note.userInfo?[AVAudioSessionRouteChangeReasonKey]
                    as? UInt,
                  AVAudioSession.RouteChangeReason(rawValue: raw)
                    == .oldDeviceUnavailable else { return }
            Task { @MainActor in self?.pause() }
        }
    }

    @MainActor
    func handle(_ action: String) {
        switch action {
        case "playpause", "resume":
            if player?.timeControlStatus == .playing { pause() } else { play() }
        case "next": step(1)
        case "prev": step(-1)
        case "shuffle":
            let q = SakinaState.queue
            if q.count > 1 {
                var i = Int.random(in: 0..<q.count)
                if i == SakinaState.index { i = (i + 1) % q.count }
                SakinaState.index = i; SakinaState.position = 0; loadAndPlay()
            } else { play() }
        case "repeat":
            SakinaState.repeatOne.toggle()
        case "stop":
            // Page started its own track: native must not double-play.
            clearSleep(); pause(); SakinaState.nativeActive = false
        default: break
        }
        notifyChanged()
        SakinaWidgetKinds.reloadPlayer()
    }

    @MainActor
    func seek(to seconds: Double) {
        let target = SakinaState.cleanSeconds(seconds)
        SakinaState.position = target
        SakinaState.updatedAt = Date().timeIntervalSince1970
        // No native player = the web page (or nothing) owns playback.
        // A seek must only move the stored spot; starting native
        // playback here double-played over the page / started audio
        // the user never asked to play. If web playback is running,
        // livePosition now counts from the new spot.
        if let player {
            player.seek(to: CMTime(seconds: target, preferredTimescale: 600))
            if SakinaState.isPlaying { player.play() }
            if let track = SakinaState.current { updateNowPlaying(track) }
        }
        notifyChanged()
    }

    @MainActor
    func playQueueIndex(_ i: Int) {
        let q = SakinaState.queue
        guard q.indices.contains(i) else { return }
        SakinaState.index = i; SakinaState.position = 0
        loadAndPlay()
        notifyChanged()
        SakinaWidgetKinds.reloadPlayer()
    }

    func notifyChanged() {
        NotificationCenter.default.post(name: .sakinaPlaybackChanged, object: nil)
    }

    @MainActor
    private func play() {
        guard let track = SakinaState.current, let url = URL(string: track.url),
              url.scheme == "https" || url.scheme == "http" else {
            // Nothing playable: never leave nativeActive claiming the
            // native engine owns playback (it blocks page sync).
            SakinaState.isPlaying = false
            SakinaState.nativeActive = false
            SakinaState.updatedAt = Date().timeIntervalSince1970
            notifyChanged()
            return
        }
        configureSession(); configureRemote(); configureSessionObservers()
        if player == nil || (player?.currentItem?.asset as? AVURLAsset)?.url != url {
            loadAndPlay(); return
        }
        player?.play()
        SakinaState.isPlaying = true
        SakinaState.nativeActive = true
        SakinaState.updatedAt = Date().timeIntervalSince1970
        startSleepCountdown()
        updateNowPlaying(track)
        notifyChanged()
    }

    @MainActor
    private func pause() {
        pauseSleepCountdown()
        resumeAfterInterruption = false
        if let t = player?.currentTime().seconds, t.isFinite { SakinaState.position = t }
        player?.pause()
        SakinaState.isPlaying = false
        SakinaState.updatedAt = Date().timeIntervalSince1970
        if let track = SakinaState.current { updateNowPlaying(track) }
        notifyChanged()
    }

    @MainActor
    private func step(_ delta: Int) {
        let q = SakinaState.queue
        guard !q.isEmpty else { return }
        // Restart current if well into it and going back, like music
        // players. Position falls back to the stored live position
        // when no native player exists yet (web-owned playback), and
        // the restart updates the full stored state — it used to seek
        // + play while isPlaying/updatedAt/now-playing kept claiming
        // the old spot (or paused).
        var elapsed = SakinaState.livePosition
        if let t = player?.currentTime().seconds, t.isFinite { elapsed = t }
        if delta < 0, elapsed > 5 {
            SakinaState.position = 0
            SakinaState.updatedAt = Date().timeIntervalSince1970
            if let player {
                player.seek(to: .zero)
                player.play()
                SakinaState.isPlaying = true
                SakinaState.nativeActive = true
                startSleepCountdown()
                if let track = SakinaState.current { updateNowPlaying(track) }
            } else {
                loadAndPlay() // sets playing state + now-playing itself
            }
            notifyChanged()
            return
        }
        SakinaState.index = (SakinaState.index + delta + q.count) % q.count
        SakinaState.position = 0
        loadAndPlay()
    }

    /// A track that fails to load must release native ownership:
    /// nativeActive stuck true blocked every page sync and froze
    /// the mini player on a dead track (audit high 22).
    @MainActor
    private func handleLoadFailure() {
        pauseSleepCountdown()
        SakinaState.isPlaying = false
        SakinaState.nativeActive = false
        SakinaState.updatedAt = Date().timeIntervalSince1970
        if let track = SakinaState.current { updateNowPlaying(track) }
        notifyChanged()
        SakinaWidgetKinds.reloadPlayer()
    }

    @MainActor
    private func loadAndPlay() {
        guard let track = SakinaState.current, let url = URL(string: track.url),
              url.scheme == "https" || url.scheme == "http" else {
            handleLoadFailure()
            return
        }
        configureSession(); configureRemote(); configureSessionObservers()
        let item = AVPlayerItem(url: url)
        if let player { player.replaceCurrentItem(with: item) }
        else { player = AVPlayer(playerItem: item) }
        player?.automaticallyWaitsToMinimizeStalling = true
        for observer in [endObserver, stallObserver, failObserver] {
            if let observer { NotificationCenter.default.removeObserver(observer) }
        }
        // Stall (network): keep the user's playing intent, nudge the
        // player once; automaticallyWaitsToMinimizeStalling does the rest.
        stallObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemPlaybackStalled, object: item,
            queue: .main) { [weak self] _ in
            Task { @MainActor in
                guard SakinaState.isPlaying else { return }
                self?.player?.play()
                self?.notifyChanged()
            }
        }
        // Hard failure mid-playback: stop claiming "playing" and
        // release native ownership so the page can take over again.
        failObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemFailedToPlayToEndTime, object: item,
            queue: .main) { [weak self] _ in
            Task { @MainActor in self?.handleLoadFailure() }
        }
        // Initial-load failure never posts FailedToPlayToEndTime; it
        // only flips item.status to .failed. Observe it, and use
        // readyToPlay to fill in duration/artwork in Now Playing.
        itemStatusObservation?.invalidate()
        itemStatusObservation = item.observe(\.status,
                                             options: [.new]) {
            [weak self] item, _ in
            Task { @MainActor in
                guard let self, self.player?.currentItem === item
                else { return }
                switch item.status {
                case .failed:
                    self.handleLoadFailure()
                case .readyToPlay:
                    let d = item.duration.seconds
                    if d.isFinite, d > 0 {
                        SakinaState.duration = d
                    }
                    if let track = SakinaState.current {
                        self.updateNowPlaying(track)
                    }
                default: break
                }
            }
        }
        endObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime, object: item, queue: .main) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                if self.sleepMode == "surah" {
                    // Sleep at end of surah wins over repeat/next.
                    self.clearSleep(); self.pause()
                    self.seek(to: 0)
                    SakinaWidgetKinds.reloadPlayer()
                } else if SakinaState.repeatOne {
                    SakinaState.position = 0; self.loadAndPlay()
                } else { self.step(1) }
            }
        }
        let pos = SakinaState.position
        if pos > 1 {
            player?.seek(to: CMTime(seconds: pos, preferredTimescale: 600))
        }
        player?.play()
        SakinaState.isPlaying = true
        SakinaState.nativeActive = true
        SakinaState.updatedAt = Date().timeIntervalSince1970
        startSleepCountdown()
        updateNowPlaying(track)
        startTimeObserver()
        notifyChanged()
    }

    /// Keep the stored spot fresh while playing, but at 15s — not
    /// every second. livePosition extrapolates between writes, and
    /// pause()/seek() persist the exact spot, so a 1s dual-store
    /// write loop bought nothing (audit high 21).
    private var timeObserver: Any?
    @MainActor
    private func startTimeObserver() {
        guard timeObserver == nil, let player else { return }
        timeObserver = player.addPeriodicTimeObserver(
            forInterval: CMTime(seconds: 15, preferredTimescale: 600),
            queue: .main) { t in
            guard SakinaState.isPlaying, t.seconds.isFinite else { return }
            SakinaState.position = t.seconds
            SakinaState.updatedAt = Date().timeIntervalSince1970
        }
    }

    private func configureSession() {
        let s = AVAudioSession.sharedInstance()
        try? s.setCategory(.playback, mode: .default)
        try? s.setActive(true)
    }

    @MainActor
    private func configureRemote() {
        guard !remoteConfigured else { return }
        remoteConfigured = true
        let c = MPRemoteCommandCenter.shared()
        c.playCommand.addTarget { [weak self] _ in self?.play(); return .success }
        c.pauseCommand.addTarget { [weak self] _ in self?.pause(); return .success }
        c.togglePlayPauseCommand.addTarget { [weak self] _ in
            self?.handle("playpause"); return .success }
        c.nextTrackCommand.addTarget { [weak self] _ in self?.step(1); return .success }
        c.previousTrackCommand.addTarget { [weak self] _ in self?.step(-1); return .success }
        c.changePlaybackPositionCommand.addTarget { [weak self] event in
            guard let e = event as? MPChangePlaybackPositionCommandEvent
            else { return .commandFailed }
            self?.seek(to: e.positionTime); return .success }
    }

    private func updateNowPlaying(_ track: SakinaTrack) {
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: track.title,
            MPMediaItemPropertyArtist: track.reciter,
            MPNowPlayingInfoPropertyPlaybackRate: SakinaState.isPlaying ? 1.0 : 0.0,
            MPNowPlayingInfoPropertyElapsedPlaybackTime:
                SakinaState.cleanSeconds(SakinaState.livePosition),
        ]
        // Duration: live item first, stored duration as fallback so
        // the lock screen shows a scrubber before the item is ready.
        var duration = SakinaState.duration
        if let d = player?.currentItem?.duration.seconds,
           d.isFinite, d > 0 {
            duration = SakinaState.cleanSeconds(d)
            if abs(duration - SakinaState.duration) > 0.5 {
                SakinaState.duration = duration
            }
        }
        if duration > 0 {
            info[MPMediaItemPropertyPlaybackDuration] = duration
        }
        if let art = track.artwork, let cached = artworkCache[art] {
            info[MPMediaItemPropertyArtwork] = cached
        } else if let art = track.artwork {
            fetchArtwork(art, forTrackURL: track.url)
        }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
    }

    /// Cover art for Now Playing, fetched once per artwork URL
    /// (https only, size-capped) and downsampled by UIImage decode
    /// at display size via MPMediaItemArtwork's request handler.
    private func fetchArtwork(_ art: String, forTrackURL: String) {
        guard art.count <= 2048, let url = URL(string: art),
              url.scheme == "https" else { return }
        var request = URLRequest(url: url)
        request.timeoutInterval = 15
        URLSession.shared.dataTask(with: request) { [weak self] data, response, _ in
            guard let data, data.count < 2_000_000,
                  (response as? HTTPURLResponse)?.statusCode == 200,
                  let image = UIImage(data: data) else { return }
            let artwork = MPMediaItemArtwork(
                boundsSize: CGSize(width: 300, height: 300)) { _ in image }
            Task { @MainActor in
                guard let self else { return }
                self.artworkCache[art] = artwork
                if self.artworkCache.count > 8 {
                    self.artworkCache.removeAll()
                    self.artworkCache[art] = artwork
                }
                // Refresh only if this track is still current.
                if let current = SakinaState.current,
                   current.url == forTrackURL {
                    self.updateNowPlaying(current)
                }
            }
        }.resume()
    }
}

struct SakinaControlIntent: AudioPlaybackIntent {
    static var title: LocalizedStringResource = "التحكم في تلاوة سكينة"
    @Parameter(title: "الأمر") var action: String
    init() { action = "playpause" }
    init(action: String) { self.action = action }
    func perform() async throws -> some IntentResult {
        // Intents can be invoked with arbitrary parameters (Shortcuts):
        // only the known transport actions ever reach the player.
        let allowed = ["playpause", "resume", "next", "prev",
                       "shuffle", "repeat", "stop"]
        guard allowed.contains(action) else { return .result() }
        await NativePlayer.shared.handle(action)
        return .result()
    }
}

// MARK: - Adhan + adhkar notification settings (shared app/widget)

/// Per-prayer adhan broadcast + morning/evening adhkar reminders.
/// Stored in the App Group so widget toggles and the in-app settings
/// sheet stay in sync. Defaults: adhan on for every prayer,
/// adhkar morning 06:00 / evening 17:00.
enum SakinaNotify {
    /// 12-hour display with ص/م for notification text.
    static func fmt12(_ hhmm: String) -> String {
        let p = hhmm.split(separator: ":").compactMap { Int($0.filter(\.isNumber)) }
        guard p.count >= 2 else { return String(hhmm.prefix(5)) }
        let h = ((p[0] % 24) + 24) % 24
        return "\(h % 12 == 0 ? 12 : h % 12):" +
            String(format: "%02d", p[1]) + (h >= 12 ? " م" : " ص")
    }

    static let prayers = [("Fajr", "الفجر"), ("Dhuhr", "الظهر"), ("Asr", "العصر"),
                          ("Maghrib", "المغرب"), ("Isha", "العشاء")]
    private static var d: SakinaDefaults { SakinaShared.defaults }

    static var adhanMaster: Bool {
        get { d.object(forKey: "adhanMaster") as? Bool ?? true }
        set { d.set(newValue, forKey: "adhanMaster"); d.synchronize() }
    }
    /// Per-prayer switch as the user set it (ignores the master switch).
    static func rawAdhanOn(_ key: String) -> Bool {
        d.object(forKey: "adhan-\(key)") as? Bool ?? true
    }
    static func adhanOn(_ key: String) -> Bool { adhanMaster && rawAdhanOn(key) }
    static func setAdhan(_ key: String, _ on: Bool) {
        d.set(on, forKey: "adhan-\(key)"); d.synchronize()
    }
    /// Chosen adhan voice, synced from the page list. All keys match
    /// the page exactly. Notification sounds are bundled per voice as
    /// adhan-<key>.caf (28s, normalized). A chosen voice whose file
    /// is missing is an error (logged, adhan request skipped), never
    /// a silent fallback to adhan.caf / another muezzin.
    static let adhanVoices = ["makkah", "madinah", "aqsa", "azhar",
        "rifaat", "abdulbasit", "husary", "shuaisha", "mustafa",
        "afasy", "qatami", "dosari", "turkey"]
    /// Voices whose adhan-<key>.caf is actually in the app bundle.
    /// All 13 bundled 2026-12-25 (28s, mono 22050Hz, loudness-
    /// normalized from the same recordings the page streams), after
    /// the empty set made every native notification fall back to
    /// adhan.caf (Azhar) while the open page played the chosen
    /// muezzin — two adhans at once. Add a key here only together
    /// with its .caf file.
    static let bundledAdhanVoices: Set<String> = Set(adhanVoices)
    static var adhanMuezzin: String? {
        get {
            guard let v = d.string(forKey: "adhan-muezzin"),
                  adhanVoices.contains(v) else { return nil }
            return v
        }
        set {
            if let v = newValue, adhanVoices.contains(v) {
                d.set(v, forKey: "adhan-muezzin")
            } else {
                d.removeObject(forKey: "adhan-muezzin")
            }
            d.synchronize()
        }
    }
    /// Sound file for the saved voice: adhan-<id>.caf for the
    /// saved id, adhan.caf only when no voice was ever chosen.
    /// A saved id never maps to the generic file.
    static var adhanSoundName: String {
        guard let v = adhanMuezzin else { return "adhan.caf" }
        return "adhan-\(v).caf"
    }
    /// adhanSoundName when the matching clip is actually bundled,
    /// else nil + a log line. The scheduler uses this so a voice
    /// added to adhanVoices without its .caf fails loudly in the
    /// log and skips the adhan request instead of silently
    /// playing the generic adhan.caf (a different muezzin).
    /// Bundle membership is judged by bundledAdhanVoices, not by
    /// probing Bundle.main: this code also runs in the widget
    /// process, whose bundle does not contain the .caf files
    /// (iOS resolves notification sounds from the app bundle).
    static var adhanSoundNameIfBundled: String? {
        guard let v = adhanMuezzin else { return "adhan.caf" }
        guard bundledAdhanVoices.contains(v) else {
            NSLog("[Sakina] adhan voice %@ has no bundled "
                  + "adhan-%@.caf; skipping adhan sound "
                  + "(no generic fallback)",
                  v as NSString, v as NSString)
            return nil
        }
        return "adhan-\(v).caf"
    }
    /// Pre-prayer reminder lead time in minutes; 0 = off. Same choices
    /// as the page's «تنبيه قبل الصلاة» select. This setting existed only
    /// in the page (localStorage + a web Notification that can only fire
    /// while the page is open — and WKWebView has no Notification API),
    /// so it never reached the native scheduler and never fired.
    static let prePrayerChoices = [0, 5, 10, 15, 30]
    static var prePrayerMinutes: Int {
        get {
            let v = d.integer(forKey: "pre-prayer-minutes")
            return prePrayerChoices.contains(v) ? v : 0
        }
        set {
            d.set(prePrayerChoices.contains(newValue) ? newValue : 0,
                  forKey: "pre-prayer-minutes"); d.synchronize()
        }
    }

    static func adhkarOn(_ kind: String) -> Bool {
        d.object(forKey: "adhkar-\(kind)") as? Bool ?? true
    }
    static func setAdhkar(_ kind: String, _ on: Bool) { d.set(on, forKey: "adhkar-\(kind)"); d.synchronize() }
    static func adhkarTime(_ kind: String) -> (hour: Int, minute: Int) {
        let fallback = kind == "morning" ? (6, 0) : (17, 0)
        guard d.object(forKey: "adhkar-\(kind)-hour") != nil else { return fallback }
        let h = d.integer(forKey: "adhkar-\(kind)-hour")
        let m = d.integer(forKey: "adhkar-\(kind)-minute")
        // Never hand an out-of-range time to a notification trigger.
        guard (0...23).contains(h), (0...59).contains(m) else { return fallback }
        return (h, m)
    }
    static func setAdhkarTime(_ kind: String, hour: Int, minute: Int) {
        guard (0...23).contains(hour), (0...59).contains(minute) else { return }
        d.set(hour, forKey: "adhkar-\(kind)-hour")
        d.set(minute, forKey: "adhkar-\(kind)-minute")
        d.synchronize()
    }

    /// Daily-tasks reminders (مهام اليوم): master switch + today's
    /// completed keys synced from the page ("yyyy-MM-dd|morning,mushaf").
    /// Default OFF until the page/user actually syncs a choice: before
    /// any sync there is no consent to remind, and defaulting ON made
    /// reminders fire for a feature never enabled. A stored true (user
    /// really enabled it) is untouched.
    static var todayTasksReminders: Bool {
        get { d.object(forKey: "today-tasks-reminders") as? Bool ?? false }
        set { d.set(newValue, forKey: "today-tasks-reminders"); d.synchronize() }
    }
    static var todayTasksDone: String {
        get { d.string(forKey: "today-tasks-done") ?? "" }
        set { d.set(newValue, forKey: "today-tasks-done"); d.synchronize() }
    }
    static func todayTaskDone(_ key: String, on date: Date) -> Bool {
        SakinaTodayTasks.load(for: date).done.contains(key)
    }

    /// Smart daily wird (الورد اليومي) synced from the page: chosen
    /// amount/unit, reminder time and today's progress, so the closed-
    /// app reminder fires at his time with what is left + its virtue.
    static var smartWird: [String: Any] {
        get { d.dictionary(forKey: "smart-wird") ?? [:] }
        set { d.set(newValue, forKey: "smart-wird"); d.synchronize() }
    }
    /// Wird reminder switch: OFF when the key (or the whole sync) is
    /// absent — never remind about a wird that was never set up. A
    /// stored true from a real enable stays true.
    static var smartWirdRemind: Bool {
        smartWird["remind"] as? Bool ?? false
    }

    /// Salawat reminder interval in minutes; 0 = off (user picks in settings).
    static let salawatChoices = [0, 15, 30, 45, 60, 90, 120, 180]
    static var salawatInterval: Int {
        get {
            let v = d.integer(forKey: "salawat-interval")
            return salawatChoices.contains(v) ? v : 0
        }
        set {
            let v = salawatChoices.contains(newValue) ? newValue : 0
            // Anchor = when this interval was (re)started. The scheduler
            // must NOT reset a repeating time-interval trigger on every
            // app launch / unrelated settings change, or the reminder
            // would never fire for anyone who opens Sakina often.
            if v != salawatInterval {
                d.set(Date().timeIntervalSince1970, forKey: "salawat-anchor")
            }
            d.set(v, forKey: "salawat-interval"); d.synchronize()
        }
    }
    /// Salawat voice 1...4, all same phrase; 1 is the original recording.
    static let salawatVoices = [1, 2, 3, 4]
    static var salawatVoice: Int {
        get { let v = d.integer(forKey: "salawat-voice"); return salawatVoices.contains(v) ? v : 1 }
        set { d.set(salawatVoices.contains(newValue) ? newValue : 1, forKey: "salawat-voice"); d.synchronize() }
    }
    static var salawatSoundName: String {
        salawatVoice == 1 ? "salawat.caf" : "salawat-\(salawatVoice).caf"
    }
    static var salawatAnchor: Double {
        get { d.double(forKey: "salawat-anchor") }
        set { d.set(newValue, forKey: "salawat-anchor"); d.synchronize() }
    }
    /// Next expected salawat fire time, from the anchor + interval.
    static var salawatNextFire: Date? {
        let minutes = salawatInterval
        guard minutes > 0 else { return nil }
        let anchor = d.double(forKey: "salawat-anchor")
        guard anchor > 0 else { return nil }
        let step = TimeInterval(minutes * 60)
        var next = Date(timeIntervalSince1970: anchor).addingTimeInterval(step)
        while next <= Date() { next = next.addingTimeInterval(step) }
        return next
    }

    // MARK: Custom adhkar (user-written, with salawat)
    struct CustomDhikr: Codable, Identifiable, Equatable {
        var id: String
        var text: String
        var intervalMinutes: Int
        var enabled: Bool
        /// Ready-made dhikr key (see presetAdhkar) or nil for a
        /// user-written one. Presets carry a bundled recorded .caf,
        /// so their notification speaks even with the app closed,
        /// exactly like salawat; written ones keep TTS on tap.
        var preset: String? = nil
    }
    /// Ready-made adhkar with bundled recorded audio in Sakina/.
    static let presetAdhkar: [(key: String, text: String, sound: String)] = [
        ("subhanallah", "سبحان الله", "dhikr-subhanallah.caf"),
        ("alhamdulillah", "الحمد لله", "dhikr-alhamdulillah.caf"),
        ("la-ilaha-illa-allah", "لا إله إلا الله", "dhikr-la-ilaha-illa-allah.caf"),
        ("allahu-akbar", "الله أكبر", "dhikr-allahu-akbar.caf"),
        ("al-baqiyat", "سبحان الله والحمد لله ولا إله إلا الله والله أكبر", "dhikr-al-baqiyat.caf"),
    ]
    static func presetDhikr(_ key: String?) -> (key: String, text: String, sound: String)? {
        guard let key else { return nil }
        return presetAdhkar.first { $0.key == key }
    }
    static let customDhikrChoices = [15, 30, 45, 60, 90, 120, 180, 360]
    static var customAdhkar: [CustomDhikr] {
        get {
            guard let data = d.data(forKey: "custom-adhkar"),
                  let list = try? JSONDecoder().decode([CustomDhikr].self, from: data)
            else { return [] }
            return list.filter { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
                .map { var x = $0
                    if !customDhikrChoices.contains(x.intervalMinutes) { x.intervalMinutes = 60 }
                    if let p = presetDhikr(x.preset) { x.text = p.text } else { x.preset = nil }
                    x.text = String(x.text.prefix(300)); return x }
        }
        set {
            let clean = Array(newValue.prefix(20)).map { var x = $0
                if let p = presetDhikr(x.preset) { x.text = p.text } else { x.preset = nil }
                x.text = String(x.text.trimmingCharacters(in: .whitespacesAndNewlines).prefix(300))
                if !customDhikrChoices.contains(x.intervalMinutes) { x.intervalMinutes = 60 }
                return x }.filter { !$0.text.isEmpty }
            if let data = try? JSONEncoder().encode(clean) {
                d.set(data, forKey: "custom-adhkar")
            }
            d.synchronize()
        }
    }
    static var customAdhkarJSON: String {
        guard let data = try? JSONEncoder().encode(customAdhkar),
              let str = String(data: data, encoding: .utf8) else { return "[]" }
        return str
    }
    static func setCustomAdhkarJSON(_ json: String) {
        guard let data = json.data(using: .utf8),
              let list = try? JSONDecoder().decode([CustomDhikr].self, from: data)
        else { return }
        customAdhkar = list
    }

    // MARK: Adhkar/salawat schedule (v231)
    /// Separate start/end/interval per kind, user-tuned in the
    /// adhkar tab. When a kind's schedule is enabled it replaces
    /// that kind's plain repeating interval: events land inside
    /// the window only, and a salawat on the same minute as a
    /// dhikr shifts one minute later.
    struct ScheduleWindow: Codable, Equatable {
        var enabled: Bool
        var start: String
        var end: String
        var interval: Int
    }
    struct AdhkarSchedule: Codable, Equatable {
        var adhkar: ScheduleWindow
        var salawat: ScheduleWindow
        static let `default` = AdhkarSchedule(
            adhkar: .init(enabled: false, start: "06:00",
                          end: "22:00", interval: 60),
            salawat: .init(enabled: false, start: "06:30",
                           end: "22:30", interval: 60))
        var anyEnabled: Bool { adhkar.enabled || salawat.enabled }
    }
    static func validClock(_ v: String) -> Bool {
        let p = v.split(separator: ":").compactMap { Int($0) }
        return p.count == 2 && (0...23).contains(p[0])
            && (0...59).contains(p[1]) && v.count == 5
    }
    static var adhkarSchedule: AdhkarSchedule {
        get {
            guard let data = d.data(forKey: "adhkar-schedule"),
                  let raw = try? JSONDecoder()
                    .decode(AdhkarSchedule.self, from: data)
            else { return .default }
            func clean(_ w: ScheduleWindow,
                       _ fb: ScheduleWindow) -> ScheduleWindow {
                ScheduleWindow(
                    enabled: w.enabled,
                    start: validClock(w.start) ? w.start : fb.start,
                    end: validClock(w.end) ? w.end : fb.end,
                    interval: customDhikrChoices.contains(w.interval)
                        ? w.interval : fb.interval)
            }
            return AdhkarSchedule(
                adhkar: clean(raw.adhkar, AdhkarSchedule.default.adhkar),
                salawat: clean(raw.salawat,
                               AdhkarSchedule.default.salawat))
        }
        set {
            if let data = try? JSONEncoder().encode(newValue) {
                d.set(data, forKey: "adhkar-schedule")
            }
            d.synchronize()
        }
    }
    static var adhkarScheduleJSON: String {
        guard let data = try? JSONEncoder().encode(adhkarSchedule),
              let str = String(data: data, encoding: .utf8)
        else { return "{}" }
        return str
    }
    /// One day's scheduled minutes per kind, conflict-shifted.
    /// Adhkar labels rotate through the enabled custom adhkar.
    static func scheduleEvents()
        -> [(minute: Int, kind: String, dhikr: CustomDhikr?)] {
        let st = adhkarSchedule
        func minutes(_ t: String) -> Int {
            let p = t.split(separator: ":").compactMap { Int($0) }
            return p.count == 2 ? p[0] * 60 + p[1] : 0
        }
        var out: [(Int, String, CustomDhikr?)] = []
        let list = customAdhkar.filter(\.enabled)
        var i = 0
        func series(_ kind: String, _ w: ScheduleWindow) {
            guard w.enabled else { return }
            var end = minutes(w.end)
            let start = minutes(w.start)
            if end < start { end += 1440 }
            var m = start
            while m <= end {
                var dhikr: CustomDhikr? = nil
                if kind == "adhkar", !list.isEmpty {
                    dhikr = list[i % list.count]; i += 1
                }
                out.append((m % 1440, kind, dhikr))
                m += w.interval
            }
        }
        series("adhkar", st.adhkar)
        series("salawat", st.salawat)
        let taken = Set(out.filter { $0.1 == "adhkar" }.map(\.0))
        out = out.map { ev in
            ev.1 == "salawat" && taken.contains(ev.0)
                ? ((ev.0 + 1) % 1440, ev.1, ev.2) : ev
        }
        return out.sorted { $0.0 < $1.0 }
            .map { (minute: $0.0, kind: $0.1, dhikr: $0.2) }
    }
}


/// مهام اليوم — one shared state for the page, the interactive widget
/// and notification actions. Keys match the page exactly:
/// fajr/dhuhr/asr/maghrib/isha/morning/evening/listen/mushaf/salawat.
/// `updatedAt` is milliseconds since epoch (same clock as the page's
/// Date.now()) so web/native edits merge last-write-wins instead of
/// the page's load-time sync erasing a widget/notification check.
struct SakinaTodayTasks: Codable, Equatable {
    var date: String
    var done: [String]
    var salawat: Int
    var updatedAt: Double

    static let allKeys = ["fajr", "dhuhr", "asr", "maghrib", "isha",
                          "morning", "evening", "listen", "mushaf", "salawat"]
    static let labels: [String: String] = [
        "fajr": "الفجر", "dhuhr": "الظهر", "asr": "العصر",
        "maghrib": "المغرب", "isha": "العشاء",
        "morning": "أذكار الصباح", "evening": "أذكار المساء",
        "listen": "هدف الاستماع", "mushaf": "ورد المصحف",
        "salawat": "الصلاة على النبي ﷺ",
    ]
    static func dateKey(_ date: Date = Date()) -> String {
        SakinaShared.posixFormatter("yyyy-MM-dd").string(from: date)
    }
    static func fresh(for date: Date = Date()) -> SakinaTodayTasks {
        SakinaTodayTasks(date: dateKey(date), done: [], salawat: 0, updatedAt: 0)
    }
    /// State for a day. Only today is ever persisted; asking for
    /// tomorrow (widget timeline past midnight) yields a fresh day.
    static func load(for date: Date = Date()) -> SakinaTodayTasks {
        let wanted = dateKey(date)
        var local: SakinaTodayTasks?
        if let data = SakinaShared.defaults.data(forKey: "today-tasks-state"),
           let saved = try? JSONDecoder().decode(SakinaTodayTasks.self, from: data),
           saved.date == wanted {
            local = saved.sanitized()
        }
        // Pasteboard sync channel (1.2.6): a widget-button check
        // made while the App Group was unreachable lands here.
        // Newest updatedAt wins; the winner is persisted locally
        // (without re-publishing) so later loads are stable even
        // if the channel later fails. Channel failure = local.
        if let remote = SakinaPasteboardSync.read()?.tasks,
           remote.date == wanted,
           remote.updatedAt > (local?.updatedAt ?? -1) {
            let clean = remote.sanitized()
            if wanted == dateKey() { clean.persist() }
            return clean
        }
        if let local { return local }
        // Legacy page sync "yyyy-MM-dd|key,key" from before this model.
        let parts = SakinaNotify.todayTasksDone.split(separator: "|", maxSplits: 1)
        if parts.count == 2, String(parts[0]) == wanted {
            var legacy = fresh(for: date)
            legacy.done = parts[1].split(separator: ",").map(String.init)
            if legacy.done.contains("salawat") { legacy.salawat = 100 }
            return legacy.sanitized()
        }
        return fresh(for: date)
    }
    func sanitized() -> SakinaTodayTasks {
        var copy = self
        copy.done = SakinaTodayTasks.allKeys.filter { done.contains($0) }
        copy.salawat = min(1000, max(0, salawat))
        if copy.salawat >= 100, !copy.done.contains("salawat") {
            copy.done.append("salawat")
        }
        copy.done = SakinaTodayTasks.allKeys.filter { copy.done.contains($0) }
        return copy
    }
    /// Persist to the existing storage only (dual defaults +
    /// legacy string). Used when adopting a pasteboard state, so
    /// adoption never re-publishes and overwrites the channel.
    func persist() {
        let clean = sanitized()
        SakinaShared.defaults.set(try? JSONEncoder().encode(clean),
                                  forKey: "today-tasks-state")
        // Keep the legacy string in step for older page builds.
        SakinaNotify.todayTasksDone = clean.date + "|" + clean.done.joined(separator: ",")
        SakinaShared.defaults.synchronize()
    }
    /// Persist + publish to the pasteboard sync channel with the
    /// current prayer context, so the widget timeline sees this
    /// check (and the context) even with no working App Group.
    /// Covers page sync, notification «تم» and the widget task
    /// button, which all funnel through save().
    func save() {
        let clean = sanitized()
        clean.persist()
        let current = PrayerContext.currentWithStamp
        SakinaPasteboardSync.publish(tasks: clean,
                                     context: current.context,
                                     contextUpdatedAt: current.updatedAt)
    }
    private static func nowMs() -> Double { Date().timeIntervalSince1970 * 1000 }

    /// Toggle from the widget (works without opening the app).
    @discardableResult
    static func toggle(_ key: String) -> SakinaTodayTasks {
        var state = load()
        guard allKeys.contains(key) else { return state }
        if state.done.contains(key) {
            state.done.removeAll { $0 == key }
            if key == "salawat", state.salawat >= 100 { state.salawat = 99 }
        } else {
            state.done.append(key)
            if key == "salawat" { state.salawat = max(state.salawat, 100) }
        }
        state.updatedAt = nowMs()
        state.save()
        return state.sanitized()
    }
    /// «تم» from a notification. A stale notification tapped on a
    /// later day must not check off the new day's task.
    @discardableResult
    static func markDone(_ key: String, taskDate: String?) -> Bool {
        guard allKeys.contains(key) else { return false }
        if let taskDate, !taskDate.isEmpty, taskDate != dateKey() { return false }
        var state = load()
        if !state.done.contains(key) { state.done.append(key) }
        if key == "salawat" { state.salawat = max(state.salawat, 100) }
        state.updatedAt = nowMs()
        state.save()
        return true
    }
    /// «تم» on the interval salawat reminder counts one, toward 100.
    @discardableResult
    static func incrementSalawat() -> SakinaTodayTasks {
        var state = load()
        state.salawat = min(1000, state.salawat + 1)
        if state.salawat >= 100, !state.done.contains("salawat") {
            state.done.append("salawat")
        }
        state.updatedAt = nowMs()
        state.save()
        return state.sanitized()
    }
    /// Explicit full state from the page (bridge). Last write wins;
    /// a stale page load (updatedAt 0 / older) never erases a newer
    /// widget or notification check.
    static func applyWebState(date: String, done: [String],
                              salawat: Int, updatedAt rawUpdatedAt: Double) {
        guard date == dateKey(), rawUpdatedAt.isFinite else { return }
        // A far-future timestamp would win last-write-wins forever
        // and freeze out widget/notification checks; clamp to now
        // plus a small clock-skew allowance.
        let updatedAt = min(max(rawUpdatedAt, 0), nowMs() + 60_000)
        let current = load()
        guard updatedAt >= current.updatedAt else { return }
        var next = SakinaTodayTasks(date: date, done: done,
                                    salawat: salawat, updatedAt: updatedAt)
        // The page derives "listen" from listening minutes and
        // "salawat" from the counter; keep a manual widget check of
        // either unless this web state is strictly newer.
        if updatedAt == current.updatedAt {
            for key in ["listen", "salawat"] where current.done.contains(key) {
                if !next.done.contains(key) { next.done.append(key) }
            }
            next.salawat = max(next.salawat, current.salawat)
        }
        next.save()
    }
    /// Legacy page sync: union only, never removes a native check.
    static func mergeLegacyDone(_ value: String) {
        // Migration only: once the explicit state exists, a stale
        // legacy sync must not resurrect a task unchecked in the widget.
        guard SakinaShared.defaults.data(forKey: "today-tasks-state") == nil
        else { return }
        let parts = value.split(separator: "|", maxSplits: 1)
        guard parts.count == 2, String(parts[0]) == dateKey() else { return }
        var state = load()
        let before = state.done
        for key in parts[1].split(separator: ",").map(String.init)
        where allKeys.contains(key) && !state.done.contains(key) {
            state.done.append(key)
        }
        if state.done.contains("salawat") {
            state.salawat = max(state.salawat, 100)
        }
        if state.done != before {
            state.updatedAt = max(state.updatedAt, nowMs())
            state.save()
        }
    }
    var doneCount: Int { sanitized().done.count }
    func isDone(_ key: String) -> Bool { done.contains(key) }
}

/// Schedules native adhan broadcasts (adhan.caf, 28s — inside iOS's 30s
/// notification-sound limit) at each enabled prayer for the next 7 days,
/// plus daily morning/evening adhkar reminders at the chosen times.
/// Lives in Shared so widget toggle intents can reschedule immediately.
enum PrayerScheduler {

    // MARK: Audibility (best iOS allows without a Critical Alerts grant)
    //
    // Honest limit: NO notification can bypass the Ring/Silent switch
    // or a zero ringer volume except a Critical Alert, and Apple only
    // grants that entitlement (com.apple.developer.usernotifications.
    // critical-alerts) for health/safety/security apps after manual
    // review — it is NOT in this project and must not be added without
    // that grant (signing would fail / App Review would reject).
    // What we CAN do, and do here:
    //  - .timeSensitive: breaks through Focus + Scheduled Summary,
    //    lights the screen locked or unlocked, foreground banner+sound
    //    via AppDelegate.willPresent. It does NOT override Silent.
    //  - loud, normalized custom sounds (peak -0.5 dB).
    //  - IF Apple ever grants Critical Alerts and the user enables
    //    them, criticalAlertSetting == .enabled and we automatically
    //    upgrade to .critical + criticalSoundNamed(volume: 1.0),
    //    which DOES bypass Silent/Focus. Until then that branch is
    //    inert and nothing claims to bypass Silent.
    private static var criticalEnabled: Bool {
        SakinaShared.defaults.bool(forKey: "critical-alerts-enabled")
    }
    static func refreshCriticalSetting() {
        UNUserNotificationCenter.current().getNotificationSettings { st in
            SakinaShared.defaults.set(st.criticalAlertSetting == .enabled,
                                      forKey: "critical-alerts-enabled")
            SakinaShared.defaults.synchronize()
        }
    }
    /// Ask for alert+sound+badge+timeSensitive; ask for criticalAlert
    /// only if the system says it is supported (i.e. entitlement
    /// granted) — requesting it without the entitlement is pointless.
    static func requestAuthorization(_ done: @escaping (Bool) -> Void) {
        let center = UNUserNotificationCenter.current()
        center.getNotificationSettings { st in
            var options: UNAuthorizationOptions = [.alert, .sound, .badge, .timeSensitive]
            if st.criticalAlertSetting != .notSupported {
                options.insert(.criticalAlert)
            }
            center.requestAuthorization(options: options) { granted, _ in
                refreshCriticalSetting()
                done(granted)
            }
        }
    }
    /// Apply delivery level + sound. ONLY the adhan itself (and its
    /// explicit test) is time-sensitive / critical: everything else
    /// — pre-prayer, adhkar, salawat, custom dhikr, task reminders —
    /// is .active, so it respects Focus instead of breaking through
    /// it many times a day (audit high 20).
    static func applyAudible(_ content: UNMutableNotificationContent,
                             soundName: String,
                             adhan: Bool = false) {
        content.relevanceScore = adhan ? 1.0 : 0.5
        if adhan, criticalEnabled {
            content.interruptionLevel = .critical
            content.sound = UNNotificationSound.criticalSoundNamed(
                UNNotificationSoundName(soundName), withAudioVolume: 1.0)
        } else {
            content.interruptionLevel = adhan ? .timeSensitive : .active
            content.sound = UNNotificationSound(
                named: UNNotificationSoundName(soundName))
        }
    }

    // MARK: «تم» notification actions (no need to open Sakina)
    static let taskDoneCategory = "SAKINA_TASK_DONE"
    static let salawatCountCategory = "SAKINA_SALAWAT_COUNT"
    static let customDhikrCategory = "SAKINA_CUSTOM_DHIKR"
    static let doneActionID = "SAKINA_DONE"
    /// Registering categories is idempotent. The action has no
    /// .foreground option, so iOS delivers it to the delegate in the
    /// background; the user checks the task off from the notification
    /// itself, locked or unlocked, without opening Sakina.
    static func registerCategories() {
        let done = UNNotificationAction(identifier: doneActionID,
                                        title: "تم ✓", options: [])
        let taskCategory = UNNotificationCategory(
            identifier: taskDoneCategory, actions: [done],
            intentIdentifiers: [], options: [])
        let salawatCategory = UNNotificationCategory(
            identifier: salawatCountCategory, actions: [done],
            intentIdentifiers: [], options: [])
        let dhikrCategory = UNNotificationCategory(
            identifier: customDhikrCategory, actions: [done],
            intentIdentifiers: [], options: [])
        UNUserNotificationCenter.current()
            .setNotificationCategories([taskCategory, salawatCategory, dhikrCategory])
    }
    /// Stamp a notification with its task so «تم» knows what to
    /// check. taskDate pins it to its day (stale taps are ignored).
    static func stampTask(_ content: UNMutableNotificationContent,
                          key: String, date: Date? = nil,
                          countSalawat: Bool = false) {
        content.categoryIdentifier = countSalawat
            ? salawatCountCategory : taskDoneCategory
        var info: [String: Any] = ["taskKey": key]
        if let date { info["taskDate"] = SakinaTodayTasks.dateKey(date) }
        if countSalawat { info["taskAction"] = "incrementSalawat" }
        content.userInfo = info
    }

    // scheduleAll() is called from app launch, view appearance, settings
    // changes and widget intents — sometimes several at once. Serialize
    // and coalesce bursts so startup never does this work twice (or on
    // the critical launch path: callers also defer it, see AppDelegate).
    // Callers that must not refresh UI/widgets before the new schedule
    // is actually in place (widget «تم»/toggle intents) pass a
    // completion or await scheduleAllAndWait(); completions queued
    // during a run fire only after the coalesced rerun that reflects
    // the latest state, on the main queue.
    private static let gate = NSLock()
    private static var inFlight = false
    private static var rerunRequested = false
    private static var pendingCompletions: [() -> Void] = []

    static func scheduleAll(completion: (() -> Void)? = nil) {
        gate.lock()
        if let completion { pendingCompletions.append(completion) }
        if inFlight { rerunRequested = true; gate.unlock(); return }
        inFlight = true
        gate.unlock()
        runScheduleAll()
    }

    /// Async form for intents: returns when scheduling (including any
    /// coalesced rerun) has finished, so the widget reload that
    /// follows shows the post-toggle state, not the pre-toggle one.
    static func scheduleAllAndWait() async {
        await withCheckedContinuation { continuation in
            scheduleAll { continuation.resume() }
        }
    }

    private static func runScheduleAll() {
        scheduleAllNow {
            gate.lock()
            if rerunRequested {
                rerunRequested = false
                gate.unlock()
                runScheduleAll()
                return
            }
            inFlight = false
            let completions = pendingCompletions
            pendingCompletions = []
            gate.unlock()
            DispatchQueue.main.async {
                for completion in completions { completion() }
            }
        }
    }

    // MARK: iOS 64-notification budget
    //
    // iOS keeps at most 64 pending requests per app and silently drops
    // the rest, so the whole schedule is budgeted before anything is
    // added. Repeating triggers (adhkar/salawat/custom) count 1 each.
    // Worst case before this budget: adhan+pre-prayer 5d×10=50 +
    // adhkar 2 + salawat 1 + custom 20 + tasks 3d×3=9 = 82 > 64.
    // Allocation: fixed repeating first (≤2+1+20=23), then day by day
    // nearest-first — each day's adhan/pre-prayer before that day's
    // tasks, nearer days before farther ones — with any leftover
    // slots spent on the nearest events of the next prayer day, then
    // the next task day. One slot is held back for a user-tapped test
    // notification, so the total including a test stays ≤64.
    // Worst case (20 custom, pre-prayer on): fixed 23, remaining
    // 62−23=39 → 3 full days ×(10 prayer+3 tasks)=39 = 62 scheduled
    // + 1 horizon warning + 1 test = 64. ✓
    // No custom, pre-prayer on: fixed 3 → 5 prayer days (50) +
    // 3 task days (9) = 62 total. Adhan-only, no custom: fixed 3 →
    // 7 prayer days (35) + 3 task days (9) = 47 total.
    // scheduleAll refills on launch/settings change/notification
    // action, so a shortened horizon rolls forward instead of ending.
    struct NotificationBudget {
        var prayerDays: Int       // full days of adhan/pre-prayer
        var extraPrayerEvents: Int // nearest events of the next day
        var taskDays: Int         // full days of task reminders
        var extraTaskEvents: Int  // nearest events of the next day
        var prayerHorizon: Int { prayerDays + (extraPrayerEvents > 0 ? 1 : 0) }
    }
    static func notificationBudget() -> NotificationBudget {
        let enabledPrayers = SakinaNotify.prayers
            .filter { SakinaNotify.rawAdhanOn($0.0) }.count
        let preMinutes = SakinaNotify.prePrayerMinutes
        let prayerPerDay = enabledPrayers
            * ((SakinaNotify.adhanMaster ? 1 : 0) + (preMinutes > 0 ? 1 : 0))
        let tasksPerDay = SakinaNotify.todayTasksReminders
            ? 2 + (SakinaNotify.smartWirdRemind ? 1 : 0) : 0
        let sched = SakinaNotify.adhkarSchedule
        let fixed = ["morning", "evening"]
            .filter { SakinaNotify.adhkarOn($0) }.count
            + (sched.salawat.enabled ? 0
               : (SakinaNotify.salawatInterval > 0 ? 1 : 0))
            + (sched.adhkar.enabled ? 0
               : SakinaNotify.customAdhkar.filter(\.enabled).count)
            + (sched.anyEnabled ? PrayerScheduler.scheduleSlots : 0)
        var remaining = max(0, 62 - fixed) // 64 cap − test − horizon-warning slots
        let basePrayerDays = preMinutes > 0 ? 5 : 7
        let baseTaskDays = 3
        var budget = NotificationBudget(prayerDays: 0, extraPrayerEvents: 0,
                                        taskDays: 0, extraTaskEvents: 0)
        for day in 0..<max(basePrayerDays, baseTaskDays) {
            if day < basePrayerDays, prayerPerDay > 0,
               budget.prayerDays == day, remaining >= prayerPerDay {
                budget.prayerDays += 1
                remaining -= prayerPerDay
            }
            if day < baseTaskDays, tasksPerDay > 0,
               budget.taskDays == day, remaining >= tasksPerDay {
                budget.taskDays += 1
                remaining -= tasksPerDay
            }
        }
        if budget.prayerDays < basePrayerDays, prayerPerDay > 0, remaining > 0 {
            budget.extraPrayerEvents = min(remaining, prayerPerDay)
            remaining -= budget.extraPrayerEvents
        }
        if budget.taskDays < baseTaskDays, tasksPerDay > 0, remaining > 0 {
            budget.extraTaskEvents = min(remaining, tasksPerDay)
            remaining -= budget.extraTaskEvents
        }
        return budget
    }

    private static func scheduleAllNow(done: @escaping () -> Void) {
        registerCategories()
        refreshCriticalSetting()
        let center = UNUserNotificationCenter.current()
        // Never add pending requests the user has not authorized:
        // permission is requested only on an explicit enable/test
        // (audit high 20), and phantom requests added before that
        // would sit in the 64-slot budget undelivered. The explicit
        // path that grants permission schedules right after granting.
        center.getNotificationSettings { settings in
            switch settings.authorizationStatus {
            case .authorized, .provisional, .ephemeral:
                scheduleAllAuthorized(center: center, done: done)
            default:
                done()
            }
        }
    }

    private static func scheduleAllAuthorized(
        center: UNUserNotificationCenter, done: @escaping () -> Void) {
        center.getPendingNotificationRequests { pending in
            let ids = pending.map(\.identifier)
            // Drop dated prayer/task requests whose day has passed and
            // legacy offset ids beyond any horizon, so pending requests
            // cannot accumulate across days / version changes. Future
            // dated requests stay: a failed fetch must not cancel them.
            let todayKey = SakinaTodayTasks.dateKey()
            // Never nil since 1.2.6 (fallback chain ends at Rafha),
            // so adhan scheduling always has a real context.
            let prayerContext = PrayerContext.current
            let prayerNow = Date()
            let prayerToday = prayerContext.civilDate(prayerNow)
            let previousContextKey = SakinaShared.sharedPrayerDefaults?
                .string(forKey: "prayer-schedule-context-v3")
                ?? SakinaShared.defaults
                    .string(forKey: "prayer-schedule-context-v3")
            let prayerChanged = previousContextKey != prayerContext.key
            if prayerChanged {
                center.removePendingNotificationRequests(
                    withIdentifiers: ids.filter {
                        $0.hasPrefix("prayer-") && !$0.hasSuffix("-test")
                    })
                if let store = SakinaShared.sharedPrayerDefaults {
                    store.set(prayerContext.key,
                              forKey: "prayer-schedule-context-v3")
                    store.synchronize()
                }
                SakinaShared.defaults.set(
                    prayerContext.key,
                    forKey: "prayer-schedule-context-v3")
            }
            center.removePendingNotificationRequests(withIdentifiers: ids.filter { id in
                guard id.hasPrefix("prayer-") || id.hasPrefix("task-"),
                      !id.hasSuffix("-test") else { return false }
                let suffix = String(id.suffix(10))
                if suffix.count == 10, suffix.allSatisfy({ $0.isNumber || $0 == "-" }),
                   suffix.contains("-") {
                    return suffix < (id.hasPrefix("prayer-")
                                     ? prayerToday : todayKey)
                }
                // Legacy offset form prayer-<key>-<0...6>: keep only the
                // offsets this run is about to replace/remove itself.
                if let last = id.split(separator: "-").last,
                   let offset = Int(last) { return offset > 6 }
                return false
            })
            // Adhkar need no network: replace them immediately. Exact
            // ids only — the old "adhkar-" prefix also deleted a pending
            // adhkar-test the user had just asked for.
            center.removePendingNotificationRequests(
                withIdentifiers: ["adhkar-morning", "adhkar-evening"])
            scheduleAdhkar(center)
            let sched = SakinaNotify.adhkarSchedule
            // v235: schedule is the only timing reference; per-dhikr
            // interval requests are always removed, never re-armed.
            center.removePendingNotificationRequests(
                withIdentifiers: ids.filter {
                    $0.hasPrefix("custom-dhikr-")
                        && !$0.hasPrefix("custom-dhikr-sched-") })
            center.removePendingNotificationRequests(withIdentifiers: ids.filter {
                $0.hasPrefix("task-")
            })
            // One budget for the whole schedule (see notificationBudget):
            // tasks and prayer days shrink together when many custom
            // adhkar are enabled, instead of iOS dropping the tail.
            let budget = notificationBudget()
            scheduleTodayTasks(center, days: budget.taskDays,
                               extraEvents: budget.extraTaskEvents)
            // Salawat: a repeating UNTimeInterval trigger restarts its
            // countdown every time it is re-added. scheduleAll() runs on
            // every launch and every settings change, so blindly
            // replacing it meant the interval never elapsed. Keep the
            // existing request untouched when it already matches the
            // chosen interval; only replace on an actual change/off.
            center.removePendingNotificationRequests(
                withIdentifiers: ids.filter {
                    $0.hasPrefix("salawat-sched-")
                        || $0.hasPrefix("custom-dhikr-sched-") })
            if sched.anyEnabled {
                scheduleAdhkarSalawat(center)
            }
            // v235: no salawat interval fallback either.
            let wanted = 0
            let existing = pending.first { $0.identifier == "salawat-reminder" }
            let existingInterval = (existing?.trigger
                as? UNTimeIntervalNotificationTrigger)?.timeInterval
            if wanted > 0, let existingInterval,
               abs(existingInterval - TimeInterval(wanted * 60)) < 1,
               SakinaShared.defaults.integer(forKey: "salawat-scheduled-voice") == SakinaNotify.salawatVoice,
               SakinaShared.defaults.integer(forKey: "salawat-scheduled-audible") == 5 {
                // Already counting down correctly — leave it alone.
                // Backfill the anchor for schedules created by older
                // versions so the card can show the next fire time.
                if SakinaNotify.salawatAnchor == 0,
                   let next = (existing?.trigger as? UNTimeIntervalNotificationTrigger)?.nextTriggerDate() {
                    SakinaNotify.salawatAnchor =
                        next.timeIntervalSince1970 - existingInterval
                }
            } else {
                center.removePendingNotificationRequests(
                    withIdentifiers: ["salawat-reminder"])
                scheduleSalawat(center)
            }
            // Pre-prayer reminders are independent of the adhan master
            // switch (the user picked a lead time explicitly), but they
            // respect each prayer's own toggle below.
            let preMinutes = SakinaNotify.prePrayerMinutes
            guard SakinaNotify.adhanMaster || preMinutes > 0,
                  budget.prayerHorizon > 0 else {
                center.removePendingNotificationRequests(withIdentifiers: ids.filter {
                    $0.hasPrefix("prayer-") && !$0.hasSuffix("-test")
                } + ["adhan-horizon-warning"])
                done()
                return
            }
            scheduleHorizonWarning(center, context: prayerContext,
                                   horizonDays: budget.prayerHorizon)
            // Adhan: only replace a day's notifications AFTER its timings
            // are in hand (network or cache). The old code deleted every
            // pending adhan first, so one failed fetch on app open silently
            // cancelled the adhan until the next successful open.
            // Horizon comes from the 64-cap budget: full prayer days
            // plus, when slots remain, the nearest events of one more
            // day. Requests outside that horizon — or for a prayer /
            // kind just switched off — are pruned up front even if the
            // fetch then fails, so a settings change can never leave
            // the pending total over the cap.
            let horizon = budget.prayerHorizon
            let horizonEndKey = prayerContext.calendar.date(
                byAdding: .day, value: horizon, to: prayerNow)
                .map { prayerContext.civilDate($0) } ?? prayerToday
            center.removePendingNotificationRequests(withIdentifiers:
                ids.filter { id in
                    guard id.hasPrefix("prayer-"),
                          !id.hasSuffix("-test") else { return false }
                    let suffix = String(id.suffix(10))
                    if suffix.count == 10,
                       suffix.allSatisfy({ $0.isNumber || $0 == "-" }),
                       suffix.contains("-") {
                        if suffix >= horizonEndKey { return true }
                    } else if let last = id.split(separator: "-").last,
                              let offset = Int(last), offset >= horizon {
                        return true // legacy offset id beyond horizon
                    }
                    let parts = id.split(separator: "-").map(String.init)
                    let isPre = parts.count > 2 && parts[1] == "pre"
                    if isPre, preMinutes == 0 { return true }
                    if !isPre, !SakinaNotify.adhanMaster { return true }
                    let key = isPre ? parts[2] : (parts.count > 1 ? parts[1] : "")
                    if SakinaNotify.prayers.contains(where: { $0.0 == key }),
                       !SakinaNotify.rawAdhanOn(key) { return true }
                    return false
                })
            // Hold the scheduleAll gate until every fetch has landed;
            // releasing it early let a rerun interleave remove/add with
            // this run and delete or duplicate freshly added requests.
            // Resolve the saved voice's clip once per run: nil
            // (chosen voice, missing .caf) logs inside
            // adhanSoundNameIfBundled and skips adhan requests
            // below; pre-prayer reminders still schedule. Never a
            // silent generic fallback to another muezzin.
            let adhanSound = SakinaNotify.adhanSoundNameIfBundled
            let finishLock = NSLock()
            var remaining = horizon
            func fetchDone() {
                finishLock.lock(); remaining -= 1
                let last = remaining == 0; finishLock.unlock()
                if last { done() }
            }
            for dayOffset in 0..<horizon {
                guard let date = prayerContext.calendar.date(
                    byAdding: .day, value: dayOffset, to: prayerNow)
                else { fetchDone(); continue }
                let dateKey = prayerContext.civilDate(date)
                fetchTimings(date: date, context: prayerContext) { timings in
                    defer { fetchDone() }
                    // Context moved mid-fetch: its own reschedule
                    // owns the new times; never write the old ones.
                    guard PrayerContext.current == prayerContext,
                          let timings else { return }
                    // Replace this date's requests (new dated ids and
                    // any legacy offset ids for the same slot).
                    center.removePendingNotificationRequests(withIdentifiers:
                        SakinaNotify.prayers.flatMap {
                            ["prayer-\($0.0)-\(dateKey)",
                             "prayer-pre-\($0.0)-\(dateKey)",
                             "prayer-\($0.0)-\(dayOffset)",
                             "prayer-pre-\($0.0)-\(dayOffset)"]
                        })
                    // Collect this day's events first: on the budget's
                    // extra day only the nearest few fit, so they are
                    // sorted by fire time and truncated, never picked
                    // by prayer-list order.
                    var candidates: [(Date, UNNotificationRequest)] = []
                    for (key, arabic) in SakinaNotify.prayers
                    where SakinaNotify.rawAdhanOn(key) {
                        guard let t = timings[key],
                              let prayerAt = prayerContext.prayerTime(
                                  t, day: date)
                        else { continue }
                        if SakinaNotify.adhanMaster, prayerAt > Date(),
                           let adhanSound {
                            let content = UNMutableNotificationContent()
                            content.title = "حان وقت صلاة \(arabic)"
                            content.body = "الله أكبر، الله أكبر · حي على الصلاة\nفضلها: ﴿إِنَّ الصَّلَاةَ تَنْهَىٰ عَنِ الْفَحْشَاءِ وَالْمُنكَرِ﴾ [العنكبوت: ٤٥]، والصلوات الخمس كفّارة لما بينهن ما اجتُنبت الكبائر (رواه مسلم)."
                            stampTask(content, key: key.lowercased(), date: prayerAt)
                            applyAudible(content, soundName: adhanSound,
                                         adhan: true)
                            var comps = prayerContext.calendar
                                .dateComponents(
                                    [.year, .month, .day, .hour, .minute],
                                    from: prayerAt)
                            comps.timeZone = prayerContext.calendar.timeZone
                            candidates.append((prayerAt, UNNotificationRequest(
                                identifier: "prayer-\(key)-\(dateKey)", content: content,
                                trigger: UNCalendarNotificationTrigger(
                                    dateMatching: comps, repeats: false))))
                        }
                        if preMinutes > 0 {
                            let fire = prayerAt.addingTimeInterval(
                                TimeInterval(-preMinutes * 60))
                            if fire > Date() {
                                let content = UNMutableNotificationContent()
                                content.title = "صلاة \(arabic) بعد \(preMinutes) دقائق"
                                content.body = "استعد لصلاة \(arabic) · الساعة \(SakinaNotify.fmt12(t))\nفضلها: ﴿إِنَّ الصَّلَاةَ تَنْهَىٰ عَنِ الْفَحْشَاءِ وَالْمُنكَرِ﴾ [العنكبوت: ٤٥]، والصلوات الخمس كفّارة لما بينهن ما اجتُنبت الكبائر (رواه مسلم)."
                                // Gentle chime, not the full adhan.
                                applyAudible(content, soundName: "adhkar.caf")
                                var comps = prayerContext.calendar
                                    .dateComponents(
                                        [.year, .month, .day, .hour, .minute],
                                        from: fire)
                                comps.timeZone =
                                    prayerContext.calendar.timeZone
                                candidates.append((fire, UNNotificationRequest(
                                    identifier: "prayer-pre-\(key)-\(dateKey)",
                                    content: content,
                                    trigger: UNCalendarNotificationTrigger(
                                        dateMatching: comps, repeats: false))))
                            }
                        }
                    }
                    let limit = dayOffset < budget.prayerDays
                        ? candidates.count : budget.extraPrayerEvents
                    for (_, request) in candidates
                        .sorted(by: { $0.0 < $1.0 }).prefix(limit) {
                        center.add(request)
                    }
                }
            }
            // done() fires from fetchDone() once all fetches landed.
        }
    }

    /// Last-resort guard for C2: the adhan horizon is 5–7 days and
    /// BGAppRefresh is discretionary (and dead after a force-quit).
    /// If Sakina has not been opened by the morning of the last
    /// scheduled day, one plain notification asks the user to open
    /// it so the schedule renews — instead of the adhan silently
    /// stopping. Every scheduleAll run pushes it back out.
    static func scheduleHorizonWarning(_ center: UNUserNotificationCenter,
                                       context: PrayerContext,
                                       horizonDays: Int) {
        center.removePendingNotificationRequests(
            withIdentifiers: ["adhan-horizon-warning"])
        guard horizonDays >= 2,
              let lastDay = context.calendar.date(
                byAdding: .day, value: horizonDays - 1, to: Date())
        else { return }
        var comps = context.calendar.dateComponents(
            [.year, .month, .day], from: lastDay)
        comps.hour = 9; comps.minute = 0
        comps.timeZone = context.calendar.timeZone
        guard let fire = context.calendar.date(from: comps),
              fire > Date().addingTimeInterval(6 * 3600) else { return }
        let content = UNMutableNotificationContent()
        content.title = "سكينة"
        content.body = "افتح سكينة عشان مواقيت الأذان تتجدد وما تقفش."
        content.interruptionLevel = .active
        content.relevanceScore = 0.5
        content.sound = .default
        center.add(UNNotificationRequest(
            identifier: "adhan-horizon-warning", content: content,
            trigger: UNCalendarNotificationTrigger(
                dateMatching: comps, repeats: false)))
    }

    static func scheduleAdhkar(_ center: UNUserNotificationCenter) {
        for (kind, title, body) in [
            ("morning", "أذكار الصباح", "ابدأ يومك بذكر الله\nفضلها: ﴿فَسُبْحَانَ اللَّهِ حِينَ تُمْسُونَ وَحِينَ تُصْبِحُونَ﴾ [الروم: ١٧]. تبدأ يومك بذكر الله وحفظه."),
            ("evening", "أذكار المساء", "اختم يومك بذكر الله\nفضلها: ﴿وَسَبِّحْ بِحَمْدِ رَبِّكَ قَبْلَ طُلُوعِ الشَّمْسِ وَقَبْلَ غُرُوبِهَا﴾ [طه: ١٣٠]. تختم يومك بذكر الله وطمأنينة القلب."),
        ] where SakinaNotify.adhkarOn(kind) {
            let content = UNMutableNotificationContent()
            content.title = title
            content.body = body
            stampTask(content, key: kind)
            // Distinct loud chime (adhkar.caf, 2.8s, peak -0.5 dB),
            // not the quiet system default.
            applyAudible(content, soundName: "adhkar.caf")
            let time = SakinaNotify.adhkarTime(kind)
            var comps = DateComponents()
            comps.hour = time.hour; comps.minute = time.minute
            center.add(UNNotificationRequest(
                identifier: "adhkar-\(kind)", content: content,
                trigger: UNCalendarNotificationTrigger(dateMatching: comps, repeats: true)))
        }
    }

    /// مهام اليوم reminders for the tasks not already covered by
    /// adhan/pre-prayer/adhkar/salawat-interval: listening goal,
    /// mushaf wird, salawat goal. `days` full days plus the nearest
    /// `extraEvents` of the following day, as the 64-cap budget
    /// allows (default 3 days when called without a budget), skipping
    /// anything the page already marked done today; refill on launch.
    static func scheduleTodayTasks(_ center: UNUserNotificationCenter,
                                   days: Int = 3, extraEvents: Int = 0) {
        guard SakinaNotify.todayTasksReminders else { return }
        let wird = SakinaNotify.smartWird
        let wirdRemind = SakinaNotify.smartWirdRemind
        let wirdTime = (wird["time"] as? String ?? "20:00")
            .split(separator: ":").compactMap { Int($0) }
        let wirdHour = wirdTime.count == 2 && (0...23).contains(wirdTime[0])
            ? wirdTime[0] : 20
        let wirdMinute = wirdTime.count == 2 && (0...59).contains(wirdTime[1])
            ? wirdTime[1] : 0
        let wirdTarget = max(1, (wird["targetPages"] as? NSNumber)?.intValue ?? 5)
        // Progress counts only when it is dated today. A stale sync
        // (yesterday's readPages/done, page not opened since) must not
        // mark today's wird done or shrink what is left: today starts
        // at the full target until the page syncs today's progress.
        let wirdIsToday = (wird["date"] as? String)
            == SakinaTodayTasks.dateKey()
        let wirdRead = wirdIsToday
            ? max(0, (wird["readPages"] as? NSNumber)?.intValue ?? 0) : 0
        let wirdLeft = max(0, wirdTarget - wirdRead)
        let wirdDoneToday = wirdIsToday
            && ((wird["done"] as? Bool) == true || wirdLeft == 0)
        let wirdVirtue = "فضلها: «خَيْرُكُمْ مَنْ تَعَلَّمَ الْقُرْآنَ وَعَلَّمَهُ» (رواه البخاري)، وبكل حرف حسنة والحسنة بعشر أمثالها (رواه الترمذي)."
        var tasks: [(String, Int, Int, String, String)] = [
            ("listen", 19, 0, "هدف الاستماع",
             "فضلها: ﴿وَإِذَا قُرِئَ الْقُرْآنُ فَاسْتَمِعُوا لَهُ وَأَنصِتُوا لَعَلَّكُمْ تُرْحَمُونَ﴾ [الأعراف: ٢٠٤]."),
            ("salawat", 21, 0, "الصلاة على النبي ﷺ",
             "فضلها: «مَنْ صَلَّى عَلَيَّ صَلَاةً صَلَّى اللَّهُ عَلَيْهِ بِهَا عَشْرًا» (رواه مسلم)."),
        ]
        if wirdRemind {
            tasks.append(("mushaf", wirdHour, wirdMinute, "الورد اليومي",
                "وردك \(wirdTarget) صفحة، فاضل \(wirdLeft) صفحة النهاردة.\n\(wirdVirtue)"))
        }
        let horizon = days + (extraEvents > 0 ? 1 : 0)
        for dayOffset in 0..<horizon {
            guard let day = Calendar.current.date(
                byAdding: .day, value: dayOffset, to: Date()) else { continue }
            var candidates: [(Date, UNNotificationRequest)] = []
            for (key, hour, minute, title, body) in tasks
            where !SakinaNotify.todayTaskDone(key, on: day)
                && !(key == "mushaf" && dayOffset == 0 && wirdDoneToday) {
                var comps = Calendar.current.dateComponents(
                    [.year, .month, .day], from: day)
                comps.hour = hour; comps.minute = minute
                guard let fire = Calendar.current.date(from: comps),
                      fire > Date() else { continue }
                let content = UNMutableNotificationContent()
                content.title = "مهام اليوم: \(title)"
                content.body = (key == "mushaf" && dayOffset > 0)
                    ? "وردك \(wirdTarget) صفحة النهاردة، ابدأ من حيث وقفت.\n\(wirdVirtue)"
                    : body
                stampTask(content, key: key, date: day)
                applyAudible(content, soundName: "adhkar.caf")
                candidates.append((fire, UNNotificationRequest(
                    identifier: "task-\(key)-\(SakinaTodayTasks.dateKey(day))", content: content,
                    trigger: UNCalendarNotificationTrigger(
                        dateMatching: comps, repeats: false))))
            }
            let limit = dayOffset < days ? candidates.count : extraEvents
            for (_, request) in candidates
                .sorted(by: { $0.0 < $1.0 }).prefix(limit) {
                center.add(request)
            }
        }
    }


    /// Custom user-written adhkar: repeating interval notifications
    /// carrying the exact text. iOS cannot run TTS from a closed-app
    /// notification, so the banner shows the text with the default
    /// sound; tapping it (or foreground delivery) speaks the dhikr
    /// in Arabic via AppDelegate. In-app test speaks immediately.
    static func scheduleCustomAdhkar(_ center: UNUserNotificationCenter,
                                     pending: [UNNotificationRequest]) {
        let wanted = SakinaNotify.customAdhkar.filter(\.enabled)
        let wantedIDs = Set(wanted.map { "custom-dhikr-\($0.id)" })
        let stale = pending.map(\.identifier).filter {
            $0.hasPrefix("custom-dhikr-") && !wantedIDs.contains($0) }
        center.removePendingNotificationRequests(withIdentifiers: stale)
        for dhikr in wanted {
            let id = "custom-dhikr-\(dhikr.id)"
            let existing = pending.first { $0.identifier == id }
            let existingInterval = (existing?.trigger
                as? UNTimeIntervalNotificationTrigger)?.timeInterval
            let sameText = (existing?.content.userInfo["customDhikrText"] as? String) == dhikr.text
                && (existing?.content.userInfo["customDhikrPreset"] as? String) == dhikr.preset
            // Requests scheduled by older builds are time-sensitive;
            // they must be replaced once so the level actually drops.
            let sameLevel = existing?.content.interruptionLevel == .active
            if let existingInterval,
               abs(existingInterval - TimeInterval(dhikr.intervalMinutes * 60)) < 1,
               sameText, sameLevel { continue }
            center.removePendingNotificationRequests(withIdentifiers: [id])
            let content = UNMutableNotificationContent()
            content.title = "ذِكرك"
            content.body = dhikr.text
            content.categoryIdentifier = customDhikrCategory
            content.userInfo = ["customDhikrText": dhikr.text,
                                "customDhikrID": dhikr.id,
                                "customDhikrPreset": dhikr.preset ?? ""]
            if let p = SakinaNotify.presetDhikr(dhikr.preset) {
                // Recorded file in the bundle: speaks with the app
                // closed, like salawat.
                applyAudible(content, soundName: p.sound)
            } else {
                content.sound = .default
                content.interruptionLevel = .active
                content.relevanceScore = 0.5
            }
            center.add(UNNotificationRequest(
                identifier: id, content: content,
                trigger: UNTimeIntervalNotificationTrigger(
                    timeInterval: TimeInterval(dhikr.intervalMinutes * 60),
                    repeats: true)))
        }
    }

    /// Nearest scheduled adhkar/salawat events as one-shots.
    /// The 64 cap cannot hold a full dense day, so the nearest
    /// `scheduleSlots` events are armed and refilled on every
    /// launch/foreground/background refresh (scheduleAll).
    static let scheduleSlots = 20
    static func scheduleAdhkarSalawat(
        _ center: UNUserNotificationCenter) {
        let events = SakinaNotify.scheduleEvents()
        guard !events.isEmpty else { return }
        let cal = Calendar.current
        let now = Date()
        var armed = 0
        for dayOffset in 0..<3 where armed < scheduleSlots {
            guard let day = cal.date(byAdding: .day,
                                     value: dayOffset, to: now)
            else { continue }
            for ev in events where armed < scheduleSlots {
                var comps = cal.dateComponents([.year, .month, .day],
                                               from: day)
                comps.hour = ev.minute / 60
                comps.minute = ev.minute % 60
                guard let fire = cal.date(from: comps), fire > now
                else { continue }
                let content = UNMutableNotificationContent()
                let stamp = SakinaTodayTasks.dateKey(day)
                    + "-\(ev.minute)"
                if ev.kind == "salawat" {
                    content.title = "صلِّ على النبي ﷺ"
                    content.body = "اللهم صلِّ وسلم وبارك على سيدنا محمد\nفضلها: «مَنْ صَلَّى عَلَيَّ صَلَاةً صَلَّى اللَّهُ عَلَيْهِ بِهَا عَشْرًا» (رواه مسلم)."
                    stampTask(content, key: "salawat",
                              countSalawat: true)
                    applyAudible(content,
                                 soundName: SakinaNotify.salawatSoundName)
                    center.add(UNNotificationRequest(
                        identifier: "salawat-sched-\(stamp)",
                        content: content,
                        trigger: UNCalendarNotificationTrigger(
                            dateMatching: comps, repeats: false)))
                } else {
                    guard let dhikr = ev.dhikr else { continue }
                    content.title = "ذِكرك"
                    content.body = dhikr.text
                    content.categoryIdentifier = customDhikrCategory
                    content.userInfo = [
                        "customDhikrText": dhikr.text,
                        "customDhikrID": dhikr.id,
                        "customDhikrPreset": dhikr.preset ?? ""]
                    if let p = SakinaNotify.presetDhikr(dhikr.preset) {
                        applyAudible(content, soundName: p.sound)
                    } else {
                        content.sound = .default
                        content.interruptionLevel = .active
                        content.relevanceScore = 0.5
                    }
                    center.add(UNNotificationRequest(
                        identifier: "custom-dhikr-sched-\(stamp)-\(dhikr.id)",
                        content: content,
                        trigger: UNCalendarNotificationTrigger(
                            dateMatching: comps, repeats: false)))
                }
                armed += 1
            }
        }
    }

    static func scheduleSalawat(_ center: UNUserNotificationCenter) {
        let minutes = SakinaNotify.salawatInterval
        // Only intervals the settings UI offers; a corrupted value must
        // never reach a repeating time-interval trigger.
        guard minutes > 0 else { return }
        SakinaNotify.salawatAnchor = Date().timeIntervalSince1970
        SakinaShared.defaults.set(SakinaNotify.salawatVoice, forKey: "salawat-scheduled-voice")
        SakinaShared.defaults.set(5, forKey: "salawat-scheduled-audible")
        SakinaShared.defaults.synchronize()
        let content = UNMutableNotificationContent()
        content.title = "صلِّ على النبي ﷺ"
        content.body = "اللهم صلِّ وسلم وبارك على سيدنا محمد\nفضلها: «مَنْ صَلَّى عَلَيَّ صَلَاةً صَلَّى اللَّهُ عَلَيْهِ بِهَا عَشْرًا» (رواه مسلم)."
        stampTask(content, key: "salawat", countSalawat: true)
        // Voice: «صلِّ على النبي، صلى الله عليه وسلم» (salawat.caf, 3.3s)
        applyAudible(content, soundName: SakinaNotify.salawatSoundName)
        center.add(UNNotificationRequest(
            identifier: "salawat-reminder", content: content,
            trigger: UNTimeIntervalNotificationTrigger(
                timeInterval: TimeInterval(minutes * 60), repeats: true)))
    }

    /// Fires a test salawat voice notification in 5 seconds (settings).
    static func testSalawat() {
        registerCategories()
        let content = UNMutableNotificationContent()
        content.title = "صلِّ على النبي ﷺ"
        content.body = "اللهم صلِّ وسلم وبارك على سيدنا محمد\nفضلها: «مَنْ صَلَّى عَلَيَّ صَلَاةً صَلَّى اللَّهُ عَلَيْهِ بِهَا عَشْرًا» (رواه مسلم)."
        stampTask(content, key: "salawat", countSalawat: true)
        applyAudible(content, soundName: SakinaNotify.salawatSoundName)
        UNUserNotificationCenter.current().add(UNNotificationRequest(
            identifier: "salawat-test", content: content,
            trigger: UNTimeIntervalNotificationTrigger(timeInterval: 5, repeats: false)))
    }

    /// Fires a test adhkar chime notification in 5 seconds.
    static func testAdhkar() {
        registerCategories()
        let content = UNMutableNotificationContent()
        content.title = "أذكار الصباح"
        content.body = "ابدأ يومك بذكر الله\nفضلها: ﴿فَسُبْحَانَ اللَّهِ حِينَ تُمْسُونَ وَحِينَ تُصْبِحُونَ﴾ [الروم: ١٧]. تبدأ يومك بذكر الله وحفظه."
        stampTask(content, key: "morning", date: Date())
        applyAudible(content, soundName: "adhkar.caf")
        UNUserNotificationCenter.current().add(UNNotificationRequest(
            identifier: "adhkar-test", content: content,
            trigger: UNTimeIntervalNotificationTrigger(timeInterval: 5, repeats: false)))
    }

    /// Fires a test pre-prayer reminder in 5 seconds (settings sheet).
    static func testPrePrayer() {
        let minutes = max(SakinaNotify.prePrayerMinutes, 5)
        let content = UNMutableNotificationContent()
        content.title = "صلاة المغرب بعد \(minutes) دقائق"
        content.body = "كده هيوصلك تنبيه قبل كل صلاة مفعّلة\nفضلها: ﴿إِنَّ الصَّلَاةَ تَنْهَىٰ عَنِ الْفَحْشَاءِ وَالْمُنكَرِ﴾ [العنكبوت: ٤٥]، والصلوات الخمس كفّارة لما بينهن ما اجتُنبت الكبائر (رواه مسلم)."
        applyAudible(content, soundName: "adhkar.caf")
        UNUserNotificationCenter.current().add(UNNotificationRequest(
            identifier: "prayer-pre-test", content: content,
            trigger: UNTimeIntervalNotificationTrigger(timeInterval: 5, repeats: false)))
    }

    /// Fires a test adhan notification in 5 seconds (settings sheet).
    /// Delivery test only — instant in-app preview is the
    /// previewAdhan bridge channel (AVAudioPlayer), not this.
    static func testAdhan() {
        // Missing clip for the saved voice: logged inside
        // adhanSoundNameIfBundled; do not substitute adhan.caf.
        guard let soundName = SakinaNotify.adhanSoundNameIfBundled
        else { return }
        let content = UNMutableNotificationContent()
        content.title = "تجربة الأذان"
        content.body = "كده هيوصلك الأذان وقت كل صلاة مفعّلة\nفضلها: ﴿إِنَّ الصَّلَاةَ تَنْهَىٰ عَنِ الْفَحْشَاءِ وَالْمُنكَرِ﴾ [العنكبوت: ٤٥]، والصلوات الخمس كفّارة لما بينهن ما اجتُنبت الكبائر (رواه مسلم)."
        applyAudible(content, soundName: soundName,
                                         adhan: true)
        UNUserNotificationCenter.current().add(UNNotificationRequest(
            identifier: "adhan-test", content: content,
            trigger: UNTimeIntervalNotificationTrigger(timeInterval: 5, repeats: false)))
    }

    private static func cacheKey(_ date: Date,
                                 _ context: PrayerContext) -> String {
        "prayer-v3-timings-" + context.key + "-"
            + context.civilDate(date)
    }
    static let orderedPrayerKeys = ["Fajr", "Sunrise", "Dhuhr",
                                    "Asr", "Maghrib", "Isha"]
    static func cachedTimings(date: Date,
                              context: PrayerContext) -> [String: String]? {
        // Shared suite first, dual defaults second: without an App
        // Group the widget still caches what it fetched itself, so
        // a later offline timeline keeps real times (1.2.6).
        if let hit = SakinaShared.sharedPrayerDefaults?
            .dictionary(forKey: cacheKey(date, context))
            as? [String: String] { return hit }
        return SakinaShared.defaults
            .dictionary(forKey: cacheKey(date, context))
            as? [String: String]
    }
    private static func storeTimings(_ timings: [String: String],
                                     date: Date,
                                     context: PrayerContext) {
        let today = context.civilDate(Date())
        func prune(_ keys: [String],
                   _ remove: (String) -> Void) {
            let expired = keys.filter { String($0.suffix(10)) < today }
            for key in expired { remove(key) }
            let other = keys.filter {
                !$0.hasPrefix("prayer-v3-timings-" + context.key + "-")
                    && !expired.contains($0)
            }
            for key in other.sorted().dropLast(14) { remove(key) }
        }
        if let store = SakinaShared.sharedPrayerDefaults {
            store.set(timings, forKey: cacheKey(date, context))
            prune(store.dictionaryRepresentation().keys.filter {
                $0.hasPrefix("prayer-v3-timings-")
            }) { store.removeObject(forKey: $0) }
            store.synchronize()
        }
        SakinaShared.defaults.set(timings,
                                  forKey: cacheKey(date, context))
        prune(SakinaShared.defaults
            .keys(withPrefix: "prayer-v3-timings-")) {
            SakinaShared.defaults.removeObject(forKey: $0)
        }
    }

    /// A timings payload is usable only complete and well-formed:
    /// all six displayed times as HH:mm in the context's zone.
    /// Partial/garbled payloads must never be cached or scheduled.
    static func validTimings(_ t: [String: String]?, date: Date,
                             context: PrayerContext) -> [String: String]? {
        guard let t else { return nil }
        var out: [String: String] = [:]
        for key in orderedPrayerKeys {
            guard let raw = t[key], raw.count <= 16,
                  let hhmm = raw.split(separator: " ").first,
                  context.prayerTime(String(hhmm), day: date) != nil
            else { return nil }
            out[key] = String(hhmm)
        }
        return out
    }

    static func fetchTimings(date: Date, context: PrayerContext,
                             completion: @escaping ([String: String]?) -> Void) {
        // For a given context/day the first valid response is the
        // shared schedule: cache-first makes scheduleAll, the widget
        // and the background refresh fast and offline-safe.
        if let cached = validTimings(
            cachedTimings(date: date, context: context),
            date: date, context: context) {
            completion(cached); return
        }
        guard let url = context.timingsURL(date) else {
            completion(nil); return
        }
        var request = URLRequest(url: url)
        request.timeoutInterval = 15
        URLSession.shared.dataTask(with: request) { data, response, _ in
            // The response must be for this context's zone and this
            // civil day — never another place's times.
            guard let data, data.count < 1_000_000,
                  (response as? HTTPURLResponse)?.statusCode == 200,
                  let json = try? JSONSerialization.jsonObject(with: data)
                      as? [String: Any],
                  let d = json["data"] as? [String: Any],
                  let meta = d["meta"] as? [String: Any],
                  meta["timezone"] as? String == context.zone,
                  let dateMeta = d["date"] as? [String: Any],
                  let gregorian = dateMeta["gregorian"]
                      as? [String: Any],
                  gregorian["date"] as? String
                      == context.civilDate(date, format: "dd-MM-yyyy"),
                  let timings = validTimings(
                      d["timings"] as? [String: String],
                      date: date, context: context)
            else {
                completion(validTimings(
                    cachedTimings(date: date, context: context),
                    date: date, context: context))
                return
            }
            if let existing = validTimings(
                cachedTimings(date: date, context: context),
                date: date, context: context) {
                completion(existing); return
            }
            storeTimings(timings, date: date, context: context)
            completion(timings)
        }.resume()
    }

    /// Tomorrow's real Fajr in the context's zone, from tomorrow's
    /// timings — not today's Fajr + 24h.
    static func tomorrowFajrDate() -> Date? {
        let context = PrayerContext.current
        guard let tomorrow = context.calendar.date(
                  byAdding: .day, value: 1, to: Date()),
              let fajr = cachedTimings(date: tomorrow,
                                       context: context)?["Fajr"]
        else { return nil }
        return context.prayerTime(fajr, day: tomorrow)
    }
    static func fetchTomorrowFajr(completion: @escaping (Date?) -> Void) {
        let context = PrayerContext.current
        guard let tomorrow = context.calendar.date(
                  byAdding: .day, value: 1, to: Date()) else {
            completion(nil); return
        }
        fetchTimings(date: tomorrow, context: context) { timings in
            guard PrayerContext.current == context else {
                completion(nil); return
            }
            completion(timings?["Fajr"].flatMap {
                context.prayerTime($0, day: tomorrow)
            })
        }
    }

    /// Next local midnight, for widget timelines that must roll the
    /// day over (tasks reset, prayer times change) even when no
    /// prayer boundary comes first.
    static func nextMidnight(after date: Date = Date()) -> Date {
        Calendar.current.nextDate(
            after: date,
            matching: DateComponents(hour: 0, minute: 0, second: 0),
            matchingPolicy: .nextTime)
            ?? Calendar.current.startOfDay(for: date)
                .addingTimeInterval(86400)
    }
}

// Widget bell toggles: plain AppIntents run in the background without
// opening the app, flip the shared setting, and reschedule at once.
struct SakinaToggleAdhanIntent: AppIntent {
    static var title: LocalizedStringResource = "تشغيل / إيقاف أذان صلاة"
    @Parameter(title: "الصلاة") var prayer: String
    init() { prayer = "Fajr" }
    init(prayer: String) { self.prayer = prayer }
    func perform() async throws -> some IntentResult {
        guard SakinaNotify.prayers.contains(where: { $0.0 == prayer })
        else { return .result() }
        SakinaNotify.setAdhan(prayer, !SakinaNotify.rawAdhanOn(prayer))
        // Wait for the reschedule to land before reloading, so the
        // widget never redraws from the pre-toggle schedule/state.
        await PrayerScheduler.scheduleAllAndWait()
        SakinaWidgetKinds.reloadPrayer()
        return .result()
    }
}

struct SakinaToggleAdhkarIntent: AppIntent {
    static var title: LocalizedStringResource = "تشغيل / إيقاف الأذكار"
    @Parameter(title: "النوع") var kind: String
    init() { kind = "morning" }
    init(kind: String) { self.kind = kind }
    func perform() async throws -> some IntentResult {
        guard kind == "morning" || kind == "evening"
        else { return .result() }
        SakinaNotify.setAdhkar(kind, !SakinaNotify.adhkarOn(kind))
        // Wait for the reschedule to land before reloading, so the
        // widget never redraws from the pre-toggle schedule/state.
        await PrayerScheduler.scheduleAllAndWait()
        SakinaWidgetKinds.reloadPrayer()
        return .result()
    }
}

/// Interactive مهام اليوم widget check: plain AppIntent, runs in the
/// background without opening the app, flips the shared task state,
/// reschedules reminders (a done task stops reminding; unchecking
/// brings its reminder back) and refreshes every widget.
struct SakinaToggleTodayTaskIntent: AppIntent {
    static var title: LocalizedStringResource = "تعليم مهمة اليوم"
    @Parameter(title: "المهمة") var task: String
    init() { task = "morning" }
    init(task: String) { self.task = task }
    func perform() async throws -> some IntentResult {
        guard SakinaTodayTasks.allKeys.contains(task)
        else { return .result() }
        SakinaTodayTasks.toggle(task)
        // Wait for the reschedule to land before reloading, so the
        // widget never redraws from the pre-toggle schedule/state.
        await PrayerScheduler.scheduleAllAndWait()
        SakinaWidgetKinds.reloadTasks()
        return .result()
    }
}

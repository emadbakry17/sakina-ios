import Foundation
import AVFoundation
import AppIntents
import MediaPlayer
import WidgetKit
import UserNotifications

// Shared between app + widget extension. Widget media buttons are
// AudioPlaybackIntents: iOS runs them in the app process in the background
// WITHOUT opening the app UI (iOS 17+).
enum SakinaShared {
    // AltStore/SideStore rewrite app-group IDs with the signing team suffix,
    // so read the actual granted group from the provisioning profile.
    // CRITICAL: in the widget extension Bundle.main is the .appex, which has
    // NO embedded.mobileprovision — the profile lives in the containing app
    // bundle two levels up (…/Sakina.app/PlugIns/SakinaWidget.appex).
    // Reading only Bundle.main made the widget fall back to the declared
    // (rewritten-away) group, so it saw empty settings: adhan toggles lost
    // and location back to the Riyadh default after every app close.
    static let appGroup: String = {
        var candidates: [URL] = []
        if let u = Bundle.main.url(forResource: "embedded",
                                   withExtension: "mobileprovision") {
            candidates.append(u)
        }
        var dir = Bundle.main.bundleURL
        for _ in 0..<4 {
            dir = dir.deletingLastPathComponent()
            candidates.append(dir.appendingPathComponent("embedded.mobileprovision"))
        }
        for url in candidates {
            // Defensive: never scan an unexpectedly huge file at startup.
            guard let data = try? Data(contentsOf: url), data.count < 2_000_000,
                  let text = String(data: data, encoding: .isoLatin1) else { continue }
            let matches = text.matches(of: /group\.[A-Za-z0-9._-]+/)
                .map { String($0.output) }
            if let ours = matches.first(where: { $0.contains("alsakina") }) {
                return ours
            }
            if let first = matches.first { return first }
        }
        return "group.org.neocities.alsakina.sakina"
    }()
    /// Dual-write store: every write lands in BOTH the App Group suite
    /// (shared app↔widget) and this process's standard defaults, and reads
    /// fall back to standard (backfilling the suite). Settings therefore
    /// survive app close/relaunch and a temporarily unreachable group;
    /// they only reset on uninstall, like every native app.
    static let defaults = SakinaDefaults(suiteName: appGroup)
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

/// Plain wrapper — deliberately NOT a UserDefaults subclass. Apple does
/// not support subclassing UserDefaults; the previous subclass (added in
/// 1.2) is the prime suspect for the immediate launch crash, because the
/// first settings read happens during startup scheduling. This wrapper
/// exposes the same small API over two real UserDefaults instances.
final class SakinaDefaults: @unchecked Sendable {
    private let suite: UserDefaults?
    private let local: UserDefaults = .standard
    /// Marker keys for App Group reconciliation. Every write stamps
    /// `updatedMarkerKey` (ms since epoch) on each side it can reach,
    /// so a later launch can tell which side is newer instead of
    /// blindly trusting the suite: if the group was unreachable during
    /// a write, that write landed only locally with a newer marker,
    /// and the stale suite value must not win on the next launch.
    static let updatedMarkerKey = "sakina-store-updatedAt"
    static let migrationDoneKey = "sakina-group-migration-v2"
    init(suiteName: String) {
        // If the group is unreachable (signing/entitlement mismatch) the
        // suite is nil and everything still works via local defaults.
        suite = UserDefaults(suiteName: suiteName)
        guard let suite else { return }
        let suiteMark = (suite.object(forKey: Self.updatedMarkerKey)
            as? NSNumber)?.doubleValue ?? 0
        let localMark = (local.object(forKey: Self.updatedMarkerKey)
            as? NSNumber)?.doubleValue ?? 0
        // Newer side wins differing keys. Equal/absent markers are the
        // legacy pre-marker state: the shared suite wins conflicts and
        // missing keys union-fill from either side (nothing is deleted
        // on a guess). With a strictly newer side, its deletions also
        // win: a known key absent there is removed from the stale side
        // instead of being resurrected by union-fill.
        let localIsNewer = localMark > suiteMark
        let strictlyNewer = localMark != suiteMark
        var keys = Set(SakinaDefaults.knownKeys)
        for key in suite.dictionaryRepresentation().keys
        where key.hasPrefix("timings-cache-") { keys.insert(key) }
        for key in local.dictionaryRepresentation().keys
        where key.hasPrefix("timings-cache-") { keys.insert(key) }
        for key in keys {
            let inSuite = suite.object(forKey: key)
            let inLocal = local.object(forKey: key)
            if localIsNewer {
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
        // both with the winning marker and flag the migration done so
        // no later launch re-runs it as a legacy union-fill.
        let mark = max(suiteMark, localMark)
        if mark > 0 {
            suite.set(mark, forKey: Self.updatedMarkerKey)
            local.set(mark, forKey: Self.updatedMarkerKey)
        }
        suite.set(true, forKey: Self.migrationDoneKey)
        local.set(true, forKey: Self.migrationDoneKey)
    }
    private func stampMarker() {
        let now = Date().timeIntervalSince1970 * 1000
        suite?.set(now, forKey: Self.updatedMarkerKey)
        local.set(now, forKey: Self.updatedMarkerKey)
    }
    static let knownKeys = ["adhanMaster", "adhan-muezzin", "salawat-interval", "salawat-anchor", "salawat-voice", "salawat-scheduled-voice",
        "adhan-Fajr", "adhan-Dhuhr", "adhan-Asr", "adhan-Maghrib", "adhan-Isha",
        "adhkar-morning", "adhkar-evening",
        "adhkar-morning-hour", "adhkar-morning-minute",
        "adhkar-evening-hour", "adhkar-evening-minute",
        "loc-lat", "loc-lng", "loc-city", "loc-updatedAt",
        "pre-prayer-minutes", "prayer-lat", "prayer-lng", "prayer-city",
        "today-tasks-reminders", "today-tasks-done", "today-tasks-state",
        "smart-wird", "critical-alerts-enabled", "salawat-scheduled-audible", "custom-adhkar",
        "prayer-method", "prayer-school",
        "queue", "index", "position", "isPlaying", "duration",
        "updatedAt", "repeatOne", "nativeActive"]
    func object(forKey defaultName: String) -> Any? {
        if let v = suite?.object(forKey: defaultName) { return v }
        if let v = local.object(forKey: defaultName) {
            suite?.set(v, forKey: defaultName) // backfill shared suite
            stampMarker()
            return v
        }
        return nil
    }
    func set(_ value: Any?, forKey defaultName: String) {
        // Explicit nil = remove on both sides (never hand nil to
        // UserDefaults.set, whose nil behaviour is not a contract).
        guard let value else { removeObject(forKey: defaultName); return }
        suite?.set(value, forKey: defaultName)
        local.set(value, forKey: defaultName)
        stampMarker()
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
        suite?.removeObject(forKey: defaultName)
        local.removeObject(forKey: defaultName)
        stampMarker()
    }
    func bool(forKey defaultName: String) -> Bool {
        object(forKey: defaultName) as? Bool ?? false
    }
    func integer(forKey defaultName: String) -> Int {
        (object(forKey: defaultName) as? NSNumber)?.intValue ?? 0
    }
    func double(forKey defaultName: String) -> Double {
        (object(forKey: defaultName) as? NSNumber)?.doubleValue ?? 0
    }
    func data(forKey defaultName: String) -> Data? {
        object(forKey: defaultName) as? Data
    }
    func string(forKey defaultName: String) -> String? {
        object(forKey: defaultName) as? String
    }
    @discardableResult func synchronize() -> Bool {
        _ = suite?.synchronize(); return local.synchronize()
    }
}

struct SakinaTrack: Codable, Equatable {
    var title: String
    var reciter: String
    var url: String
    var artwork: String? // cover-art URL from the page's media session
}

enum SakinaState {
    static var queue: [SakinaTrack] {
        get {
            guard let d = SakinaShared.defaults.data(forKey: "queue"),
                  let q = try? JSONDecoder().decode([SakinaTrack].self, from: d) else { return [] }
            return q
        }
        set {
            SakinaShared.defaults.set(try? JSONEncoder().encode(newValue), forKey: "queue")
        }
    }
    static var index: Int {
        get { SakinaShared.defaults.integer(forKey: "index") }
        set { SakinaShared.defaults.set(newValue, forKey: "index") }
    }
    static var position: Double {
        get { SakinaShared.defaults.double(forKey: "position") }
        set { SakinaShared.defaults.set(newValue, forKey: "position") }
    }
    static var isPlaying: Bool {
        get { SakinaShared.defaults.bool(forKey: "isPlaying") }
        set { SakinaShared.defaults.set(newValue, forKey: "isPlaying") }
    }
    static var duration: Double {
        get { SakinaShared.defaults.double(forKey: "duration") }
        set { SakinaShared.defaults.set(newValue, forKey: "duration") }
    }
    static var updatedAt: Double {
        get { SakinaShared.defaults.double(forKey: "updatedAt") }
        set { SakinaShared.defaults.set(newValue, forKey: "updatedAt") }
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
            p += max(0, Date().timeIntervalSince1970 - updatedAt)
        }
        if duration > 0 { p = min(p, duration) }
        return max(0, p)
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
        if let newQueue, !newQueue.isEmpty {
            queue = newQueue
            // Queue items carry no artwork, so full equality with the
            // current track (which has artwork) never matched and the
            // index reset to 0 on every sync. Match by url + title.
            index = newQueue.firstIndex {
                $0.url == track.url && $0.title == track.title
            } ?? newQueue.firstIndex { $0.url == track.url } ?? 0
        } else if current?.url != track.url {
            queue = [track]; index = 0
        }
        position = pos; isPlaying = playing
        if dur > 0 { duration = dur }
        updatedAt = Date().timeIntervalSince1970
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
    static func save(latitude: Double, longitude: Double, city: String? = nil) {
        let d = SakinaShared.defaults
        // A fix far from the previous one with no city name must not
        // keep showing the old city next to the new coordinates.
        if let old = coordinate, city == nil,
           (abs(old.latitude - latitude) > 0.01
            || abs(old.longitude - longitude) > 0.01) {
            d.removeObject(forKey: "loc-city")
        }
        d.set(latitude, forKey: "loc-lat")
        d.set(longitude, forKey: "loc-lng")
        if let city, !city.isEmpty { d.set(city, forKey: "loc-city") }
        d.set(Date().timeIntervalSince1970, forKey: "loc-updatedAt")
        d.synchronize()
    }
    static var city: String? { SakinaShared.defaults.string(forKey: "loc-city") }
    /// Prayer settings synced from the page (city/method/madhhab the user
    /// actually picked there). The native scheduler previously ignored
    /// them and always used method 4 + native-fix/Riyadh, so a pre-prayer
    /// reminder could be timed for the wrong city/method entirely.
    /// This is ONLY the page-synced coordinate (nil when the page never
    /// synced one) — kept separate so change detection compares like
    /// with like. It is not the coordinate timings are computed for.
    static var prayerCoordinate: (latitude: Double, longitude: Double)? {
        let d = SakinaShared.defaults
        guard d.object(forKey: "prayer-lat") != nil,
              d.object(forKey: "prayer-lng") != nil else { return nil }
        let lat = d.double(forKey: "prayer-lat"), lng = d.double(forKey: "prayer-lng")
        guard (-90...90).contains(lat), (-180...180).contains(lng),
              !(lat == 0 && lng == 0) else { return nil }
        return (lat, lng)
    }
    /// The coordinate prayer times/widget actually follow: the app's
    /// saved GPS fix FIRST, the page-synced city only as fallback.
    /// The page syncs its default city (Riyadh) on load before/without
    /// a GPS fix; when that default outranked GPS, the widget showed
    /// Riyadh times while the app showed the user's real city. A page
    /// sync can therefore never pin the default over a real fix —
    /// method/school from the page still apply either way.
    static var effectiveCoordinate: (latitude: Double, longitude: Double)? {
        coordinate ?? prayerCoordinate
    }
    static var prayerMethod: Int {
        let d = SakinaShared.defaults
        guard d.object(forKey: "prayer-method") != nil else { return 4 }
        let m = d.integer(forKey: "prayer-method")
        return [1, 2, 3, 4, 5, 8, 9, 10, 11, 13].contains(m) ? m : 4
    }
    static var prayerSchool: Int {
        SakinaShared.defaults.integer(forKey: "prayer-school") == 1 ? 1 : 0
    }
    /// Page sync. Coordinates are stored as the fallback only;
    /// effectiveCoordinate keeps a saved GPS fix ahead of them, so
    /// syncing the page's default city never pins it over GPS.
    static func savePrayerSettings(latitude: Double, longitude: Double,
                                   city: String?, method: Int, school: Int) {
        guard (-90...90).contains(latitude), (-180...180).contains(longitude),
              !(latitude == 0 && longitude == 0) else { return }
        let d = SakinaShared.defaults
        d.set(latitude, forKey: "prayer-lat")
        d.set(longitude, forKey: "prayer-lng")
        if let city, !city.isEmpty { d.set(city, forKey: "prayer-city") }
        d.set([1, 2, 3, 4, 5, 8, 9, 10, 11, 13].contains(method) ? method : 4,
              forKey: "prayer-method")
        d.set(school == 1 ? 1 : 0, forKey: "prayer-school")
        d.synchronize()
    }
    /// AlAdhan timings URL for a date: by the effective coordinate
    /// (saved GPS fix first, page city fallback), otherwise the
    /// Riyadh/Umm al-Qura fallback.
    static func timingsURL(date: Date, method: Int) -> URL? {
        let day = SakinaShared.posixFormatter("dd-MM-yyyy").string(from: date)
        if let c = effectiveCoordinate {
            return URL(string: "https://api.aladhan.com/v1/timings/\(day)?latitude=\(c.latitude)&longitude=\(c.longitude)&method=\(prayerMethod)&school=\(prayerSchool)")
        }
        return URL(string: "https://api.aladhan.com/v1/timingsByCity/\(day)?city=Riyadh&country=Saudi%20Arabia&method=\(prayerMethod)&school=\(prayerSchool)")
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
    private var endObserver: NSObjectProtocol?
    private var stallObserver: NSObjectProtocol?
    private var failObserver: NSObjectProtocol?
    private var remoteConfigured = false
    private var sessionObserversConfigured = false
    /// True only when an interruption (call etc.) paused us, so the
    /// matching interruption-ended may resume — a user pause never does.
    private var resumeAfterInterruption = false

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
            pause(); SakinaState.nativeActive = false
        default: break
        }
        notifyChanged()
        WidgetCenter.shared.reloadAllTimelines()
    }

    @MainActor
    func seek(to seconds: Double) {
        let target = max(0, seconds)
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
        WidgetCenter.shared.reloadAllTimelines()
    }

    func notifyChanged() {
        NotificationCenter.default.post(name: .sakinaPlaybackChanged, object: nil)
    }

    @MainActor
    private func play() {
        guard let track = SakinaState.current, let url = URL(string: track.url),
              url.scheme == "https" || url.scheme == "http" else { return }
        configureSession(); configureRemote(); configureSessionObservers()
        if player == nil || (player?.currentItem?.asset as? AVURLAsset)?.url != url {
            loadAndPlay(); return
        }
        player?.play()
        SakinaState.isPlaying = true
        SakinaState.nativeActive = true
        SakinaState.updatedAt = Date().timeIntervalSince1970
        updateNowPlaying(track)
        notifyChanged()
    }

    @MainActor
    private func pause() {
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

    @MainActor
    private func loadAndPlay() {
        guard let track = SakinaState.current, let url = URL(string: track.url),
              url.scheme == "https" || url.scheme == "http" else { return }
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
        // Hard failure: stored state must stop claiming "playing".
        failObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemFailedToPlayToEndTime, object: item,
            queue: .main) { [weak self] _ in
            Task { @MainActor in
                SakinaState.isPlaying = false
                SakinaState.updatedAt = Date().timeIntervalSince1970
                self?.notifyChanged()
                WidgetCenter.shared.reloadAllTimelines()
            }
        }
        endObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime, object: item, queue: .main) { [weak self] _ in
            Task { @MainActor in
                if SakinaState.repeatOne { SakinaState.position = 0; self?.loadAndPlay() }
                else { self?.step(1) }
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
        updateNowPlaying(track)
        startTimeObserver()
        notifyChanged()
    }

    /// Keep stored position fresh while playing (1s) so the widget,
    /// lock screen and a reopened app all agree on the spot.
    private var timeObserver: Any?
    @MainActor
    private func startTimeObserver() {
        guard timeObserver == nil, let player else { return }
        timeObserver = player.addPeriodicTimeObserver(
            forInterval: CMTime(seconds: 1, preferredTimescale: 600),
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
            MPNowPlayingInfoPropertyElapsedPlaybackTime: SakinaState.position,
        ]
        if let d = player?.currentItem?.duration.seconds, d.isFinite, d > 0 {
            info[MPMediaItemPropertyPlaybackDuration] = d
            SakinaState.duration = d
        }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
    }
}

struct SakinaControlIntent: AudioPlaybackIntent {
    static var title: LocalizedStringResource = "التحكم في تلاوة سكينة"
    @Parameter(title: "الأمر") var action: String
    init() { action = "playpause" }
    init(action: String) { self.action = action }
    func perform() async throws -> some IntentResult {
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
    /// adhan-<key>.caf (28s, normalized) in the cable batch; until a
    /// voice's file is bundled, bundledAdhanVoices keeps the scheduler
    /// on the existing adhan.caf instead of naming a missing file
    /// (which iOS would play as the default sound / silence).
    static let adhanVoices = ["makkah", "madinah", "aqsa", "azhar",
        "rifaat", "abdulbasit", "husary", "shuaisha", "mustafa",
        "afasy", "qatami", "dosari", "turkey"]
    /// Voices whose adhan-<key>.caf is actually in the app bundle.
    /// Add a key here only together with its .caf file.
    static let bundledAdhanVoices: Set<String> = []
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
    static var adhanSoundName: String {
        guard let v = adhanMuezzin, bundledAdhanVoices.contains(v)
        else { return "adhan.caf" }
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
        if let data = SakinaShared.defaults.data(forKey: "today-tasks-state"),
           let saved = try? JSONDecoder().decode(SakinaTodayTasks.self, from: data),
           saved.date == wanted {
            return saved.sanitized()
        }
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
    func save() {
        let clean = sanitized()
        SakinaShared.defaults.set(try? JSONEncoder().encode(clean),
                                  forKey: "today-tasks-state")
        // Keep the legacy string in step for older page builds.
        SakinaNotify.todayTasksDone = clean.date + "|" + clean.done.joined(separator: ",")
        SakinaShared.defaults.synchronize()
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
                              salawat: Int, updatedAt: Double) {
        guard date == dateKey() else { return }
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
    static var method: Int { SakinaLocation.prayerMethod }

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
    /// Apply the loudest delivery iOS currently permits to content.
    static func applyAudible(_ content: UNMutableNotificationContent,
                             soundName: String) {
        content.relevanceScore = 1.0
        if criticalEnabled {
            content.interruptionLevel = .critical
            content.sound = UNNotificationSound.criticalSoundNamed(
                UNNotificationSoundName(soundName), withAudioVolume: 1.0)
        } else {
            content.interruptionLevel = .timeSensitive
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
    // 63−23=40 → 3 full days ×(10 prayer+3 tasks)=39 + 1 nearest
    // prayer event = 63 scheduled + 1 test = 64. ✓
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
        let fixed = ["morning", "evening"]
            .filter { SakinaNotify.adhkarOn($0) }.count
            + (SakinaNotify.salawatInterval > 0 ? 1 : 0)
            + SakinaNotify.customAdhkar.filter(\.enabled).count
        var remaining = max(0, 63 - fixed) // 64 cap − 1 test slot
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
        center.getPendingNotificationRequests { pending in
            let ids = pending.map(\.identifier)
            // Drop dated prayer/task requests whose day has passed and
            // legacy offset ids beyond any horizon, so pending requests
            // cannot accumulate across days / version changes. Future
            // dated requests stay: a failed fetch must not cancel them.
            let todayKey = SakinaTodayTasks.dateKey()
            center.removePendingNotificationRequests(withIdentifiers: ids.filter { id in
                guard id.hasPrefix("prayer-") || id.hasPrefix("task-"),
                      !id.hasSuffix("-test") else { return false }
                let suffix = String(id.suffix(10))
                if suffix.count == 10, suffix.allSatisfy({ $0.isNumber || $0 == "-" }),
                   suffix.contains("-") { return suffix < todayKey }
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
            scheduleCustomAdhkar(center, pending: pending)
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
            let wanted = SakinaNotify.salawatInterval
            let existing = pending.first { $0.identifier == "salawat-reminder" }
            let existingInterval = (existing?.trigger
                as? UNTimeIntervalNotificationTrigger)?.timeInterval
            if wanted > 0, let existingInterval,
               abs(existingInterval - TimeInterval(wanted * 60)) < 1,
               SakinaShared.defaults.integer(forKey: "salawat-scheduled-voice") == SakinaNotify.salawatVoice,
               SakinaShared.defaults.integer(forKey: "salawat-scheduled-audible") == 4 {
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
                })
                done()
                return
            }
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
            let horizonEndKey = Calendar.current.date(
                byAdding: .day, value: horizon, to: Date())
                .map { SakinaTodayTasks.dateKey($0) } ?? todayKey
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
            let finishLock = NSLock()
            var remaining = horizon
            func fetchDone() {
                finishLock.lock(); remaining -= 1
                let last = remaining == 0; finishLock.unlock()
                if last { done() }
            }
            for dayOffset in 0..<horizon {
                guard let date = Calendar.current.date(byAdding: .day, value: dayOffset, to: Date())
                else { fetchDone(); continue }
                let dateKey = SakinaTodayTasks.dateKey(date)
                fetchTimings(date: date) { timings in
                    defer { fetchDone() }
                    guard let timings else { return } // keep existing schedule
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
                              let prayerAt = makeDate(day: date, time: t)
                        else { continue }
                        if SakinaNotify.adhanMaster, prayerAt > Date() {
                            let content = UNMutableNotificationContent()
                            content.title = "حان وقت صلاة \(arabic)"
                            content.body = "الله أكبر، الله أكبر · حي على الصلاة\nفضلها: ﴿إِنَّ الصَّلَاةَ تَنْهَىٰ عَنِ الْفَحْشَاءِ وَالْمُنكَرِ﴾ [العنكبوت: ٤٥]، والصلوات الخمس كفّارة لما بينهن ما اجتُنبت الكبائر (رواه مسلم)."
                            stampTask(content, key: key.lowercased(), date: prayerAt)
                            applyAudible(content, soundName: SakinaNotify.adhanSoundName)
                            let comps = Calendar.current.dateComponents(
                                [.year, .month, .day, .hour, .minute], from: prayerAt)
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
                                let comps = Calendar.current.dateComponents(
                                    [.year, .month, .day, .hour, .minute], from: fire)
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
            if let existingInterval,
               abs(existingInterval - TimeInterval(dhikr.intervalMinutes * 60)) < 1,
               sameText { continue }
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
                content.interruptionLevel = .timeSensitive
            }
            center.add(UNNotificationRequest(
                identifier: id, content: content,
                trigger: UNTimeIntervalNotificationTrigger(
                    timeInterval: TimeInterval(dhikr.intervalMinutes * 60),
                    repeats: true)))
        }
    }

    static func scheduleSalawat(_ center: UNUserNotificationCenter) {
        let minutes = SakinaNotify.salawatInterval
        // Only intervals the settings UI offers; a corrupted value must
        // never reach a repeating time-interval trigger.
        guard minutes > 0 else { return }
        SakinaNotify.salawatAnchor = Date().timeIntervalSince1970
        SakinaShared.defaults.set(SakinaNotify.salawatVoice, forKey: "salawat-scheduled-voice")
        SakinaShared.defaults.set(4, forKey: "salawat-scheduled-audible")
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
    static func testAdhan() {
        let content = UNMutableNotificationContent()
        content.title = "تجربة الأذان"
        content.body = "كده هيوصلك الأذان وقت كل صلاة مفعّلة\nفضلها: ﴿إِنَّ الصَّلَاةَ تَنْهَىٰ عَنِ الْفَحْشَاءِ وَالْمُنكَرِ﴾ [العنكبوت: ٤٥]، والصلوات الخمس كفّارة لما بينهن ما اجتُنبت الكبائر (رواه مسلم)."
        applyAudible(content, soundName: SakinaNotify.adhanSoundName)
        UNUserNotificationCenter.current().add(UNNotificationRequest(
            identifier: "adhan-test", content: content,
            trigger: UNTimeIntervalNotificationTrigger(timeInterval: 5, repeats: false)))
    }

    private static func timingsCacheKey(date: Date) -> String {
        let f = SakinaShared.posixFormatter("dd-MM-yyyy")
        // Keyed by the effective coordinate (GPS first), matching
        // timingsURL, so cached times are never another city's.
        let locKey = (SakinaLocation.effectiveCoordinate.map {
            "\(Int($0.latitude * 100))-\(Int($0.longitude * 100))"
        } ?? "riyadh") + "-m\(SakinaLocation.prayerMethod)s\(SakinaLocation.prayerSchool)"
        return "timings-cache-\(locKey)-\(f.string(from: date))"
    }
    /// Last known timings for a date (same cache the scheduler fills),
    /// so the widget can show real cached times offline.
    static func cachedTimings(date: Date) -> [String: String]? {
        SakinaShared.defaults.object(forKey: timingsCacheKey(date: date))
            as? [String: String]
    }
    static func storeTimings(_ timings: [String: String], date: Date) {
        SakinaShared.defaults.set(timings, forKey: timingsCacheKey(date: date))
        pruneTimingsCache()
    }
    /// Cache keys are per day/location/method and were never removed.
    /// Keep today onward (scheduler horizon) plus at most 14 keys.
    private static func pruneTimingsCache() {
        let f = SakinaShared.posixFormatter("dd-MM-yyyy")
        let startOfToday = Calendar.current.startOfDay(for: Date())
        let keys = SakinaShared.defaults.keys(withPrefix: "timings-cache-")
        var dated: [(String, Date)] = []
        for key in keys {
            let suffix = String(key.suffix(10))
            if let day = f.date(from: suffix) {
                if day < startOfToday {
                    SakinaShared.defaults.removeObject(forKey: key)
                } else { dated.append((key, day)) }
            }
        }
        if dated.count > 14 {
            for (key, _) in dated.sorted(by: { $0.1 > $1.1 }).dropFirst(14) {
                SakinaShared.defaults.removeObject(forKey: key)
            }
        }
    }

    static func fetchTimings(date: Date, completion: @escaping ([String: String]?) -> Void) {
        let cached = cachedTimings(date: date)
        guard let url = SakinaLocation.timingsURL(date: date, method: method)
        else { completion(cached); return }
        var request = URLRequest(url: url)
        request.timeoutInterval = 15
        URLSession.shared.dataTask(with: request) { data, response, _ in
            guard let data,
                  (response as? HTTPURLResponse)?.statusCode == 200,
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let d = json["data"] as? [String: Any],
                  let timings = d["timings"] as? [String: String],
                  timings["Fajr"] != nil, timings["Isha"] != nil else {
                completion(cached) // offline: last known timings, not Riyadh reset
                return
            }
            storeTimings(timings, date: date)
            completion(timings)
        }.resume()
    }

    static func makeDate(day: Date, time: String) -> Date? {
        let parts = time.split(separator: " ").first?.split(separator: ":")
            .compactMap { Int($0) } ?? []
        guard parts.count >= 2,
              (0...23).contains(parts[0]), (0...59).contains(parts[1])
        else { return nil }
        var comps = Calendar.current.dateComponents([.year, .month, .day], from: day)
        comps.hour = parts[0]; comps.minute = parts[1]
        return Calendar.current.date(from: comps)
    }

    /// Tomorrow's real Fajr from tomorrow's timings (the scheduler
    /// caches the whole horizon, tomorrow included), not today's
    /// Fajr + 24h — the two differ by a minute or two most days and
    /// the widget countdown showed the wrong one after Isha.
    /// Nil when tomorrow is not cached yet; fetchTomorrowFajr fills it.
    static func tomorrowFajrDate() -> Date? {
        guard let tomorrow = Calendar.current.date(
            byAdding: .day, value: 1, to: Date()),
              let fajr = cachedTimings(date: tomorrow)?["Fajr"]
        else { return nil }
        return makeDate(day: tomorrow, time: fajr)
    }
    static func fetchTomorrowFajr(completion: @escaping (Date?) -> Void) {
        guard let tomorrow = Calendar.current.date(
            byAdding: .day, value: 1, to: Date()) else {
            completion(nil); return
        }
        fetchTimings(date: tomorrow) { timings in
            completion(timings?["Fajr"].flatMap {
                makeDate(day: tomorrow, time: $0)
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
        SakinaNotify.setAdhan(prayer, !SakinaNotify.rawAdhanOn(prayer))
        // Wait for the reschedule to land before reloading, so the
        // widget never redraws from the pre-toggle schedule/state.
        await PrayerScheduler.scheduleAllAndWait()
        WidgetCenter.shared.reloadAllTimelines()
        return .result()
    }
}

struct SakinaToggleAdhkarIntent: AppIntent {
    static var title: LocalizedStringResource = "تشغيل / إيقاف الأذكار"
    @Parameter(title: "النوع") var kind: String
    init() { kind = "morning" }
    init(kind: String) { self.kind = kind }
    func perform() async throws -> some IntentResult {
        SakinaNotify.setAdhkar(kind, !SakinaNotify.adhkarOn(kind))
        // Wait for the reschedule to land before reloading, so the
        // widget never redraws from the pre-toggle schedule/state.
        await PrayerScheduler.scheduleAllAndWait()
        WidgetCenter.shared.reloadAllTimelines()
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
        SakinaTodayTasks.toggle(task)
        // Wait for the reschedule to land before reloading, so the
        // widget never redraws from the pre-toggle schedule/state.
        await PrayerScheduler.scheduleAllAndWait()
        WidgetCenter.shared.reloadAllTimelines()
        return .result()
    }
}

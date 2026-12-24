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
}

/// Plain wrapper — deliberately NOT a UserDefaults subclass. Apple does
/// not support subclassing UserDefaults; the previous subclass (added in
/// 1.2) is the prime suspect for the immediate launch crash, because the
/// first settings read happens during startup scheduling. This wrapper
/// exposes the same small API over two real UserDefaults instances.
final class SakinaDefaults: @unchecked Sendable {
    private let suite: UserDefaults?
    private let local: UserDefaults = .standard
    init(suiteName: String) {
        // If the group is unreachable (signing/entitlement mismatch) the
        // suite is nil and everything still works via local defaults.
        suite = UserDefaults(suiteName: suiteName)
        // One-time merge: whichever side still has a known key wins the
        // empty side, so pre-fix values are not lost.
        for key in SakinaDefaults.knownKeys {
            let inSuite = suite?.object(forKey: key)
            let inLocal = local.object(forKey: key)
            if inSuite == nil, let inLocal { suite?.set(inLocal, forKey: key) }
            if inLocal == nil, let inSuite { local.set(inSuite, forKey: key) }
        }
    }
    static let knownKeys = ["adhanMaster", "salawat-interval",
        "adhan-Fajr", "adhan-Dhuhr", "adhan-Asr", "adhan-Maghrib", "adhan-Isha",
        "adhkar-morning", "adhkar-evening",
        "adhkar-morning-hour", "adhkar-morning-minute",
        "adhkar-evening-hour", "adhkar-evening-minute",
        "loc-lat", "loc-lng", "loc-city", "loc-updatedAt",
        "queue", "index", "position", "isPlaying", "duration",
        "updatedAt", "repeatOne"]
    func object(forKey defaultName: String) -> Any? {
        if let v = suite?.object(forKey: defaultName) { return v }
        if let v = local.object(forKey: defaultName) {
            suite?.set(v, forKey: defaultName) // backfill shared suite
            return v
        }
        return nil
    }
    func set(_ value: Any?, forKey defaultName: String) {
        suite?.set(value, forKey: defaultName)
        local.set(value, forKey: defaultName)
    }
    func removeObject(forKey defaultName: String) {
        suite?.removeObject(forKey: defaultName)
        local.removeObject(forKey: defaultName)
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
            index = newQueue.firstIndex(of: track) ?? 0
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
        d.set(latitude, forKey: "loc-lat")
        d.set(longitude, forKey: "loc-lng")
        if let city, !city.isEmpty { d.set(city, forKey: "loc-city") }
        d.set(Date().timeIntervalSince1970, forKey: "loc-updatedAt")
        d.synchronize()
    }
    static var city: String? { SakinaShared.defaults.string(forKey: "loc-city") }
    /// AlAdhan timings URL for a date: by coordinates when we have a fix,
    /// otherwise the Riyadh/Umm al-Qura fallback.
    static func timingsURL(date: Date, method: Int) -> URL? {
        let f = DateFormatter(); f.dateFormat = "dd-MM-yyyy"
        let day = f.string(from: date)
        if let c = coordinate {
            return URL(string: "https://api.aladhan.com/v1/timings/\(day)?latitude=\(c.latitude)&longitude=\(c.longitude)&method=\(method)")
        }
        return URL(string: "https://api.aladhan.com/v1/timingsByCity/\(day)?city=Riyadh&country=Saudi%20Arabia&method=\(method)")
    }
}

/// Native audio engine used by widget intents (and lock-screen commands).
/// The web UI remains the in-app player; the bridge keeps this state in sync
/// so the widget can take over playback without opening the app.
final class NativePlayer: NSObject, @unchecked Sendable {
    static let shared = NativePlayer()
    private var player: AVPlayer?
    private var endObserver: NSObjectProtocol?
    private var remoteConfigured = false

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
        default: break
        }
        WidgetCenter.shared.reloadAllTimelines()
    }

    @MainActor
    private func play() {
        guard let track = SakinaState.current, let url = URL(string: track.url) else { return }
        configureSession(); configureRemote()
        if player == nil || (player?.currentItem?.asset as? AVURLAsset)?.url != url {
            loadAndPlay(); return
        }
        player?.play()
        SakinaState.isPlaying = true
        SakinaState.updatedAt = Date().timeIntervalSince1970
        updateNowPlaying(track)
    }

    @MainActor
    private func pause() {
        if let t = player?.currentTime().seconds, t.isFinite { SakinaState.position = t }
        player?.pause()
        SakinaState.isPlaying = false
        SakinaState.updatedAt = Date().timeIntervalSince1970
        if let track = SakinaState.current { updateNowPlaying(track) }
    }

    @MainActor
    private func step(_ delta: Int) {
        let q = SakinaState.queue
        guard !q.isEmpty else { return }
        // Restart current if well into it and going back, like music players.
        if delta < 0, let t = player?.currentTime().seconds, t > 5 {
            player?.seek(to: .zero); SakinaState.position = 0; player?.play(); return
        }
        SakinaState.index = (SakinaState.index + delta + q.count) % q.count
        SakinaState.position = 0
        loadAndPlay()
    }

    @MainActor
    private func loadAndPlay() {
        guard let track = SakinaState.current, let url = URL(string: track.url) else { return }
        configureSession(); configureRemote()
        let item = AVPlayerItem(url: url)
        if let player { player.replaceCurrentItem(with: item) }
        else { player = AVPlayer(playerItem: item) }
        player?.automaticallyWaitsToMinimizeStalling = true
        if let endObserver { NotificationCenter.default.removeObserver(endObserver) }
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
        SakinaState.updatedAt = Date().timeIntervalSince1970
        updateNowPlaying(track)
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

    /// Salawat reminder interval in minutes; 0 = off (user picks in settings).
    static var salawatInterval: Int {
        get { d.integer(forKey: "salawat-interval") }
        set { d.set(newValue, forKey: "salawat-interval"); d.synchronize() }
    }
}

/// Schedules native adhan broadcasts (adhan.caf, 28s — inside iOS's 30s
/// notification-sound limit) at each enabled prayer for the next 7 days,
/// plus daily morning/evening adhkar reminders at the chosen times.
/// Lives in Shared so widget toggle intents can reschedule immediately.
enum PrayerScheduler {
    static let method = 4 // Umm al-Qura (matches the web page)

    // scheduleAll() is called from app launch, view appearance, settings
    // changes and widget intents — sometimes several at once. Serialize
    // and coalesce bursts so startup never does this work twice (or on
    // the critical launch path: callers also defer it, see AppDelegate).
    private static let gate = NSLock()
    private static var inFlight = false
    private static var rerunRequested = false

    static func scheduleAll() {
        gate.lock()
        if inFlight { rerunRequested = true; gate.unlock(); return }
        inFlight = true
        gate.unlock()
        scheduleAllNow {
            gate.lock()
            let rerun = rerunRequested
            rerunRequested = false
            inFlight = false
            gate.unlock()
            if rerun { scheduleAll() }
        }
    }

    private static func scheduleAllNow(done: @escaping () -> Void) {
        let center = UNUserNotificationCenter.current()
        center.getPendingNotificationRequests { pending in
            let ids = pending.map(\.identifier)
            // Adhkar/salawat need no network: replace them immediately.
            center.removePendingNotificationRequests(withIdentifiers: ids.filter {
                $0.hasPrefix("adhkar-") || $0.hasPrefix("salawat-")
            })
            scheduleAdhkar(center)
            scheduleSalawat(center)
            guard SakinaNotify.adhanMaster else {
                center.removePendingNotificationRequests(withIdentifiers: ids.filter {
                    $0.hasPrefix("prayer-")
                })
                done()
                return
            }
            // Adhan: only replace a day's notifications AFTER its timings
            // are in hand (network or cache). The old code deleted every
            // pending adhan first, so one failed fetch on app open silently
            // cancelled the adhan until the next successful open.
            for dayOffset in 0..<7 {
                guard let date = Calendar.current.date(byAdding: .day, value: dayOffset, to: Date())
                else { continue }
                fetchTimings(date: date) { timings in
                    guard let timings else { return } // keep existing schedule
                    center.removePendingNotificationRequests(withIdentifiers:
                        SakinaNotify.prayers.map { "prayer-\($0.0)-\(dayOffset)" })
                    for (key, arabic) in SakinaNotify.prayers where SakinaNotify.adhanOn(key) {
                        guard let t = timings[key],
                              let fire = makeDate(day: date, time: t), fire > Date()
                        else { continue }
                        let content = UNMutableNotificationContent()
                        content.title = "حان وقت صلاة \(arabic)"
                        content.body = "الله أكبر، الله أكبر · حي على الصلاة"
                        content.sound = UNNotificationSound(
                            named: UNNotificationSoundName("adhan.caf"))
                        content.interruptionLevel = .timeSensitive
                        content.relevanceScore = 1.0
                        let comps = Calendar.current.dateComponents(
                            [.year, .month, .day, .hour, .minute], from: fire)
                        center.add(UNNotificationRequest(
                            identifier: "prayer-\(key)-\(dayOffset)", content: content,
                            trigger: UNCalendarNotificationTrigger(
                                dateMatching: comps, repeats: false)))
                    }
                }
            }
            // Fetches finish async; releasing the gate here is fine —
            // a rerun requested meanwhile simply reschedules cleanly.
            done()
        }
    }

    static func scheduleAdhkar(_ center: UNUserNotificationCenter) {
        for (kind, title, body) in [
            ("morning", "أذكار الصباح", "ابدأ يومك بذكر الله"),
            ("evening", "أذكار المساء", "اختم يومك بذكر الله"),
        ] where SakinaNotify.adhkarOn(kind) {
            let content = UNMutableNotificationContent()
            content.title = title
            content.body = body
            content.sound = .default
            content.interruptionLevel = .timeSensitive
            let time = SakinaNotify.adhkarTime(kind)
            var comps = DateComponents()
            comps.hour = time.hour; comps.minute = time.minute
            center.add(UNNotificationRequest(
                identifier: "adhkar-\(kind)", content: content,
                trigger: UNCalendarNotificationTrigger(dateMatching: comps, repeats: true)))
        }
    }

    static func scheduleSalawat(_ center: UNUserNotificationCenter) {
        let minutes = SakinaNotify.salawatInterval
        // Only intervals the settings UI offers; a corrupted value must
        // never reach a repeating time-interval trigger.
        guard [15, 30, 45, 60, 90, 120, 180].contains(minutes) else { return }
        let content = UNMutableNotificationContent()
        content.title = "صلِّ على النبي ﷺ"
        content.body = "اللهم صلِّ وسلم وبارك على سيدنا محمد"
        // Voice: «صلِّ على النبي، صلى الله عليه وسلم» (salawat.caf, 3.3s)
        content.sound = UNNotificationSound(
            named: UNNotificationSoundName("salawat.caf"))
        center.add(UNNotificationRequest(
            identifier: "salawat-reminder", content: content,
            trigger: UNTimeIntervalNotificationTrigger(
                timeInterval: TimeInterval(minutes * 60), repeats: true)))
    }

    /// Fires a test salawat voice notification in 5 seconds (settings).
    static func testSalawat() {
        let content = UNMutableNotificationContent()
        content.title = "صلِّ على النبي ﷺ"
        content.body = "اللهم صلِّ وسلم وبارك على سيدنا محمد"
        content.sound = UNNotificationSound(
            named: UNNotificationSoundName("salawat.caf"))
        UNUserNotificationCenter.current().add(UNNotificationRequest(
            identifier: "salawat-test", content: content,
            trigger: UNTimeIntervalNotificationTrigger(timeInterval: 5, repeats: false)))
    }

    /// Fires a test adhan notification in 5 seconds (settings sheet).
    static func testAdhan() {
        let content = UNMutableNotificationContent()
        content.title = "تجربة الأذان"
        content.body = "كده هيوصلك الأذان وقت كل صلاة مفعّلة"
        content.sound = UNNotificationSound(named: UNNotificationSoundName("adhan.caf"))
        content.interruptionLevel = .timeSensitive
        UNUserNotificationCenter.current().add(UNNotificationRequest(
            identifier: "adhan-test", content: content,
            trigger: UNTimeIntervalNotificationTrigger(timeInterval: 5, repeats: false)))
    }

    static func fetchTimings(date: Date, completion: @escaping ([String: String]?) -> Void) {
        let f = DateFormatter(); f.dateFormat = "dd-MM-yyyy"
        let locKey = SakinaLocation.coordinate.map { "\(Int($0.latitude * 10))-\(Int($0.longitude * 10))" } ?? "riyadh"
        let cacheKey = "timings-cache-\(locKey)-\(f.string(from: date))"
        let cached = (SakinaShared.defaults.object(forKey: cacheKey)
            as? [String: String])
        guard let url = SakinaLocation.timingsURL(date: date, method: method)
        else { completion(cached); return }
        URLSession.shared.dataTask(with: url) { data, _, _ in
            guard let data,
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let d = json["data"] as? [String: Any],
                  let timings = d["timings"] as? [String: String] else {
                completion(cached) // offline: last known timings, not Riyadh reset
                return
            }
            SakinaShared.defaults.set(timings, forKey: cacheKey)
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
        PrayerScheduler.scheduleAll()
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
        PrayerScheduler.scheduleAll()
        WidgetCenter.shared.reloadAllTimelines()
        return .result()
    }
}

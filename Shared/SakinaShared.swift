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
    // so read the actual granted group from the provisioning profile when
    // present (app process), falling back to the declared ID.
    static let appGroup: String = {
        if let url = Bundle.main.url(forResource: "embedded", withExtension: "mobileprovision"),
           let data = try? Data(contentsOf: url),
           let text = String(data: data, encoding: .isoLatin1),
           let r = text.range(of: #"group\.[A-Za-z0-9._-]+"#, options: .regularExpression) {
            return String(text[r])
        }
        return "group.org.neocities.alsakina.sakina"
    }()
    static var defaults: UserDefaults {
        UserDefaults(suiteName: appGroup) ?? .standard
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
    static func save(latitude: Double, longitude: Double) {
        let d = SakinaShared.defaults
        d.set(latitude, forKey: "loc-lat")
        d.set(longitude, forKey: "loc-lng")
        d.set(Date().timeIntervalSince1970, forKey: "loc-updatedAt")
    }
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
    private static var d: UserDefaults { SakinaShared.defaults }

    static var adhanMaster: Bool {
        get { d.object(forKey: "adhanMaster") as? Bool ?? true }
        set { d.set(newValue, forKey: "adhanMaster") }
    }
    static func adhanOn(_ key: String) -> Bool {
        adhanMaster && (d.object(forKey: "adhan-\(key)") as? Bool ?? true)
    }
    static func setAdhan(_ key: String, _ on: Bool) { d.set(on, forKey: "adhan-\(key)") }

    static func adhkarOn(_ kind: String) -> Bool {
        d.object(forKey: "adhkar-\(kind)") as? Bool ?? true
    }
    static func setAdhkar(_ kind: String, _ on: Bool) { d.set(on, forKey: "adhkar-\(kind)") }
    static func adhkarTime(_ kind: String) -> (hour: Int, minute: Int) {
        let fallback = kind == "morning" ? (6, 0) : (17, 0)
        guard d.object(forKey: "adhkar-\(kind)-hour") != nil else { return fallback }
        return (d.integer(forKey: "adhkar-\(kind)-hour"),
                d.integer(forKey: "adhkar-\(kind)-minute"))
    }
    static func setAdhkarTime(_ kind: String, hour: Int, minute: Int) {
        d.set(hour, forKey: "adhkar-\(kind)-hour")
        d.set(minute, forKey: "adhkar-\(kind)-minute")
    }

    /// Salawat reminder interval in minutes; 0 = off (user picks in settings).
    static var salawatInterval: Int {
        get { d.integer(forKey: "salawat-interval") }
        set { d.set(newValue, forKey: "salawat-interval") }
    }
}

/// Schedules native adhan broadcasts (adhan.caf, 28s — inside iOS's 30s
/// notification-sound limit) at each enabled prayer for the next 7 days,
/// plus daily morning/evening adhkar reminders at the chosen times.
/// Lives in Shared so widget toggle intents can reschedule immediately.
enum PrayerScheduler {
    static let method = 4 // Umm al-Qura (matches the web page)

    static func scheduleAll() {
        let center = UNUserNotificationCenter.current()
        center.getPendingNotificationRequests { pending in
            let ours = pending.map(\.identifier).filter {
                $0.hasPrefix("prayer-") || $0.hasPrefix("adhkar-") || $0.hasPrefix("salawat-")
            }
            center.removePendingNotificationRequests(withIdentifiers: ours)
            scheduleAdhkar(center)
            scheduleSalawat(center)
            guard SakinaNotify.adhanMaster else { return }
            for dayOffset in 0..<7 {
                guard let date = Calendar.current.date(byAdding: .day, value: dayOffset, to: Date())
                else { continue }
                fetchTimings(date: date) { timings in
                    guard let timings else { return }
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
        guard minutes > 0 else { return }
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
        guard let url = SakinaLocation.timingsURL(date: date, method: method)
        else { completion(nil); return }
        URLSession.shared.dataTask(with: url) { data, _, _ in
            guard let data,
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let d = json["data"] as? [String: Any],
                  let timings = d["timings"] as? [String: String] else { completion(nil); return }
            completion(timings)
        }.resume()
    }

    static func makeDate(day: Date, time: String) -> Date? {
        let parts = time.split(separator: " ").first?.split(separator: ":")
            .compactMap { Int($0) } ?? []
        guard parts.count >= 2 else { return nil }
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
        SakinaNotify.setAdhan(prayer, !SakinaNotify.adhanOn(prayer))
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

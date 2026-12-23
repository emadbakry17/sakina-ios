import SwiftUI
import WebKit
import UserNotifications
import WidgetKit

@main
struct SakinaApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) var delegate
    var body: some Scene { WindowGroup { ContentView() } }
}

final class AppDelegate: NSObject, UIApplicationDelegate {
    func application(_ app: UIApplication, didFinishLaunchingWithOptions o: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge]) { granted, _ in
            if granted { PrayerScheduler.scheduleAll() }
        }
        return true
    }
}

struct ContentView: View {
    var body: some View {
        WebView(url: URL(string: "https://alsakina.neocities.org/prototype")!)
            .ignoresSafeArea()
            .onAppear { PrayerScheduler.scheduleAll(); WidgetCenter.shared.reloadAllTimelines() }
    }
}

struct WebView: UIViewRepresentable {
    let url: URL
    func makeUIView(context: Context) -> WKWebView {
        let cfg = WKWebViewConfiguration()
        cfg.allowsInlineMediaPlayback = true
        cfg.mediaTypesRequiringUserActionForPlayback = []
        let wv = WKWebView(frame: .zero, configuration: cfg)
        wv.allowsBackForwardNavigationGestures = true
        wv.load(URLRequest(url: url))
        return wv
    }
    func updateUIView(_ uiView: WKWebView, context: Context) {}
}

// MARK: - Prayer notifications (Riyadh, Umm al-Qura; edit constants to change)
enum PrayerScheduler {
    static let city = "Riyadh", country = "Saudi Arabia", method = 4 // 4 = Umm al-Qura
    static let prayers = [("Fajr","الفجر"),("Dhuhr","الظهر"),("Asr","العصر"),("Maghrib","المغرب"),("Isha","العشاء")]

    static func scheduleAll() {
        let center = UNUserNotificationCenter.current()
        center.removeAllPendingNotificationRequests()
        scheduleAzkar(center)
        for dayOffset in 0..<7 {
            guard let date = Calendar.current.date(byAdding: .day, value: dayOffset, to: Date()) else { continue }
            fetchTimings(date: date) { timings in
                guard let timings else { return }
                for (key, arabic) in prayers {
                    guard let t = timings[key], let fire = makeDate(day: date, time: t), fire > Date() else { continue }
                    let content = UNMutableNotificationContent()
                    content.title = "حان وقت صلاة \(arabic)"
                    content.body = "حي على الصلاة"
                    content.sound = UNNotificationSound(named: UNNotificationSoundName("adhan.caf"))
                    let comps = Calendar.current.dateComponents([.year,.month,.day,.hour,.minute], from: fire)
                    let trigger = UNCalendarNotificationTrigger(dateMatching: comps, repeats: false)
                    center.add(UNNotificationRequest(identifier: "prayer-\(key)-\(dayOffset)", content: content, trigger: trigger))
                }
            }
        }
    }

    static func scheduleAzkar(_ center: UNUserNotificationCenter) {
        for (id, title, hour) in [("azkar-morning","أذكار الصباح",6),("azkar-evening","أذكار المساء",17)] {
            let content = UNMutableNotificationContent()
            content.title = title; content.body = "افتح سكينة وابدأ أذكارك"; content.sound = .default
            var comps = DateComponents(); comps.hour = hour; comps.minute = 0
            center.add(UNNotificationRequest(identifier: id, content: content,
                trigger: UNCalendarNotificationTrigger(dateMatching: comps, repeats: true)))
        }
    }

    static func fetchTimings(date: Date, completion: @escaping ([String:String]?) -> Void) {
        let f = DateFormatter(); f.dateFormat = "dd-MM-yyyy"
        let urlStr = "https://api.aladhan.com/v1/timingsByCity/\(f.string(from: date))?city=\(city)&country=\(country.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed)!)&method=\(method)"
        guard let url = URL(string: urlStr) else { completion(nil); return }
        URLSession.shared.dataTask(with: url) { data, _, _ in
            guard let data,
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String:Any],
                  let d = json["data"] as? [String:Any],
                  let timings = d["timings"] as? [String:String] else { completion(nil); return }
            completion(timings)
        }.resume()
    }

    static func makeDate(day: Date, time: String) -> Date? {
        let parts = time.split(separator: " ").first?.split(separator: ":").compactMap { Int($0) } ?? []
        guard parts.count >= 2 else { return nil }
        var comps = Calendar.current.dateComponents([.year,.month,.day], from: day)
        comps.hour = parts[0]; comps.minute = parts[1]
        return Calendar.current.date(from: comps)
    }
}

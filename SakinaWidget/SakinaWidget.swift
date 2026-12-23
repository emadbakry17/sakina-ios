import WidgetKit
import SwiftUI

struct PrayerEntry: TimelineEntry {
    let date: Date
    let nextName: String
    let nextTime: String
    let times: [(String,String)]
}

struct Provider: TimelineProvider {
    func placeholder(in context: Context) -> PrayerEntry {
        PrayerEntry(date: Date(), nextName: "المغرب", nextTime: "5:10 م",
                    times: [("الفجر","5:20"),("الظهر","12:00"),("العصر","3:15"),("المغرب","5:10"),("العشاء","6:40")])
    }
    func getSnapshot(in context: Context, completion: @escaping (PrayerEntry) -> Void) {
        fetch { completion($0 ?? placeholder(in: context)) }
    }
    func getTimeline(in context: Context, completion: @escaping (Timeline<PrayerEntry>) -> Void) {
        fetch { entry in
            let e = entry ?? placeholder(in: context)
            completion(Timeline(entries: [e], policy: .after(Date().addingTimeInterval(3600))))
        }
    }
    func fetch(completion: @escaping (PrayerEntry?) -> Void) {
        let url = URL(string: "https://api.aladhan.com/v1/timingsByCity?city=Riyadh&country=Saudi%20Arabia&method=4")!
        URLSession.shared.dataTask(with: url) { data, _, _ in
            guard let data,
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String:Any],
                  let d = json["data"] as? [String:Any],
                  let t = d["timings"] as? [String:String] else { completion(nil); return }
            let order = [("Fajr","الفجر"),("Dhuhr","الظهر"),("Asr","العصر"),("Maghrib","المغرب"),("Isha","العشاء")]
            let now = Date(); var next = order[0]; var nextStr = t["Fajr"] ?? ""
            for (k, ar) in order {
                guard let s = t[k] else { continue }
                let p = s.split(separator: " ").first?.split(separator: ":").compactMap { Int($0) } ?? []
                guard p.count >= 2 else { continue }
                var c = Calendar.current.dateComponents([.year,.month,.day], from: now)
                c.hour = p[0]; c.minute = p[1]
                if let fire = Calendar.current.date(from: c), fire > now { next = (k, ar); nextStr = s; break }
            }
            completion(PrayerEntry(date: now, nextName: next.1,
                                   nextTime: String(nextStr.split(separator: " ").first ?? ""),
                                   times: order.map { ($0.1, String((t[$0.0] ?? "").split(separator: " ").first ?? "")) }))
        }.resume()
    }
}

struct SakinaWidgetView: View {
    var entry: PrayerEntry
    var body: some View {
        VStack(alignment: .trailing, spacing: 4) {
            Text("سكينة").font(.caption).foregroundColor(.secondary)
            Text("الصلاة القادمة: \(entry.nextName)").font(.headline)
            Text(entry.nextTime).font(.title2).bold()
            ForEach(entry.times, id: \.0) { row in
                HStack { Text(row.1); Spacer(); Text(row.0) }.font(.caption2)
            }
        }
        .environment(\.layoutDirection, .rightToLeft)
        .widgetURL(URL(string: "https://alsakina.neocities.org/prototype"))
    }
}

@main
struct SakinaWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "SakinaPrayerWidget", provider: Provider()) { entry in
            SakinaWidgetView(entry: entry)
        }
        .configurationDisplayName("مواقيت الصلاة")
        .description("الصلاة القادمة ومواقيت اليوم من سكينة")
        .supportedFamilies([.systemSmall, .systemMedium])
    }
}

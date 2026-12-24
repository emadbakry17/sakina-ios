import WidgetKit
import AppIntents
import SwiftUI
import UIKit

// Sakina widgets restyled like Anghami/Quranify players — cover art,
// clean circular transport, live progress — in Sakina's identity
// (deep green + gold on cream), Arabic RTL throughout.

// MARK: - Data

struct PrayerTime: Identifiable {
    let id = UUID()
    let key: String
    let name: String
    let time: String
    let date: Date?
}

struct PrayerEntry: TimelineEntry {
    let date: Date
    let nextName: String
    let nextTime: String
    let nextDate: Date?
    let times: [PrayerTime]
    // Playback snapshot (from the shared App Group state)
    var trackTitle: String = "استكمال آخر تلاوة"
    var reciter: String = "سكينة"
    var artworkData: Data? = nil
    var position: Double = 0
    var duration: Double = 0
    var isPlaying: Bool = false
    var repeatOne: Bool = false
    // Notification settings snapshot
    var adhanOn: [String: Bool] = [:]
    var adhkarMorning: Bool = true
    var adhkarEvening: Bool = true
    var salawatInterval: Int = 0
}

private let prayerOrder = [("Fajr", "الفجر"), ("Sunrise", "الشروق"), ("Dhuhr", "الظهر"),
                           ("Asr", "العصر"), ("Maghrib", "المغرب"), ("Isha", "العشاء")]

/// Reads current playback + notification settings from shared state.
private func snapshot(into entry: inout PrayerEntry) {
    if let track = SakinaState.current {
        entry.trackTitle = track.title
        entry.reciter = track.reciter.isEmpty ? "سكينة" : track.reciter
    }
    entry.isPlaying = SakinaState.isPlaying
    entry.repeatOne = SakinaState.repeatOne
    entry.duration = SakinaState.duration
    var pos = SakinaState.position
    if entry.isPlaying, SakinaState.updatedAt > 0 {
        pos += max(0, Date().timeIntervalSince1970 - SakinaState.updatedAt)
    }
    entry.position = entry.duration > 0 ? min(pos, entry.duration) : pos
    entry.adhanOn = Dictionary(uniqueKeysWithValues:
        SakinaNotify.prayers.map { ($0.0, SakinaNotify.adhanOn($0.0)) })
    entry.adhkarMorning = SakinaNotify.adhkarOn("morning")
    entry.adhkarEvening = SakinaNotify.adhkarOn("evening")
    entry.salawatInterval = SakinaNotify.salawatInterval
}

struct Provider: TimelineProvider {
    func placeholder(in context: Context) -> PrayerEntry {
        let now = Date()
        let sample: [(String, String, String, Int)] = [
            ("Fajr", "الفجر", "5:20", -360), ("Sunrise", "الشروق", "6:40", -280),
            ("Dhuhr", "الظهر", "12:00", 60), ("Asr", "العصر", "3:15", 255),
            ("Maghrib", "المغرب", "5:10", 370), ("Isha", "العشاء", "6:40", 460)]
        var entry = PrayerEntry(date: now, nextName: "الظهر", nextTime: "12:00",
                                nextDate: now.addingTimeInterval(3600),
                                times: sample.map {
                                    PrayerTime(key: $0.0, name: $0.1, time: $0.2,
                                               date: now.addingTimeInterval(TimeInterval($0.3 * 60))) })
        snapshot(into: &entry)
        return entry
    }

    func getSnapshot(in context: Context, completion: @escaping (PrayerEntry) -> Void) {
        fetch { completion($0.first ?? placeholder(in: context)) }
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<PrayerEntry>) -> Void) {
        fetch { entries in
            let list = entries.isEmpty ? [placeholder(in: context)] : entries
            let refresh = list.first?.nextDate ?? Date().addingTimeInterval(3600)
            completion(Timeline(entries: list, policy: .after(refresh.addingTimeInterval(60))))
        }
    }

    func fetch(completion: @escaping ([PrayerEntry]) -> Void) {
        let group = DispatchGroup()
        var fetchedTimes: [PrayerTime] = []
        var artwork: Data? = nil

        group.enter()
        guard let url = SakinaLocation.timingsURL(date: Date(), method: 4) else {
            completion([]); return
        }
        URLSession.shared.dataTask(with: url) { data, _, _ in
            defer { group.leave() }
            guard let data,
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let d = json["data"] as? [String: Any],
                  let t = d["timings"] as? [String: String] else { return }
            let now = Date()
            fetchedTimes = prayerOrder.map { key, arabic in
                let raw = String((t[key] ?? "").split(separator: " ").first ?? "")
                return PrayerTime(key: key, name: arabic, time: raw,
                                  date: Self.dateToday(raw, from: now))
            }
        }.resume()

        if let art = SakinaState.current?.artwork, let artURL = URL(string: art) {
            group.enter()
            URLSession.shared.dataTask(with: artURL) { data, _, _ in
                artwork = data
                group.leave()
            }.resume()
        }

        group.notify(queue: .main) {
            guard !fetchedTimes.isEmpty else { completion([]); return }
            var entries = Self.entries(from: fetchedTimes, now: Date())
            for i in entries.indices {
                snapshot(into: &entries[i])
                entries[i].artworkData = artwork
            }
            completion(entries)
        }
    }

    static func dateToday(_ hhmm: String, from now: Date) -> Date? {
        let p = hhmm.split(separator: ":").compactMap { Int($0) }
        guard p.count >= 2 else { return nil }
        var c = Calendar.current.dateComponents([.year, .month, .day], from: now)
        c.hour = p[0]; c.minute = p[1]; c.second = 0
        return Calendar.current.date(from: c)
    }

    static func entries(from times: [PrayerTime], now: Date) -> [PrayerEntry] {
        let prayers = times.filter { $0.key != "Sunrise" }
        func entry(at moment: Date) -> PrayerEntry {
            if let next = prayers.first(where: { ($0.date ?? .distantPast) > moment }) {
                return PrayerEntry(date: moment, nextName: next.name, nextTime: next.time,
                                   nextDate: next.date, times: times)
            }
            let fajr = prayers.first
            return PrayerEntry(date: moment, nextName: fajr?.name ?? "الفجر",
                               nextTime: fajr?.time ?? "",
                               nextDate: fajr?.date?.addingTimeInterval(86400), times: times)
        }
        var result = [entry(at: now)]
        for p in prayers {
            if let d = p.date, d > now { result.append(entry(at: d.addingTimeInterval(1))) }
        }
        return result
    }
}

// MARK: - Sakina identity

private let green = Color(red: 0.04, green: 0.35, blue: 0.25)
private let greenDeep = Color(red: 0.01, green: 0.16, blue: 0.12)
private let gold = Color(red: 0.83, green: 0.65, blue: 0.30)
private let cream = Color(red: 0.98, green: 0.96, blue: 0.90)

private struct SakinaBackground: View {
    var body: some View {
        ZStack {
            LinearGradient(colors: [green, greenDeep],
                           startPoint: .topTrailing, endPoint: .bottomLeading)
            Circle().fill(gold.opacity(0.16)).frame(width: 180, height: 180)
                .blur(radius: 42).offset(x: -90, y: -80)
            Circle().fill(cream.opacity(0.07)).frame(width: 150, height: 150)
                .blur(radius: 36).offset(x: 110, y: 90)
        }
    }
}

/// iOS 17+ requires every widget view to adopt the containerBackground API,
/// otherwise the system replaces the widget with a black
/// "Please adopt containerBackground API" placeholder (seen on device for
/// all six widgets). Home-screen families get Sakina's green/gold identity
/// as the container background; lock-screen accessory families stay clear
/// so the system tinting/blur shows through. The inner SakinaBackground
/// ZStacks are kept so the existing layout and identity render unchanged.
private extension View {
    func sakinaContainerBackground(family: WidgetFamily) -> some View {
        containerBackground(for: .widget) {
            if family == .accessoryInline || family == .accessoryCircular
                || family == .accessoryRectangular {
                Color.clear
            } else {
                SakinaBackground()
            }
        }
    }
}

private struct CountdownText: View {
    let entry: PrayerEntry
    var body: some View {
        if let next = entry.nextDate, next > entry.date {
            Text(timerInterval: entry.date...next, countsDown: true).monospacedDigit()
        } else {
            Text(entry.nextTime)
        }
    }
}

private struct BrandMark: View {
    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: "moon.stars.fill").font(.caption2).foregroundColor(gold)
            Text("سكينة").font(.caption).bold().foregroundColor(cream.opacity(0.9))
        }
    }
}

// MARK: - Player pieces (Anghami/Quranify style)

private struct CoverArt: View {
    let entry: PrayerEntry
    var size: CGFloat = 72
    var body: some View {
        Group {
            if let data = entry.artworkData, let img = UIImage(data: data) {
                Image(uiImage: img).resizable().scaledToFill()
            } else {
                // Generated Sakina cover when no artwork is known yet.
                ZStack {
                    LinearGradient(colors: [gold, green, greenDeep],
                                   startPoint: .topTrailing, endPoint: .bottomLeading)
                    VStack(spacing: 2) {
                        Image(systemName: "moon.stars.fill")
                            .font(.system(size: size * 0.34)).foregroundColor(cream)
                        if size >= 64 {
                            Text("سكينة")
                                .font(.system(size: size * 0.2, weight: .bold, design: .serif))
                                .foregroundColor(cream)
                        }
                    }
                }
            }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: size * 0.18, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: size * 0.18, style: .continuous)
            .stroke(cream.opacity(0.18), lineWidth: 1))
        .shadow(color: .black.opacity(0.35), radius: 8, y: 4)
    }
}

private struct TrackMeta: View {
    let entry: PrayerEntry
    var titleSize: Font = .headline
    var body: some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(entry.trackTitle).font(titleSize).bold().foregroundColor(.white)
                .lineLimit(1).minimumScaleFactor(0.8)
            Text(entry.reciter).font(.caption).foregroundColor(gold)
                .lineLimit(1).minimumScaleFactor(0.8)
        }
    }
}

private func clock(_ seconds: Double) -> String {
    let s = max(0, Int(seconds))
    return s >= 3600 ? String(format: "%d:%02d:%02d", s / 3600, (s % 3600) / 60, s % 60)
                     : String(format: "%d:%02d", s / 60, s % 60)
}

private struct ProgressBlock: View {
    let entry: PrayerEntry
    var showTimes = true
    var body: some View {
        VStack(spacing: 3) {
            if entry.duration > 0, entry.isPlaying {
                // Live-filling bar without timeline reloads, like music apps.
                let start = entry.date.addingTimeInterval(-entry.position)
                let end = start.addingTimeInterval(entry.duration)
                ProgressView(timerInterval: start...end, countsDown: false)
                    .progressViewStyle(.linear).tint(gold)
                if showTimes {
                    HStack {
                        Text(start, style: .timer)
                        Spacer()
                        Text(timerInterval: entry.date...end, countsDown: true)
                    }
                    .font(.caption2).monospacedDigit().foregroundColor(cream.opacity(0.75))
                }
            } else {
                GeometryReader { geo in
                    ZStack(alignment: .leading) {
                        Capsule().fill(cream.opacity(0.22))
                        Capsule().fill(gold)
                            .frame(width: geo.size.width * fraction)
                    }
                }
                .frame(height: 4)
                if showTimes {
                    HStack {
                        Text(clock(entry.position))
                        Spacer()
                        Text(clock(entry.duration))
                    }
                    .font(.caption2).monospacedDigit().foregroundColor(cream.opacity(0.75))
                }
            }
        }
    }
    private var fraction: CGFloat {
        entry.duration > 0 ? CGFloat(min(1, entry.position / entry.duration)) : 0
    }
}

private struct TransportButton: View {
    let action: String
    let systemImage: String
    var diameter: CGFloat = 40
    var prominent = false
    var active = false
    var body: some View {
        Button(intent: SakinaControlIntent(action: action)) {
            Image(systemName: systemImage)
                .font(.system(size: diameter * (prominent ? 0.42 : 0.4), weight: .semibold))
                .foregroundColor(prominent ? greenDeep : (active ? gold : cream))
                .frame(width: diameter, height: diameter)
                .background(prominent ? cream : cream.opacity(0.13))
                .clipShape(Circle())
                .shadow(color: .black.opacity(prominent ? 0.3 : 0.12),
                        radius: prominent ? 7 : 3, y: 3)
        }
        .buttonStyle(.plain)
    }
}

/// Clean circular transport: prev · play/pause · next (RTL: next on left).
private struct Transport: View {
    let entry: PrayerEntry
    var playDiameter: CGFloat = 54
    var sideDiameter: CGFloat = 40
    var body: some View {
        HStack(spacing: 14) {
            TransportButton(action: "prev", systemImage: "backward.end.fill",
                            diameter: sideDiameter)
            TransportButton(action: "playpause",
                            systemImage: entry.isPlaying ? "pause.fill" : "play.fill",
                            diameter: playDiameter, prominent: true)
            TransportButton(action: "next", systemImage: "forward.end.fill",
                            diameter: sideDiameter)
        }
    }
}

private struct SecondaryControls: View {
    let entry: PrayerEntry
    var body: some View {
        HStack(spacing: 18) {
            TransportButton(action: "shuffle", systemImage: "shuffle", diameter: 34)
            TransportButton(action: "resume", systemImage: "arrow.counterclockwise",
                            diameter: 34)
            TransportButton(action: "repeat", systemImage: "repeat", diameter: 34,
                            active: entry.repeatOne)
        }
    }
}

/// Full player card used by medium/large media + combined widgets.
private struct PlayerCard: View {
    let entry: PrayerEntry
    var coverSize: CGFloat = 84
    var full = false
    var body: some View {
        VStack(spacing: 9) {
            HStack(spacing: 12) {
                CoverArt(entry: entry, size: coverSize)
                VStack(alignment: .leading, spacing: 7) {
                    TrackMeta(entry: entry)
                    ProgressBlock(entry: entry)
                }
            }
            Transport(entry: entry)
            if full { SecondaryControls(entry: entry) }
        }
    }
}

// MARK: - Prayer pieces

private struct NextPrayerHeader: View {
    let entry: PrayerEntry
    var body: some View {
        HStack(alignment: .center) {
            VStack(alignment: .leading, spacing: 1) {
                Text("الصلاة القادمة · \(entry.nextName) \(entry.nextTime)")
                    .font(.headline).foregroundColor(.white).lineLimit(1)
                    .minimumScaleFactor(0.8)
                HStack(spacing: 3) {
                    Image(systemName: "bell.fill").font(.caption2)
                    Text("متبقي")
                    CountdownText(entry: entry)
                }
                .font(.caption).foregroundColor(gold)
            }
            Spacer()
            BrandMark()
        }
    }
}

private struct TimesList: View {
    let entry: PrayerEntry
    var compact = false
    var showBells = false
    var body: some View {
        VStack(spacing: compact ? 2 : 4) {
            ForEach(entry.times) { row in
                let isNext = row.name == entry.nextName
                HStack(spacing: 6) {
                    Text(row.name)
                    Spacer()
                    Text(row.time).monospacedDigit()
                    if showBells, row.key != "Sunrise" {
                        Button(intent: SakinaToggleAdhanIntent(prayer: row.key)) {
                            Image(systemName: (entry.adhanOn[row.key] ?? true)
                                  ? "bell.fill" : "bell.slash.fill")
                                .font(.caption)
                                .foregroundColor((entry.adhanOn[row.key] ?? true)
                                                 ? gold : cream.opacity(0.35))
                                .frame(width: 26, height: 22)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .font(compact ? .caption : .callout)
                .fontWeight(isNext ? .bold : .regular)
                .foregroundColor(isNext ? gold : cream)
                .padding(.horizontal, 8).padding(.vertical, compact ? 2 : 3)
                .background(isNext ? cream.opacity(0.13) : Color.clear)
                .clipShape(RoundedRectangle(cornerRadius: 9))
            }
        }
    }
}

private func twoColumnTimes(_ entry: PrayerEntry) -> some View {
    HStack(alignment: .top, spacing: 14) {
        TimesList(entry: PrayerEntry(date: entry.date, nextName: entry.nextName,
                                     nextTime: entry.nextTime, nextDate: entry.nextDate,
                                     times: Array(entry.times.prefix(3))), compact: true)
        TimesList(entry: PrayerEntry(date: entry.date, nextName: entry.nextName,
                                     nextTime: entry.nextTime, nextDate: entry.nextDate,
                                     times: Array(entry.times.suffix(3))), compact: true)
    }
}

/// Adhkar + salawat chips (toggles run without opening the app).
private struct ReminderChips: View {
    let entry: PrayerEntry
    var body: some View {
        HStack(spacing: 7) {
            chip(label: "أذكار الصباح", icon: "sunrise.fill", on: entry.adhkarMorning,
                 intent: SakinaToggleAdhkarIntent(kind: "morning"))
            chip(label: "أذكار المساء", icon: "sunset.fill", on: entry.adhkarEvening,
                 intent: SakinaToggleAdhkarIntent(kind: "evening"))
            Link(destination: URL(string: "sakina://adhan")!) {
                HStack(spacing: 4) {
                    Image(systemName: "heart.fill").font(.caption2)
                    Text(entry.salawatInterval > 0
                         ? "الصلاة على النبي · كل \(entry.salawatInterval) د"
                         : "الصلاة على النبي ﷺ")
                        .font(.caption2).bold().lineLimit(1)
                }
                .foregroundColor(entry.salawatInterval > 0 ? greenDeep : cream)
                .padding(.horizontal, 9).padding(.vertical, 6)
                .background(entry.salawatInterval > 0 ? gold : cream.opacity(0.13))
                .clipShape(Capsule())
            }
        }
    }
    private func chip(label: String, icon: String, on: Bool,
                      intent: SakinaToggleAdhkarIntent) -> some View {
        Button(intent: intent) {
            HStack(spacing: 4) {
                Image(systemName: icon).font(.caption2)
                Text(label).font(.caption2).bold().lineLimit(1)
            }
            .foregroundColor(on ? greenDeep : cream.opacity(0.6))
            .padding(.horizontal, 9).padding(.vertical, 6)
            .background(on ? cream : cream.opacity(0.13))
            .clipShape(Capsule())
        }
        .buttonStyle(.plain)
    }
}

// MARK: - 1) Next prayer (small + lock screen)

struct NextPrayerView: View {
    @Environment(\.widgetFamily) var family
    var entry: PrayerEntry
    var body: some View {
        Group {
            switch family {
            case .accessoryInline:
                Text("\(entry.nextName) \(entry.nextTime)")
            case .accessoryCircular:
                VStack(spacing: 0) {
                    Image(systemName: "moon.stars.fill").font(.caption2)
                    Text(entry.nextName).font(.caption2).bold().minimumScaleFactor(0.7)
                    Text(entry.nextTime).font(.caption2).monospacedDigit()
                }.widgetAccentable()
            case .accessoryRectangular:
                VStack(alignment: .leading, spacing: 1) {
                    Text("سكينة · الصلاة القادمة").font(.caption2)
                    Text("\(entry.nextName) · \(entry.nextTime)").font(.headline)
                    HStack(spacing: 3) { Text("متبقي"); CountdownText(entry: entry) }
                        .font(.caption)
                }.widgetAccentable()
            default:
                ZStack {
                    SakinaBackground()
                    VStack(alignment: .leading, spacing: 3) {
                        BrandMark()
                        Spacer()
                        Text("الصلاة القادمة").font(.caption)
                            .foregroundColor(cream.opacity(0.8))
                        Text(entry.nextName)
                            .font(.system(size: 34, weight: .bold, design: .serif))
                            .foregroundColor(.white)
                        HStack(spacing: 6) {
                            Text(entry.nextTime).font(.title3).bold()
                                .foregroundColor(gold).monospacedDigit()
                            HStack(spacing: 3) {
                                Text("متبقي"); CountdownText(entry: entry)
                            }
                            .font(.caption2).bold().foregroundColor(greenDeep)
                            .padding(.horizontal, 7).padding(.vertical, 3)
                            .background(gold).clipShape(Capsule())
                        }
                    }
                    .padding(14)
                }
            }
        }
        .environment(\.layoutDirection, .rightToLeft)
        .sakinaContainerBackground(family: family)
        .widgetURL(URL(string: "sakina://prayer"))
    }
}

struct NextPrayerWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "SakinaNextPrayerWidget", provider: Provider()) {
            NextPrayerView(entry: $0)
        }
        .configurationDisplayName("الصلاة القادمة")
        .description("الصلاة القادمة ووقتها والعد التنازلي، للشاشة الرئيسية وشاشة القفل")
        .supportedFamilies([.systemSmall, .accessoryInline, .accessoryCircular,
                            .accessoryRectangular])
        .contentMarginsDisabled()
    }
}

// MARK: - 2) All prayer times (medium + large)

struct AllTimesView: View {
    @Environment(\.widgetFamily) var family
    var entry: PrayerEntry
    var body: some View {
        ZStack {
            SakinaBackground()
            VStack(alignment: .leading, spacing: 8) {
                NextPrayerHeader(entry: entry)
                if family == .systemLarge {
                    TimesList(entry: entry)
                    Spacer(minLength: 0)
                    ReminderChips(entry: entry)
                } else {
                    twoColumnTimes(entry)
                }
            }
            .padding(14)
        }
        .environment(\.layoutDirection, .rightToLeft)
        .sakinaContainerBackground(family: family)
        .widgetURL(URL(string: "sakina://prayer"))
    }
}

struct AllTimesWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "SakinaAllTimesWidget", provider: Provider()) {
            AllTimesView(entry: $0)
        }
        .configurationDisplayName("مواقيت الصلاة")
        .description("كل مواقيت اليوم مع تمييز الصلاة القادمة والأذكار")
        .supportedFamilies([.systemMedium, .systemLarge])
        .contentMarginsDisabled()
    }
}

// MARK: - 3) Resume last recitation (medium + large)

struct ResumeView: View {
    @Environment(\.widgetFamily) var family
    var entry: PrayerEntry
    var body: some View {
        ZStack {
            SakinaBackground()
            VStack(alignment: .leading, spacing: 9) {
                NextPrayerHeader(entry: entry)
                if family == .systemLarge { twoColumnTimes(entry) }
                Spacer(minLength: 0)
                HStack(spacing: 12) {
                    CoverArt(entry: entry, size: family == .systemLarge ? 72 : 62)
                    VStack(alignment: .leading, spacing: 6) {
                        TrackMeta(entry: entry)
                        ProgressBlock(entry: entry)
                    }
                    TransportButton(action: "resume",
                                    systemImage: entry.isPlaying ? "pause.fill" : "play.fill",
                                    diameter: 50, prominent: true)
                }
            }
            .padding(14)
        }
        .environment(\.layoutDirection, .rightToLeft)
        .sakinaContainerBackground(family: family)
    }
}

struct ResumeWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "SakinaResumeWidget", provider: Provider()) {
            ResumeView(entry: $0)
        }
        .configurationDisplayName("استكمال التلاوة")
        .description("غلاف التلاوة وتقدّمها وزر استكمال آخر تلاوة مع مواقيت الصلاة")
        .supportedFamilies([.systemMedium, .systemLarge])
        .contentMarginsDisabled()
    }
}

// MARK: - 4) Prayer + adhan + adhkar (small/medium/large + lock screen)

struct PrayerAdhanView: View {
    @Environment(\.widgetFamily) var family
    var entry: PrayerEntry
    var body: some View {
        Group {
            switch family {
            case .accessoryInline:
                Text("🕌 \(entry.nextName) \(entry.nextTime)")
            case .accessoryCircular:
                VStack(spacing: 0) {
                    Image(systemName: "bell.fill").font(.caption2)
                    Text(entry.nextName).font(.caption2).bold().minimumScaleFactor(0.7)
                    Text(entry.nextTime).font(.caption2).monospacedDigit()
                }.widgetAccentable()
            case .accessoryRectangular:
                VStack(alignment: .leading, spacing: 1) {
                    Text("سكينة · الأذان").font(.caption2)
                    Text("\(entry.nextName) · \(entry.nextTime)").font(.headline)
                    HStack(spacing: 3) {
                        Image(systemName: "bell.fill"); Text("متبقي")
                        CountdownText(entry: entry)
                    }.font(.caption)
                }.widgetAccentable()
            case .systemSmall:
                ZStack {
                    SakinaBackground()
                    VStack(alignment: .leading, spacing: 3) {
                        HStack {
                            Image(systemName: "bell.fill").foregroundColor(gold)
                            Spacer(); BrandMark()
                        }
                        Spacer()
                        Text(entry.nextName)
                            .font(.system(size: 34, weight: .bold, design: .serif))
                            .foregroundColor(.white)
                        Text(entry.nextTime).font(.title3).bold()
                            .foregroundColor(gold).monospacedDigit()
                        HStack(spacing: 3) { Text("متبقي"); CountdownText(entry: entry) }
                            .font(.caption).foregroundColor(cream)
                    }
                    .padding(14)
                }
            case .systemMedium:
                ZStack {
                    SakinaBackground()
                    VStack(alignment: .leading, spacing: 8) {
                        NextPrayerHeader(entry: entry)
                        twoColumnTimes(entry)
                        Spacer(minLength: 0)
                        ReminderChips(entry: entry)
                    }
                    .padding(14)
                }
            default: // large: per-prayer adhan bells + adhkar/salawat chips
                ZStack {
                    SakinaBackground()
                    VStack(alignment: .leading, spacing: 8) {
                        NextPrayerHeader(entry: entry)
                        TimesList(entry: entry, showBells: true)
                        Spacer(minLength: 0)
                        ReminderChips(entry: entry)
                        Link(destination: URL(string: "sakina://adhan")!) {
                            HStack(spacing: 6) {
                                Image(systemName: "bell.fill")
                                Text("إعدادات الأذان والأذكار والصلاة على النبي ﷺ")
                                    .font(.subheadline).bold().lineLimit(1)
                                    .minimumScaleFactor(0.8)
                                Spacer()
                            }
                            .foregroundColor(greenDeep)
                            .padding(.horizontal, 12).padding(.vertical, 9)
                            .background(cream)
                            .clipShape(RoundedRectangle(cornerRadius: 14))
                        }
                    }
                    .padding(14)
                }
            }
        }
        .environment(\.layoutDirection, .rightToLeft)
        .sakinaContainerBackground(family: family)
        .widgetURL(URL(string: "sakina://adhan"))
    }
}

struct PrayerAdhanWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "SakinaPrayerAdhanWidget", provider: Provider()) {
            PrayerAdhanView(entry: $0)
        }
        .configurationDisplayName("الصلاة والأذان والأذكار")
        .description("مواقيت اليوم وبث الأذان لكل صلاة وأذكار الصباح والمساء والصلاة على النبي ﷺ")
        .supportedFamilies([.systemSmall, .systemMedium, .systemLarge,
                            .accessoryInline, .accessoryCircular, .accessoryRectangular])
        .contentMarginsDisabled()
    }
}

// MARK: - 5) Media player (small/medium/large + lock screen)

struct MediaPlayerView: View {
    @Environment(\.widgetFamily) var family
    var entry: PrayerEntry
    var body: some View {
        Group {
            switch family {
            case .accessoryInline:
                Text("\(entry.isPlaying ? "⏸" : "▶") \(entry.trackTitle)")
            case .accessoryCircular:
                VStack(spacing: 0) {
                    Image(systemName: entry.isPlaying ? "pause.fill" : "play.fill")
                        .font(.headline)
                    Text("سكينة").font(.caption2).bold()
                }.widgetAccentable()
            case .accessoryRectangular:
                HStack(spacing: 8) {
                    CoverArt(entry: entry, size: 34)
                    VStack(alignment: .leading, spacing: 0) {
                        Text(entry.trackTitle).font(.headline).lineLimit(1)
                        Text(entry.reciter).font(.caption).lineLimit(1)
                    }
                    Spacer()
                    Image(systemName: entry.isPlaying ? "pause.fill" : "play.fill")
                }.widgetAccentable()
            case .systemSmall:
                ZStack {
                    SakinaBackground()
                    VStack(alignment: .leading, spacing: 7) {
                        HStack(alignment: .top, spacing: 9) {
                            CoverArt(entry: entry, size: 52)
                            TrackMeta(entry: entry, titleSize: .subheadline)
                        }
                        ProgressBlock(entry: entry, showTimes: false)
                        Spacer(minLength: 0)
                        Transport(entry: entry, playDiameter: 46, sideDiameter: 34)
                            .frame(maxWidth: .infinity)
                    }
                    .padding(13)
                }
            case .systemMedium:
                ZStack {
                    SakinaBackground()
                    VStack(spacing: 9) {
                        HStack(spacing: 12) {
                            CoverArt(entry: entry, size: 78)
                            VStack(alignment: .leading, spacing: 7) {
                                TrackMeta(entry: entry)
                                ProgressBlock(entry: entry)
                            }
                        }
                        Transport(entry: entry, playDiameter: 50, sideDiameter: 38)
                    }
                    .padding(14)
                }
            default: // large
                ZStack {
                    SakinaBackground()
                    VStack(spacing: 11) {
                        HStack {
                            BrandMark(); Spacer()
                            Image(systemName: "waveform").foregroundColor(gold)
                        }
                        CoverArt(entry: entry, size: 132)
                        TrackMeta(entry: entry, titleSize: .title3)
                            .multilineTextAlignment(.center)
                        ProgressBlock(entry: entry)
                        Transport(entry: entry, playDiameter: 62, sideDiameter: 46)
                        SecondaryControls(entry: entry)
                    }
                    .padding(16)
                }
            }
        }
        .environment(\.layoutDirection, .rightToLeft)
        .sakinaContainerBackground(family: family)
        .overlay {
            if family == .accessoryInline || family == .accessoryCircular ||
               family == .accessoryRectangular {
                Button(intent: SakinaControlIntent(action: "playpause")) { Color.clear }
                    .buttonStyle(.plain)
            }
        }
    }
}

struct MediaPlayerWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "SakinaMediaPlayerWidget", provider: Provider()) {
            MediaPlayerView(entry: $0)
        }
        .configurationDisplayName("مشغّل الوسائط")
        .description("غلاف التلاوة وشريط التقدّم والتحكم الكامل من غير فتح التطبيق")
        .supportedFamilies([.systemSmall, .systemMedium, .systemLarge,
                            .accessoryInline, .accessoryCircular, .accessoryRectangular])
        .contentMarginsDisabled()
    }
}

// MARK: - 6) Combined (small/medium/large + lock screen)

struct CombinedView: View {
    @Environment(\.widgetFamily) var family
    var entry: PrayerEntry
    var body: some View {
        Group {
            switch family {
            case .accessoryInline:
                Text("🕌 \(entry.nextName) \(entry.nextTime) · \(entry.trackTitle)")
            case .accessoryCircular:
                VStack(spacing: 0) {
                    Image(systemName: "moon.stars.fill").font(.caption2)
                    Text(entry.nextName).font(.caption2).bold().minimumScaleFactor(0.7)
                    Text(entry.nextTime).font(.caption2).monospacedDigit()
                }.widgetAccentable()
            case .accessoryRectangular:
                VStack(alignment: .leading, spacing: 1) {
                    Text("سكينة").font(.caption2)
                    Text("\(entry.nextName) · \(entry.nextTime)").font(.headline)
                    HStack(spacing: 3) {
                        Text("متبقي"); CountdownText(entry: entry)
                        Text("· \(entry.trackTitle)").lineLimit(1)
                    }.font(.caption)
                }.widgetAccentable()
            case .systemSmall:
                ZStack {
                    SakinaBackground()
                    VStack(alignment: .leading, spacing: 6) {
                        HStack(spacing: 9) {
                            CoverArt(entry: entry, size: 46)
                            VStack(alignment: .leading, spacing: 0) {
                                Text("\(entry.nextName) · \(entry.nextTime)")
                                    .font(.headline).foregroundColor(.white).lineLimit(1)
                                HStack(spacing: 3) {
                                    Text("متبقي"); CountdownText(entry: entry)
                                }.font(.caption2).foregroundColor(gold)
                            }
                        }
                        TrackMeta(entry: entry, titleSize: .subheadline)
                        ProgressBlock(entry: entry, showTimes: false)
                        Spacer(minLength: 0)
                        Transport(entry: entry, playDiameter: 46, sideDiameter: 34)
                            .frame(maxWidth: .infinity)
                    }
                    .padding(13)
                }
            case .systemMedium:
                ZStack {
                    SakinaBackground()
                    VStack(alignment: .leading, spacing: 9) {
                        Link(destination: URL(string: "sakina://adhan")!) {
                            NextPrayerHeader(entry: entry)
                        }
                        HStack(spacing: 12) {
                            CoverArt(entry: entry, size: 64)
                            VStack(alignment: .leading, spacing: 6) {
                                TrackMeta(entry: entry)
                                ProgressBlock(entry: entry, showTimes: false)
                            }
                            Transport(entry: entry, playDiameter: 48, sideDiameter: 36)
                        }
                    }
                    .padding(14)
                }
            default: // large
                ZStack {
                    SakinaBackground()
                    VStack(alignment: .leading, spacing: 9) {
                        Link(destination: URL(string: "sakina://adhan")!) {
                            NextPrayerHeader(entry: entry)
                        }
                        twoColumnTimes(entry)
                        ReminderChips(entry: entry)
                        Spacer(minLength: 0)
                        PlayerCard(entry: entry, coverSize: 72, full: true)
                    }
                    .padding(14)
                }
            }
        }
        .environment(\.layoutDirection, .rightToLeft)
        .sakinaContainerBackground(family: family)
        .overlay {
            if family == .accessoryInline || family == .accessoryCircular ||
               family == .accessoryRectangular {
                Button(intent: SakinaControlIntent(action: "playpause")) { Color.clear }
                    .buttonStyle(.plain)
            }
        }
    }
}

struct CombinedWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "SakinaCombinedWidget", provider: Provider()) {
            CombinedView(entry: $0)
        }
        .configurationDisplayName("سكينة الشامل")
        .description("الصلاة والأذان والأذكار ومشغّل الوسائط بغلافه وتقدّمه في ويدجت واحد")
        .supportedFamilies([.systemSmall, .systemMedium, .systemLarge,
                            .accessoryInline, .accessoryCircular, .accessoryRectangular])
        .contentMarginsDisabled()
    }
}

// MARK: - Bundle

@main
struct SakinaWidgetBundle: WidgetBundle {
    var body: some Widget {
        PrayerAdhanWidget()
        MediaPlayerWidget()
        CombinedWidget()
        NextPrayerWidget()
        AllTimesWidget()
        ResumeWidget()
    }
}

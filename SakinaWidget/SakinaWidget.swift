import WidgetKit
import AppIntents
import SwiftUI
import UIKit
import ImageIO
import UniformTypeIdentifiers

// Sakina widgets restyled like Anghami/Quranify players — cover art,
// clean circular transport, live progress — in Sakina's identity
// (Sakina black-and-white theme: black dominant with a gradient,
// white text), Arabic RTL throughout. Theme colours only — artwork
// (logo / reciter photos / flags) is never filtered and stays coloured.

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
    /// Downsampled (~300px) cover as a file in the App Group
    /// container, shared by reference across all timeline entries —
    /// never the original Data duplicated into every entry, which
    /// could blow the widget extension's ~30MB memory limit when
    /// UIImage decoded it at full resolution (audit C4).
    /// artworkData is only the fallback when the App Group container
    /// is unreachable (AltStore signing), and even then it holds
    /// only the small downsampled JPEG, not the original.
    var artworkFileURL: URL? = nil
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
    entry.duration = SakinaState.cleanSeconds(SakinaState.duration)
    entry.position = SakinaState.livePosition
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
            ("Fajr", "الفجر", "5:20 ص", -360), ("Sunrise", "الشروق", "6:40 ص", -280),
            ("Dhuhr", "الظهر", "12:00 م", 60), ("Asr", "العصر", "3:15 م", 255),
            ("Maghrib", "المغرب", "5:10 م", 370), ("Isha", "العشاء", "6:40 م", 460)]
        var entry = PrayerEntry(date: now, nextName: "الظهر", nextTime: "12:00 م",
                                nextDate: now.addingTimeInterval(3600),
                                times: sample.map {
                                    PrayerTime(key: $0.0, name: $0.1, time: $0.2,
                                               date: now.addingTimeInterval(TimeInterval($0.3 * 60))) })
        snapshot(into: &entry)
        return entry
    }

    /// Real entry with no invented times, for network failure with no
    /// cache. The sample placeholder is only for the widget gallery;
    /// it used to be served as if real whenever the fetch failed.
    func unavailableEntry() -> PrayerEntry {
        var entry = PrayerEntry(
            date: Date(), nextName: "غير متاحة", nextTime: "—", nextDate: nil,
            times: prayerOrder.map {
                PrayerTime(key: $0.0, name: $0.1, time: "—", date: nil) })
        snapshot(into: &entry)
        return entry
    }

    func getSnapshot(in context: Context, completion: @escaping (PrayerEntry) -> Void) {
        if context.isPreview { completion(placeholder(in: context)); return }
        fetch { completion($0.first ?? self.unavailableEntry()) }
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<PrayerEntry>) -> Void) {
        fetch { entries in
            if entries.isEmpty {
                // Retry soon instead of pinning fake times for an hour.
                completion(Timeline(entries: [self.unavailableEntry()],
                                    policy: .after(Date().addingTimeInterval(900))))
                return
            }
            // Reload just after the next prayer (as before) and never
            // later than just after midnight, so the new day's times
            // replace yesterday's even when the next prayer is
            // tomorrow's Fajr. The entries themselves already cross
            // midnight with tomorrow's real times, so a deferred
            // reload still shows the right day and Fajr.
            let now = Date()
            let calendar = PrayerContext.current.calendar
            let midnight = calendar.date(
                byAdding: .day, value: 1,
                to: calendar.startOfDay(for: now))
                ?? now.addingTimeInterval(3600)
            let afterPrayer = (entries.first?.nextDate
                               ?? now.addingTimeInterval(3600))
                .addingTimeInterval(60)
            completion(Timeline(entries: entries,
                                policy: .after(min(afterPrayer,
                                                   midnight.addingTimeInterval(60)))))
        }
    }

    func fetch(completion: @escaping ([PrayerEntry]) -> Void) {
        let group = DispatchGroup()
        let lock = NSLock()
        var todayTimes: [PrayerTime] = []
        var tomorrowTimes: [PrayerTime] = []
        var artworkFile: URL? = nil
        var artworkData: Data? = nil

        // Today AND tomorrow, through the scheduler's own fetch on
        // the one PrayerContext the app/notifications use (same
        // place, zone, method, school, same cache), never invented
        // sample times. Since 1.2.6 `current` is never nil: with
        // no working App Group it resolves via dual defaults /
        // pasteboard sync / saved loc-* / the Rafha default, and
        // this timeline fetches the times from the network itself.
        // Tomorrow is what makes the midnight entry and tomorrow's
        // Fajr real instead of today + 24h.
        let now = Date()
        _ = SakinaPasteboardSync.read(force: true)
        let context = PrayerContext.current
        let calendar = context.calendar
        let tomorrow = calendar.date(
            byAdding: .day, value: 1,
            to: calendar.startOfDay(for: now)) ?? now
        func fetchDay(_ day: Date, into slot: @escaping ([PrayerTime]) -> Void) {
            group.enter()
            PrayerScheduler.fetchTimings(date: day, context: context) { t in
                defer { group.leave() }
                guard let t else { return }
                let mapped = prayerOrder.map { key, arabic -> PrayerTime in
                    let raw = String((t[key] ?? "").split(separator: " ").first ?? "")
                    return PrayerTime(key: key, name: arabic,
                                      time: SakinaNotify.fmt12(raw),
                                      date: context.prayerTime(raw, day: day))
                }
                // A partial/garbled payload is a failure, not a schedule.
                if mapped.allSatisfy({ $0.date != nil }) {
                    lock.lock(); slot(mapped); lock.unlock()
                }
            }
        }
        fetchDay(now) { todayTimes = $0 }
        fetchDay(tomorrow) { tomorrowTimes = $0 }

        if let art = SakinaState.current?.artwork, art.count <= 2048,
           let artURL = URL(string: art), artURL.scheme == "https" {
            if let cached = Self.cachedArtworkFile(for: art) {
                // Same cover as last timeline: no network, no decode.
                artworkFile = cached
            } else {
                group.enter()
                var artRequest = URLRequest(url: artURL)
                artRequest.timeoutInterval = 15
                URLSession.shared.dataTask(with: artRequest) { data, response, _ in
                    defer { group.leave() }
                    guard (response as? HTTPURLResponse)?.statusCode == 200,
                          let data, data.count < 2_000_000,
                          let small = Self.downsampledJPEG(data)
                    else { return }
                    lock.lock()
                    if let file = Self.storeArtwork(small, for: art) {
                        artworkFile = file
                    } else {
                        artworkData = small
                    }
                    lock.unlock()
                }.resume()
            }
        }

        group.notify(queue: .main) {
            guard PrayerContext.current == context,
                  !todayTimes.isEmpty else { completion([]); return }
            var entries = Self.entries(today: todayTimes,
                                       tomorrow: tomorrowTimes,
                                       now: Date(), calendar: calendar)
            for i in entries.indices {
                snapshot(into: &entries[i])
                entries[i].artworkFileURL = artworkFile
                entries[i].artworkData = artworkData
            }
            completion(entries)
        }
    }

    // MARK: Cover art (downsampled, file-referenced)

    /// Deterministic file name per artwork URL (FNV-1a), so a repeat
    /// timeline reuses the stored cover instead of refetching.
    static func artworkFileName(for art: String) -> String {
        var hash: UInt64 = 0xcbf29ce484222325
        for byte in art.utf8 {
            hash ^= UInt64(byte)
            hash &*= 0x100000001b3
        }
        return "widget-artwork-\(String(hash, radix: 16)).jpg"
    }
    static func artworkContainer() -> URL? {
        // Same validated shared group as every other reader/writer;
        // no shared container means no artwork file, never a guess.
        guard let group = SakinaShared.sharedAppGroup else { return nil }
        return FileManager.default.containerURL(
            forSecurityApplicationGroupIdentifier: group)
    }
    static func cachedArtworkFile(for art: String) -> URL? {
        guard let dir = artworkContainer() else { return nil }
        let file = dir.appendingPathComponent(artworkFileName(for: art))
        return FileManager.default.fileExists(atPath: file.path)
            ? file : nil
    }
    /// Write the downsampled cover into the App Group and prune
    /// covers from earlier tracks, so the container holds one file.
    static func storeArtwork(_ jpeg: Data, for art: String) -> URL? {
        guard let dir = artworkContainer() else { return nil }
        let file = dir.appendingPathComponent(artworkFileName(for: art))
        do {
            try jpeg.write(to: file, options: [.atomic])
        } catch { return nil }
        if let names = try? FileManager.default
            .contentsOfDirectory(atPath: dir.path) {
            for name in names where name.hasPrefix("widget-artwork-")
                && name != file.lastPathComponent {
                try? FileManager.default.removeItem(
                    at: dir.appendingPathComponent(name))
            }
        }
        return file
    }
    /// Thumbnail-decode at ~300px via ImageIO: the full-resolution
    /// image is never materialized in the extension, whatever the
    /// source dimensions. Returns a small JPEG.
    static func downsampledJPEG(_ data: Data) -> Data? {
        guard let source = CGImageSourceCreateWithData(
                data as CFData, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: 300,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
        ]
        guard let thumb = CGImageSourceCreateThumbnailAtIndex(
                source, 0, options as CFDictionary) else { return nil }
        let out = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(
                out, UTType.jpeg.identifier as CFString, 1, nil)
        else { return nil }
        CGImageDestinationAddImage(dest, thumb, [
            kCGImageDestinationLossyCompressionQuality: 0.8,
        ] as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return out as Data
    }

    // 12-hour display: SakinaNotify.fmt12 (Shared) is the one copy.

    /// Entries for now, each remaining prayer today, midnight itself
    /// (tomorrow's list takes over), and tomorrow's prayers — so after
    /// Isha the next prayer is tomorrow's real Fajr, and at midnight
    /// the times list rolls to the new day even if the system defers
    /// the reload. The last entry is tomorrow's Maghrib + 1s (next:
    /// Isha); nothing is invented for the day after.
    static func entries(today: [PrayerTime], tomorrow: [PrayerTime],
                        now: Date, calendar: Calendar) -> [PrayerEntry] {
        let midnight = calendar.date(
            byAdding: .day, value: 1,
            to: calendar.startOfDay(for: now)) ?? now
        let prayers = (today + tomorrow).filter { $0.key != "Sunrise" }
        func entry(at moment: Date) -> PrayerEntry {
            // The list shown is the list of the day the moment is in
            // (the context's civil day, not the device's).
            let dayTimes = moment >= midnight
                ? (tomorrow.isEmpty ? prayerOrder.map {
                    PrayerTime(key: $0.0, name: $0.1, time: "—", date: nil)
                } : tomorrow) : today
            if let next = prayers.first(where: { ($0.date ?? .distantPast) > moment }) {
                return PrayerEntry(date: moment, nextName: next.name, nextTime: next.time,
                                   nextDate: next.date, times: dayTimes)
            }
            // Nothing fetched beyond this point: unavailable, never
            // an approximated Fajr.
            return PrayerEntry(date: moment, nextName: "غير متاحة",
                               nextTime: "—", nextDate: nil,
                               times: dayTimes)
        }
        var moments: [Date] = [now]
        for p in prayers {
            if let d = p.date, d > now { moments.append(d.addingTimeInterval(1)) }
        }
        moments.append(midnight)
        // Drop the entry after tomorrow's Isha (its next prayer is a
        // day we have not fetched) and keep chronological order.
        let lastUseful = tomorrow.last { $0.key == "Isha" }?.date
        moments = moments.filter { $0 <= (lastUseful ?? .distantFuture) }
        return Array(Set(moments)).sorted().map(entry(at:))
    }
}

// MARK: - Sakina identity

// Sakina black-and-white theme (owner's pick for the cable update so the
// change is visible): black dominant with a charcoal gradient, white text.
// These are theme colours only, not a filter — artwork images below are
// rendered untouched and stay coloured.
private let themeCharcoal = Color(white: 0.14)
private let themeBlack = Color.black
private let themeAccent = Color.white
private let themeText = Color.white

private struct SakinaBackground: View {
    var body: some View {
        ZStack {
            LinearGradient(colors: [themeCharcoal, themeBlack],
                           startPoint: .topTrailing, endPoint: .bottomLeading)
            Circle().fill(themeAccent.opacity(0.16)).frame(width: 180, height: 180)
                .blur(radius: 42).offset(x: -90, y: -80)
            Circle().fill(themeText.opacity(0.07)).frame(width: 150, height: 150)
                .blur(radius: 36).offset(x: 110, y: 90)
        }
    }
}

/// iOS 17+ requires every widget view to adopt the containerBackground API,
/// otherwise the system replaces the widget with a black
/// "Please adopt containerBackground API" placeholder (seen on device for
/// all seven widgets). Home-screen families get Sakina's black-and-white identity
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
            Image(systemName: "moon.stars.fill").font(.caption2).foregroundColor(themeAccent)
            Text("سكينة").font(.caption).bold().foregroundColor(themeText.opacity(0.9))
        }
    }
}

// MARK: - Player pieces (Anghami/Quranify style)

private struct CoverArt: View {
    let entry: PrayerEntry
    var size: CGFloat = 72
    var body: some View {
        Group {
            if let file = entry.artworkFileURL,
               let img = UIImage(contentsOfFile: file.path) {
                // ~300px file: decode is small and bounded.
                Image(uiImage: img).resizable().scaledToFill()
            } else if let data = entry.artworkData,
                      let img = UIImage(data: data) {
                Image(uiImage: img).resizable().scaledToFill()
            } else {
                // Generated Sakina cover when no artwork is known yet.
                ZStack {
                    LinearGradient(colors: [themeCharcoal, themeBlack],
                                   startPoint: .topTrailing, endPoint: .bottomLeading)
                    VStack(spacing: 2) {
                        Image(systemName: "moon.stars.fill")
                            .font(.system(size: size * 0.34)).foregroundColor(themeText)
                        if size >= 64 {
                            Text("سكينة")
                                .font(.system(size: size * 0.2, weight: .bold, design: .serif))
                                .foregroundColor(themeText)
                        }
                    }
                }
            }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: size * 0.18, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: size * 0.18, style: .continuous)
            .stroke(themeText.opacity(0.18), lineWidth: 1))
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
            Text(entry.reciter).font(.caption).foregroundColor(themeAccent)
                .lineLimit(1).minimumScaleFactor(0.8)
        }
    }
}

private func clock(_ seconds: Double) -> String {
    // Int(NaN) / Int(infinity) crashes: sanitize before converting.
    let s = Int(SakinaState.cleanSeconds(seconds))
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
                    .progressViewStyle(.linear).tint(themeAccent)
                if showTimes {
                    HStack {
                        Text(start, style: .timer)
                        Spacer()
                        Text(timerInterval: entry.date...end, countsDown: true)
                    }
                    .font(.caption2).monospacedDigit().foregroundColor(themeText.opacity(0.75))
                }
            } else {
                GeometryReader { geo in
                    ZStack(alignment: .leading) {
                        Capsule().fill(themeText.opacity(0.22))
                        Capsule().fill(themeAccent)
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
                    .font(.caption2).monospacedDigit().foregroundColor(themeText.opacity(0.75))
                }
            }
        }
    }
    private var fraction: CGFloat {
        guard entry.duration.isFinite, entry.duration > 0,
              entry.position.isFinite else { return 0 }
        return CGFloat(min(1, max(0, entry.position / entry.duration)))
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
                .foregroundColor(prominent ? themeBlack : (active ? themeAccent : themeText))
                .frame(width: diameter, height: diameter)
                .background(prominent ? themeText : themeText.opacity(0.13))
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
                .font(.caption).foregroundColor(themeAccent)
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
                                                 ? themeAccent : themeText.opacity(0.35))
                                .frame(width: 26, height: 22)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .font(compact ? .caption : .callout)
                .fontWeight(isNext ? .bold : .regular)
                .foregroundColor(isNext ? themeAccent : themeText)
                .padding(.horizontal, 8).padding(.vertical, compact ? 2 : 3)
                .background(isNext ? themeText.opacity(0.13) : Color.clear)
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
                .foregroundColor(entry.salawatInterval > 0 ? themeBlack : themeText)
                .padding(.horizontal, 9).padding(.vertical, 6)
                .background(entry.salawatInterval > 0 ? themeAccent : themeText.opacity(0.13))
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
            .foregroundColor(on ? themeBlack : themeText.opacity(0.6))
            .padding(.horizontal, 9).padding(.vertical, 6)
            .background(on ? themeText : themeText.opacity(0.13))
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
                            .foregroundColor(themeText.opacity(0.8))
                        Text(entry.nextName)
                            .font(.system(size: 34, weight: .bold, design: .serif))
                            .foregroundColor(.white)
                        HStack(spacing: 6) {
                            Text(entry.nextTime).font(.title3).bold()
                                .foregroundColor(themeAccent).monospacedDigit()
                            HStack(spacing: 3) {
                                Text("متبقي"); CountdownText(entry: entry)
                            }
                            .font(.caption2).bold().foregroundColor(themeBlack)
                            .padding(.horizontal, 7).padding(.vertical, 3)
                            .background(themeAccent).clipShape(Capsule())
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
                            Image(systemName: "bell.fill").foregroundColor(themeAccent)
                            Spacer(); BrandMark()
                        }
                        Spacer()
                        Text(entry.nextName)
                            .font(.system(size: 34, weight: .bold, design: .serif))
                            .foregroundColor(.white)
                        Text(entry.nextTime).font(.title3).bold()
                            .foregroundColor(themeAccent).monospacedDigit()
                        HStack(spacing: 3) { Text("متبقي"); CountdownText(entry: entry) }
                            .font(.caption).foregroundColor(themeText)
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
                            .foregroundColor(themeBlack)
                            .padding(.horizontal, 12).padding(.vertical, 9)
                            .background(themeText)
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
                            Image(systemName: "waveform").foregroundColor(themeAccent)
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
                                }.font(.caption2).foregroundColor(themeAccent)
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
        TodayTasksWidget()
        PrayerAdhanWidget()
        MediaPlayerWidget()
        CombinedWidget()
        NextPrayerWidget()
        AllTimesWidget()
        ResumeWidget()
    }
}

// MARK: - 7) مهام اليوم (interactive checks, no need to open Sakina)

struct TodayTasksEntry: TimelineEntry {
    let date: Date
    let done: Set<String>
    let salawat: Int
    var doneCount: Int { done.count }
}

struct TodayTasksProvider: TimelineProvider {
    private func entry(at date: Date) -> TodayTasksEntry {
        // Read the pasteboard sync channel in the timeline (1.2.6)
        // and merge by updatedAt inside load(for:): checks made in
        // the app reach this widget even with no working App
        // Group, and load(for:) returns a fresh day for tomorrow,
        // so the midnight entry resets the checks by itself.
        _ = SakinaPasteboardSync.read(force: true)
        let state = SakinaTodayTasks.load(for: date)
        return TodayTasksEntry(date: date, done: Set(state.done),
                               salawat: state.salawat)
    }
    func placeholder(in context: Context) -> TodayTasksEntry { entry(at: Date()) }
    func getSnapshot(in context: Context,
                     completion: @escaping (TodayTasksEntry) -> Void) {
        completion(entry(at: Date()))
    }
    func getTimeline(in context: Context,
                     completion: @escaping (Timeline<TodayTasksEntry>) -> Void) {
        let now = Date()
        let midnight = Calendar.current.date(
            byAdding: .day, value: 1,
            to: Calendar.current.startOfDay(for: now))
            ?? now.addingTimeInterval(3600)
        // The midnight entry is a fresh day by itself (load(for:)
        // returns empty checks for tomorrow), and the one after it
        // keeps the rollover working even if the system defers the
        // reload past a whole day. Reload is still asked for just
        // after midnight.
        let nextMidnight = Calendar.current.date(
            byAdding: .day, value: 1, to: midnight)
            ?? midnight.addingTimeInterval(86400)
        completion(Timeline(entries: [entry(at: now), entry(at: midnight),
                                      entry(at: nextMidnight)],
                            policy: .after(midnight.addingTimeInterval(60))))
    }
}

/// Short forms for the medium widget's narrow cells only. Every word
/// of the full label is kept (the ﷺ ligature is the only drop, and
/// the accessibility label always carries the full name), so nothing
/// is cut mid-word: each label wraps to two lines instead.
private let taskShortLabels: [String: String] = [
    "fajr": "الفجر", "dhuhr": "الظهر", "asr": "العصر",
    "maghrib": "المغرب", "isha": "العشاء",
    "morning": "أذكار الصباح", "evening": "أذكار المساء",
    "listen": "هدف الاستماع", "mushaf": "ورد المصحف",
    "salawat": "الصلاة على النبي",
]

private struct TaskCheckButton: View {
    enum Mode { case cell, row, compactRow }
    let entry: TodayTasksEntry
    let key: String
    var mode: Mode = .row
    private var done: Bool { entry.done.contains(key) }
    private var fullLabel: String { SakinaTodayTasks.labels[key] ?? key }
    private var checkIcon: some View {
        Image(systemName: done ? "checkmark.circle.fill" : "circle")
            .foregroundColor(done ? themeAccent : themeText.opacity(0.55))
    }
    private var salawatCount: some View {
        Text("\(min(entry.salawat, 100))/100")
            .font(.system(size: 9, weight: .semibold)).monospacedDigit()
            .foregroundColor(themeAccent).lineLimit(1)
    }
    var body: some View {
        // NOTE: the toggle intent (Shared) flips the state, calls
        // PrayerScheduler.scheduleAll() and reloads timelines, but
        // scheduleAll() is fire-and-forget — Shared exposes no
        // completion/async variant to await, so the intent cannot
        // wait for rescheduling to finish from this file. Adding
        // scheduleAll(completion:) in Shared is the missing piece.
        Button(intent: SakinaToggleTodayTaskIntent(task: key)) {
            Group {
                switch mode {
                case .cell:
                    // Medium: 5 across, so each cell is ~60pt wide.
                    // Icon (+ salawat count) on its own line, label
                    // below on up to two centred lines at a fixed
                    // size — Dynamic Type cannot push it out of the
                    // widget, and no Arabic label is truncated.
                    VStack(spacing: 2) {
                        HStack(spacing: 3) {
                            checkIcon.font(.system(size: 15))
                            if key == "salawat" { salawatCount }
                        }
                        Text(taskShortLabels[key] ?? fullLabel)
                            .font(.system(size: 11, weight: .semibold))
                            .lineLimit(2).minimumScaleFactor(0.8)
                            .multilineTextAlignment(.center)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .frame(maxWidth: .infinity, minHeight: 42)
                    .padding(.horizontal, 2).padding(.vertical, 2)
                case .row:
                    // Large: two columns, full label on one line with
                    // room to spare; salawat count under it.
                    HStack(spacing: 7) {
                        checkIcon.font(.title3)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(fullLabel)
                                .font(.system(size: 15, weight: .semibold))
                                .lineLimit(1).minimumScaleFactor(0.85)
                            if key == "salawat" {
                                Text("\(min(entry.salawat, 100)) / 100")
                                    .font(.caption2).monospacedDigit()
                                    .foregroundColor(themeAccent)
                            }
                        }
                        Spacer(minLength: 0)
                    }
                    .frame(maxWidth: .infinity, minHeight: 38)
                    .padding(.horizontal, 10).padding(.vertical, 3)
                case .compactRow:
                    HStack(spacing: 6) {
                        checkIcon.font(.callout)
                        Text(fullLabel)
                            .font(.caption2).bold()
                            .lineLimit(1).minimumScaleFactor(0.75)
                        if key == "salawat" { salawatCount }
                        Spacer(minLength: 0)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.horizontal, 7).padding(.vertical, 6)
                }
            }
            .foregroundColor(done ? themeText.opacity(0.55) : themeText)
            .background(done ? themeText.opacity(0.08) : themeText.opacity(0.14))
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(fullLabel) \(done ? "اتعملت" : "لسه")")
    }
}

struct TodayTasksView: View {
    @Environment(\.widgetFamily) var family
    var entry: TodayTasksEntry
    private var header: some View {
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                Text("مهام اليوم").font(.headline).foregroundColor(.white)
                    .lineLimit(1).minimumScaleFactor(0.85)
                Text("\(entry.doneCount) من ١٠\(entry.doneCount == 10 ? " · أحسنت" : "")")
                    .font(.caption).foregroundColor(themeAccent)
                    .lineLimit(1).minimumScaleFactor(0.85)
            }
            Spacer(minLength: 4)
            BrandMark()
        }
    }
    /// One-line header for the medium widget, whose height has to
    /// hold all ten tasks: title, count and brand share one row.
    private var compactHeader: some View {
        HStack(spacing: 6) {
            Text("مهام اليوم")
                .font(.system(size: 15, weight: .bold)).foregroundColor(.white)
            Text("\(entry.doneCount) من ١٠\(entry.doneCount == 10 ? " · أحسنت" : "")")
                .font(.system(size: 12, weight: .semibold)).foregroundColor(themeAccent)
            Spacer(minLength: 4)
            BrandMark()
        }
        .lineLimit(1).minimumScaleFactor(0.85)
    }
    private var progress: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule().fill(themeText.opacity(0.22))
                Capsule().fill(themeAccent)
                    .frame(width: geo.size.width * CGFloat(entry.doneCount) / 10)
            }
        }
        .frame(height: 5)
    }
    var body: some View {
        Group {
            switch family {
            case .accessoryRectangular:
                VStack(alignment: .leading, spacing: 2) {
                    Text("سكينة · مهام اليوم \(entry.doneCount)/١٠")
                        .font(.caption2)
                    ForEach(Array(SakinaTodayTasks.allKeys
                        .filter { !entry.done.contains($0) }.prefix(3)), id: \.self) { key in
                        Button(intent: SakinaToggleTodayTaskIntent(task: key)) {
                            HStack(spacing: 4) {
                                Image(systemName: "circle")
                                Text(SakinaTodayTasks.labels[key] ?? key)
                                    .lineLimit(1).minimumScaleFactor(0.8)
                            }.font(.caption)
                        }
                        .buttonStyle(.plain)
                    }
                    if entry.doneCount == 10 {
                        Text("أحسنت، خلصت مهام اليوم ✓").font(.caption).bold()
                    }
                }
                .widgetAccentable()
            case .systemSmall:
                ZStack {
                    SakinaBackground()
                    VStack(alignment: .leading, spacing: 7) {
                        header
                        progress
                        ForEach(Array(SakinaTodayTasks.allKeys
                            .filter { !entry.done.contains($0) }.prefix(3)), id: \.self) { key in
                            TaskCheckButton(entry: entry, key: key, mode: .compactRow)
                        }
                        if entry.doneCount == 10 {
                            Text("أحسنت، خلصت مهام اليوم ✓")
                                .font(.caption).bold().foregroundColor(themeAccent)
                                .lineLimit(1).minimumScaleFactor(0.85)
                        }
                        Spacer(minLength: 0)
                    }
                    .padding(13)
                }
            case .systemMedium:
                // All ten, 5×2 cells. Budget at 338×158 with padding
                // 10 (138 usable): header ~18 + progress 5 + rows
                // ~36/~47 + gaps 16 ≈ 122 — fits without clipping
                // the second row, and each ~59pt cell wraps its
                // label to two lines.
                ZStack {
                    SakinaBackground()
                    VStack(alignment: .leading, spacing: 4) {
                        compactHeader
                        progress
                        HStack(spacing: 6) {
                            ForEach(["fajr", "dhuhr", "asr", "maghrib", "isha"], id: \.self) { key in
                                TaskCheckButton(entry: entry, key: key, mode: .cell)
                            }
                        }
                        HStack(spacing: 6) {
                            ForEach(["morning", "evening", "listen", "mushaf", "salawat"], id: \.self) { key in
                                TaskCheckButton(entry: entry, key: key, mode: .cell)
                            }
                        }
                        Spacer(minLength: 0)
                    }
                    .padding(10)
                }
            default: // large: every task, one tap each, two columns
                // Ten full-width rows overflowed the large widget;
                // 2 columns × 5 rows of ~44pt + header/progress/gaps
                // ≈ 305 of 326 usable at 338×354, with the full
                // Arabic label on one line in each ~151pt cell.
                ZStack {
                    SakinaBackground()
                    VStack(alignment: .leading, spacing: 6) {
                        header
                        progress
                        ForEach(0..<5, id: \.self) { row in
                            HStack(spacing: 8) {
                                TaskCheckButton(
                                    entry: entry,
                                    key: SakinaTodayTasks.allKeys[row], mode: .row)
                                TaskCheckButton(
                                    entry: entry,
                                    key: SakinaTodayTasks.allKeys[row + 5], mode: .row)
                            }
                        }
                        Spacer(minLength: 0)
                    }
                    .padding(14)
                }
            }
        }
        .environment(\.layoutDirection, .rightToLeft)
        .sakinaContainerBackground(family: family)
    }
}

struct TodayTasksWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "SakinaTodayTasksWidget",
                            provider: TodayTasksProvider()) {
            TodayTasksView(entry: $0)
        }
        .configurationDisplayName("مهام اليوم")
        .description("علّم على الصلوات والأذكار ووردك من الودجت على طول، من غير ما تفتح سكينة")
        .supportedFamilies([.systemSmall, .systemMedium, .systemLarge,
                            .accessoryRectangular])
        .contentMarginsDisabled()
    }
}

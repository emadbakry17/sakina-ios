import SwiftUI
import CoreLocation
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
    // Widget action waiting to run in the page: resume / playpause / next /
    // prev / shuffle / repeat / prayer / adhan (sakina://<action>).
    @State private var pendingAction: String?
    @State private var showNotifySettings = false
    var body: some View {
        WebView(url: URL(string: "https://alsakina.neocities.org/prototype")!,
                pendingAction: $pendingAction)
            .ignoresSafeArea()
            .onAppear { PrayerScheduler.scheduleAll(); WidgetCenter.shared.reloadAllTimelines() }
            .onOpenURL { url in
                // Adhan settings are native (per-prayer + adhkar toggles);
                // every other widget tap runs in the page, preserving the
                // silent-open rule (the tap is the explicit press).
                if url.host == "adhan" { showNotifySettings = true }
                else if let host = url.host { pendingAction = host }
            }
            .sheet(isPresented: $showNotifySettings) { NotifySettingsView() }
    }
}

struct WebView: UIViewRepresentable {
    let url: URL
    @Binding var pendingAction: String?
    func makeCoordinator() -> Coordinator { Coordinator(self) }
    func makeUIView(context: Context) -> WKWebView {
        let cfg = WKWebViewConfiguration()
        cfg.allowsInlineMediaPlayback = true
        cfg.userContentController.add(context.coordinator, name: "sakinaNative")
        cfg.userContentController.addUserScript(WKUserScript(
            source: Coordinator.bridgeJS, injectionTime: .atDocumentEnd,
            forMainFrameOnly: true))
        cfg.mediaTypesRequiringUserActionForPlayback = []
        let wv = WKWebView(frame: .zero, configuration: cfg)
        wv.allowsBackForwardNavigationGestures = true
        wv.navigationDelegate = context.coordinator
        context.coordinator.webView = wv
        wv.load(URLRequest(url: url))
        return wv
    }
    func updateUIView(_ uiView: WKWebView, context: Context) {
        if pendingAction != nil { context.coordinator.performWhenReady() }
    }

    final class Coordinator: NSObject, WKNavigationDelegate, WKScriptMessageHandler,
                             CLLocationManagerDelegate {
        // Bridge: mirror the page player's current track/position into the
        // shared App Group so widget AudioPlaybackIntents can play/pause/next
        // natively WITHOUT opening the app.
        static let bridgeJS = """
        (function(){if(window.__sakinaBridge)return;window.__sakinaBridge=1;
        // Native location: replace the web geolocation API inside the app
        // so tapping «موقعي الحالي» shows the real iOS When-In-Use prompt
        // (Allow Once / While Using / Don't Allow) instead of the page
        // searching forever. Native replies via __sakinaLocationResult /
        // __sakinaLocationError; the page code is unchanged.
        var locCallbacks=[];
        window.__sakinaLocationResult=function(lat,lng,acc){
          var cbs=locCallbacks;locCallbacks=[];
          var pos={coords:{latitude:lat,longitude:lng,accuracy:acc||0,
            altitude:null,altitudeAccuracy:null,heading:null,speed:null},
            timestamp:Date.now()};
          cbs.forEach(function(c){try{if(c.ok)c.ok(pos);}catch(e){}});
          try{document.dispatchEvent(new CustomEvent('sakina-location',
            {detail:pos.coords}));}catch(e){}};
        window.__sakinaLocationError=function(code,msg){
          var cbs=locCallbacks;locCallbacks=[];
          var err={code:code,message:msg||'',PERMISSION_DENIED:1,
            POSITION_UNAVAILABLE:2,TIMEOUT:3};
          cbs.forEach(function(c){try{if(c.err)c.err(err);}catch(e){}});};
        function requestNativeLocation(ok,err){
          locCallbacks.push({ok:ok,err:err});
          try{window.webkit.messageHandlers.sakinaNative
            .postMessage({type:'requestLocation'});}
          catch(e){window.__sakinaLocationError(2,'الموقع مش متاح');}}
        window.__sakinaRequestLocation=function(){
          requestNativeLocation(null,null);};
        try{Object.defineProperty(navigator,'geolocation',{configurable:true,
          value:{getCurrentPosition:function(ok,err){
                   requestNativeLocation(ok,err);},
                 watchPosition:function(ok,err){
                   requestNativeLocation(ok,err);return 1;},
                 clearWatch:function(){}}});}catch(e){}
        function send(){try{var a=document.getElementById('audio');if(!a)return;
        var src=a.currentSrc||a.src;if(!src)return;
        var m=navigator.mediaSession&&navigator.mediaSession.metadata;
        window.webkit.messageHandlers.sakinaNative.postMessage({
          url:src,title:(m&&m.title)||document.title||'سكينة',
          reciter:(m&&m.artist)||'',position:a.currentTime||0,
          duration:isFinite(a.duration)?a.duration:0,
          artwork:(m&&m.artwork&&m.artwork.length)?m.artwork[m.artwork.length-1].src:'',
          playing:!a.paused&&!a.ended});}catch(e){}}
        setInterval(send,4000);
        document.addEventListener('play',send,true);
        document.addEventListener('pause',send,true);})();
        """
        func userContentController(_ c: WKUserContentController,
                                   didReceive message: WKScriptMessage) {
            guard let b = message.body as? [String: Any] else { return }
            if (b["type"] as? String) == "requestLocation" {
                requestNativeLocation(); return
            }
            guard let url = b["url"] as? String, !url.isEmpty else { return }
            let artwork = b["artwork"] as? String
            let track = SakinaTrack(title: b["title"] as? String ?? "سكينة",
                                    reciter: b["reciter"] as? String ?? "", url: url,
                                    artwork: (artwork?.isEmpty == false) ? artwork : nil)
            let playing = b["playing"] as? Bool ?? false
            let changed = track.title != lastTitle || playing != lastPlaying
            lastTitle = track.title; lastPlaying = playing
            SakinaState.save(track: track, queue: nil,
                             position: b["position"] as? Double ?? 0,
                             playing: playing,
                             duration: b["duration"] as? Double ?? 0)
            if changed { WidgetCenter.shared.reloadAllTimelines() }
        }
        var parent: WebView
        weak var webView: WKWebView?
        private var pageLoaded = false
        private var lastTitle = ""
        private var lastPlaying = false
        private var attempts = 0
        private let locationManager = CLLocationManager()
        private var locationPending = false
        init(_ parent: WebView) {
            self.parent = parent
            super.init()
            locationManager.delegate = self
            // City-level accuracy is plenty for prayer times and is
            // kinder to the battery than best-accuracy GPS.
            locationManager.desiredAccuracy = kCLLocationAccuracyHundredMeters
        }

        // MARK: Native location (When In Use only, on explicit tap)
        func requestNativeLocation() {
            switch locationManager.authorizationStatus {
            case .notDetermined:
                // Shows the system prompt: Allow Once / While Using App /
                // Don't Allow, with the Arabic usage description.
                locationPending = true
                locationManager.requestWhenInUseAuthorization()
            case .authorizedWhenInUse, .authorizedAlways:
                locationPending = true
                locationManager.requestLocation()
            case .denied, .restricted:
                sendLocationError(code: 1, message:
                    "الموقع مقفول لسكينة من إعدادات الآيفون، فعّله من الخصوصية والأمان ← خدمات الموقع، أو اختر مدينة يدويًا")
            @unknown default:
                sendLocationError(code: 2, message: "الموقع مش متاح دلوقتي")
            }
        }
        func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
            guard locationPending else { return }
            switch manager.authorizationStatus {
            case .authorizedWhenInUse, .authorizedAlways:
                manager.requestLocation()
            case .denied, .restricted:
                locationPending = false
                sendLocationError(code: 1, message:
                    "ما قدرتش أحدد موقعك من غير إذن، اختر مدينة يدويًا")
            default: break
            }
        }
        func locationManager(_ manager: CLLocationManager,
                             didUpdateLocations locations: [CLLocation]) {
            guard let loc = locations.last else { return }
            locationPending = false
            let lat = loc.coordinate.latitude, lng = loc.coordinate.longitude
            SakinaLocation.save(latitude: lat, longitude: lng)
            // Adhan schedule + widgets now follow the user's real city.
            PrayerScheduler.scheduleAll()
            WidgetCenter.shared.reloadAllTimelines()
            let acc = max(loc.horizontalAccuracy, 0)
            webView?.evaluateJavaScript(
                "window.__sakinaLocationResult && " +
                "window.__sakinaLocationResult(\(lat), \(lng), \(acc))",
                completionHandler: nil)
        }
        func locationManager(_ manager: CLLocationManager,
                             didFailWithError error: Error) {
            guard locationPending else { return }
            locationPending = false
            if let clError = error as? CLError, clError.code == .denied {
                sendLocationError(code: 1, message:
                    "ما قدرتش أحدد موقعك من غير إذن، اختر مدينة يدويًا")
            } else {
                sendLocationError(code: 2, message:
                    "ما قدرتش أحدد موقعك، اختر مدينة يدويًا")
            }
        }
        private func sendLocationError(code: Int, message: String) {
            let escaped = message
                .replacingOccurrences(of: "\\", with: "\\\\")
                .replacingOccurrences(of: "'", with: "\\'")
            webView?.evaluateJavaScript(
                "window.__sakinaLocationError && " +
                "window.__sakinaLocationError(\(code), '\(escaped)')",
                completionHandler: nil)
        }
        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            pageLoaded = true
            if parent.pendingAction != nil { performWhenReady() }
        }
        /// Runs the widget action by pressing the site's own controls, so the
        /// widget behaves exactly like the in-page player. If nothing is
        /// loaded yet, play/next/prev fall back to «استكمال آخر تلاوة».
        func performWhenReady() {
            guard pageLoaded, let webView, let action = parent.pendingAction else { return }
            let js = """
            (function(){
              function click(id){var b=document.getElementById(id);
                if(b){b.click();return true;}return false;}
              var a=document.getElementById('audio');
              var loaded=!!(a&&(a.currentSrc||a.src));
              switch('\(action)'){
                case 'resume': return click('sl-resume')||click('p-play');
                case 'playpause':
                  return loaded ? click('p-play') : (click('sl-resume')||click('p-play'));
                case 'next':
                  return loaded ? click('p-next') : (click('sl-resume')||click('p-next'));
                case 'prev':
                  return loaded ? click('p-prev') : (click('sl-resume')||click('p-prev'));
                case 'shuffle': return click('p-shuffle')||click('surah-shuffle-play');
                case 'repeat': return click('p-repeat');
                case 'prayer': case 'adhan': {
                  var nav=document.querySelector('[data-target="proto-prayer-card"]');
                  if(nav){nav.click();return true;}
                  var card=document.getElementById('proto-prayer-card');
                  if(card){card.scrollIntoView({behavior:'smooth'});return true;}
                  return false;
                }
                default: return true;
              }
            })()
            """
            webView.evaluateJavaScript(js) { [weak self] result, _ in
                guard let self else { return }
                if (result as? Bool) == true {
                    DispatchQueue.main.async { self.parent.pendingAction = nil; self.attempts = 0 }
                } else if self.attempts < 10 {
                    // Controls may render late; retry a few times.
                    self.attempts += 1
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
                        if self?.parent.pendingAction != nil { self?.performWhenReady() }
                    }
                } else {
                    DispatchQueue.main.async { self.parent.pendingAction = nil; self.attempts = 0 }
                }
            }
        }
    }
}


// MARK: - Native adhan + adhkar settings (opened from the widget)

struct NotifySettingsView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var master = SakinaNotify.adhanMaster
    @State private var adhan: [String: Bool] = Dictionary(
        uniqueKeysWithValues: SakinaNotify.prayers.map { ($0.0, SakinaNotify.adhanOn($0.0)) })
    @State private var morning = SakinaNotify.adhkarOn("morning")
    @State private var evening = SakinaNotify.adhkarOn("evening")
    @State private var morningTime = NotifySettingsView.date("morning")
    @State private var eveningTime = NotifySettingsView.date("evening")
    @State private var salawat = SakinaNotify.salawatInterval

    private static func date(_ kind: String) -> Date {
        let t = SakinaNotify.adhkarTime(kind)
        return Calendar.current.date(bySettingHour: t.hour, minute: t.minute,
                                     second: 0, of: Date()) ?? Date()
    }
    private func reschedule() {
        PrayerScheduler.scheduleAll()
        WidgetCenter.shared.reloadAllTimelines()
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("بث الأذان") {
                    Toggle("الأذان وقت كل صلاة", isOn: $master)
                        .onChange(of: master) { _, v in
                            SakinaNotify.adhanMaster = v; reschedule()
                        }
                    ForEach(SakinaNotify.prayers, id: \.0) { key, arabic in
                        Toggle("أذان \(arabic)", isOn: Binding(
                            get: { adhan[key] ?? true },
                            set: { adhan[key] = $0; SakinaNotify.setAdhan(key, $0); reschedule() }))
                            .disabled(!master)
                    }
                    Button("تجربة صوت الأذان (بعد ٥ ثواني)") { PrayerScheduler.testAdhan() }
                }
                Section("الصلاة على النبي ﷺ") {
                    Picker("تذكير كل", selection: $salawat) {
                        Text("إيقاف").tag(0)
                        Text("١٥ دقيقة").tag(15)
                        Text("٣٠ دقيقة").tag(30)
                        Text("٤٥ دقيقة").tag(45)
                        Text("ساعة").tag(60)
                        Text("ساعة ونصف").tag(90)
                        Text("ساعتين").tag(120)
                        Text("٣ ساعات").tag(180)
                    }
                    .onChange(of: salawat) { _, v in
                        SakinaNotify.salawatInterval = v; reschedule()
                    }
                    Button("تجربة صوت الصلاة على النبي (بعد ٥ ثواني)") {
                        PrayerScheduler.testSalawat()
                    }
                }
                Section("الأذكار") {
                    Toggle("أذكار الصباح", isOn: $morning)
                        .onChange(of: morning) { _, v in
                            SakinaNotify.setAdhkar("morning", v); reschedule()
                        }
                    if morning {
                        DatePicker("وقت أذكار الصباح", selection: $morningTime,
                                   displayedComponents: .hourAndMinute)
                            .onChange(of: morningTime) { _, v in
                                let c = Calendar.current.dateComponents([.hour, .minute], from: v)
                                SakinaNotify.setAdhkarTime("morning", hour: c.hour ?? 6,
                                                           minute: c.minute ?? 0)
                                reschedule()
                            }
                    }
                    Toggle("أذكار المساء", isOn: $evening)
                        .onChange(of: evening) { _, v in
                            SakinaNotify.setAdhkar("evening", v); reschedule()
                        }
                    if evening {
                        DatePicker("وقت أذكار المساء", selection: $eveningTime,
                                   displayedComponents: .hourAndMinute)
                            .onChange(of: eveningTime) { _, v in
                                let c = Calendar.current.dateComponents([.hour, .minute], from: v)
                                SakinaNotify.setAdhkarTime("evening", hour: c.hour ?? 17,
                                                           minute: c.minute ?? 0)
                                reschedule()
                            }
                    }
                }
            }
            .navigationTitle("الأذان والأذكار")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("تم") { dismiss() }
                }
            }
        }
        .environment(\.layoutDirection, .rightToLeft)
        .tint(Color(red: 0.04, green: 0.35, blue: 0.25))
    }
}

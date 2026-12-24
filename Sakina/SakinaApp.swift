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
        // Keep the launch path minimal: ask/schedule only after the first
        // frame, so nothing here can take the app down before it opens.
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
            UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge]) { granted, _ in
                if granted { PrayerScheduler.scheduleAll() }
            }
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
        WebView(url: URL(string: "https://alsakina.neocities.org/prototype")
                    ?? URL(fileURLWithPath: "/"),
                pendingAction: $pendingAction)
            .ignoresSafeArea()
            // Scheduling happens once, deferred, from AppDelegate —
            // not again here on the appearance path.
            .onAppear { WidgetCenter.shared.reloadAllTimelines() }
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

        // In-app native controls (adhan / adhkar / salawat / location):
        // rendered inside the page's prayer card so Dido controls them
        // from inside the app, persisted natively in the App Group.
        var nativeState=null;
        function postNative(o){try{window.webkit.messageHandlers.sakinaNative.postMessage(o);}catch(e){}}
        window.__sakinaNativeState=function(st){
          nativeState=st;
          try{localStorage.setItem('sakina-native-state',JSON.stringify(st));}catch(e){}
          renderNativeControls(); applySavedLocation(false);
          setTimeout(function(){applySavedLocation(true);},2500);
        };
        function applySavedLocation(again){
          if(!nativeState||!nativeState.location)return;
          var loc=nativeState.location;
          try{document.dispatchEvent(new CustomEvent('sakina-location',
            {detail:{latitude:loc.lat,longitude:loc.lng,accuracy:0}}));}catch(e){}
          var box=document.getElementById('proto-prayer');
          if(!box||box.dataset.nativeLoc===String(loc.lat)+','+String(loc.lng))return;
          box.dataset.nativeLoc=String(loc.lat)+','+String(loc.lng);
          fetch('https://api.aladhan.com/v1/timings?latitude='+loc.lat+
                '&longitude='+loc.lng+'&method=4')
            .then(function(r){return r.json();})
            .then(function(j){
              var t=j&&j.data&&j.data.timings;if(!t)return;
              var names=[['Fajr','الفجر'],['Sunrise','الشروق'],['Dhuhr','الظهر'],
                         ['Asr','العصر'],['Maghrib','المغرب'],['Isha','العشاء']];
              var rows=names.map(function(n){
                return '<tr><td>'+n[1]+'</td><td>'+String(t[n[0]]||'').slice(0,5)+'</td></tr>';
              }).join('');
              box.innerHTML='<div class="proto-small">مواقيت '+
                (loc.city||'موقعك الحالي')+'</div>'+
                '<table class="proto-table">'+rows+'</table>';
            }).catch(function(){});
        }
        function row(label,inner){
          return '<label style="display:flex;align-items:center;justify-content:space-between;gap:.6rem;padding:.45rem 0;border-bottom:1px solid rgba(128,128,128,.18)">'+
            '<span>'+label+'</span>'+inner+'</label>';}
        function toggle(key,on){
          return '<input type="checkbox" data-native="'+key+'" '+(on?'checked':'')+
            ' style="width:1.35rem;height:1.35rem;accent-color:#0b6b4f">';}
        function renderNativeControls(){
          if(!nativeState)return;
          var card=document.getElementById('proto-prayer-card')||
                   document.getElementById('prayer-card')||document.body;
          var el=document.getElementById('sakina-native-controls');
          if(!el){el=document.createElement('div');el.id='sakina-native-controls';
            el.className='proto-card';
            if(card===document.body)document.body.appendChild(el);
            else card.parentNode.insertBefore(el,card.nextSibling);}
          var st=nativeState;
          var prayers=[['Fajr','الفجر'],['Dhuhr','الظهر'],['Asr','العصر'],
                       ['Maghrib','المغرب'],['Isha','العشاء']];
          var html='<h2>الأذان والأذكار</h2>';
          html+=row('بث الأذان وقت كل صلاة',toggle('adhanMaster',st.adhanMaster));
          prayers.forEach(function(pr){
            html+=row('أذان '+pr[1],toggle('adhan-'+pr[0],st.adhan[pr[0]]));});
          html+=row('أذكار الصباح',toggle('adhkar-morning',st.adhkarMorning));
          html+=row('وقت أذكار الصباح','<input type="time" data-native-time="morning" value="'+st.adhkarMorningTime+'">');
          html+=row('أذكار المساء',toggle('adhkar-evening',st.adhkarEvening));
          html+=row('وقت أذكار المساء','<input type="time" data-native-time="evening" value="'+st.adhkarEveningTime+'">');
          var opts=[[0,'إيقاف'],[15,'كل ١٥ دقيقة'],[30,'كل ٣٠ دقيقة'],[45,'كل ٤٥ دقيقة'],
                    [60,'كل ساعة'],[90,'كل ساعة ونصف'],[120,'كل ساعتين'],[180,'كل ٣ ساعات']];
          html+=row('الصلاة على النبي ﷺ','<select data-native-select="salawat">'+
            opts.map(function(o){return '<option value="'+o[0]+'"'+
              (st.salawat===o[0]?' selected':'')+'>'+o[1]+'</option>';}).join('')+'</select>');
          html+='<div style="display:flex;gap:.5rem;flex-wrap:wrap;margin-top:.7rem">'+
            '<button class="proto-chip" data-native-btn="location">📍 '+
              (st.location?('موقعك: '+(st.location.city||'محفوظ')):'تحديد موقعي')+'</button>'+
            '<button class="proto-chip" data-native-btn="testAdhan">تجربة الأذان</button>'+
            '<button class="proto-chip" data-native-btn="testSalawat">تجربة الصلاة على النبي</button></div>'+
            '<p class="proto-small">الإعدادات دي محفوظة في التطبيق ومش بتتغير لما تقفله.</p>';
          el.innerHTML=html;
          el.querySelectorAll('[data-native]').forEach(function(inp){
            inp.addEventListener('change',function(){
              postNative({type:'nativeSetting',key:inp.dataset.native,value:inp.checked});});});
          el.querySelectorAll('[data-native-time]').forEach(function(inp){
            inp.addEventListener('change',function(){
              postNative({type:'nativeSetting',key:'adhkarTime-'+inp.dataset.nativeTime,value:inp.value});});});
          el.querySelectorAll('[data-native-select]').forEach(function(inp){
            inp.addEventListener('change',function(){
              postNative({type:'nativeSetting',key:'salawat',value:parseInt(inp.value,10)});});});
          el.querySelectorAll('[data-native-btn]').forEach(function(btn){
            btn.addEventListener('click',function(){
              if(btn.dataset.nativeBtn==='location')window.__sakinaRequestLocation();
              else postNative({type:btn.dataset.nativeBtn});});});
        }
        // Prayer nav icon same visual size as its neighbours.
        var stl=document.createElement('style');
        stl.textContent='#bottom-nav [data-nav="prayer"] svg,#bottom-nav [data-nav="proto-prayer"] svg{width:26px!important;height:26px!important}';
        document.head.appendChild(stl);
        postNative({type:'getNativeState'});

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
            switch b["type"] as? String {
            case "requestLocation":
                requestNativeLocation(); return
            case "getNativeState":
                pushNativeState(); return
            case "testAdhan":
                PrayerScheduler.testAdhan(); return
            case "testSalawat":
                PrayerScheduler.testSalawat(); return
            case "nativeSetting":
                applyNativeSetting(key: b["key"] as? String ?? "", value: b["value"])
                return
            default: break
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
        // Created lazily on the user's explicit location tap only —
        // CoreLocation is never touched during app startup.
        private var _locationManager: CLLocationManager?
        private var locationManager: CLLocationManager {
            if let m = _locationManager { return m }
            let m = CLLocationManager()
            m.delegate = self
            // City-level accuracy is plenty for prayer times and is
            // kinder to the battery than best-accuracy GPS.
            m.desiredAccuracy = kCLLocationAccuracyHundredMeters
            _locationManager = m
            return m
        }
        private var locationPending = false
        init(_ parent: WebView) {
            self.parent = parent
            super.init()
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
            pushNativeState()
            CLGeocoder().reverseGeocodeLocation(loc) { [weak self] places, _ in
                guard let city = places?.first?.locality else { return }
                SakinaLocation.save(latitude: lat, longitude: lng, city: city)
                self?.pushNativeState()
            }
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

        /// Full persisted native state for the in-page controls card.
        func pushNativeState() {
            var state: [String: Any] = [
                "adhanMaster": SakinaNotify.adhanMaster,
                "adhan": Dictionary(uniqueKeysWithValues:
                    SakinaNotify.prayers.map { ($0.0, SakinaNotify.rawAdhanOn($0.0)) }),
                "adhkarMorning": SakinaNotify.adhkarOn("morning"),
                "adhkarEvening": SakinaNotify.adhkarOn("evening"),
                "adhkarMorningTime": timeString("morning"),
                "adhkarEveningTime": timeString("evening"),
                "salawat": SakinaNotify.salawatInterval,
            ]
            if let c = SakinaLocation.coordinate {
                state["location"] = ["lat": c.latitude, "lng": c.longitude,
                                     "city": SakinaLocation.city ?? ""]
            }
            guard let data = try? JSONSerialization.data(withJSONObject: state),
                  let json = String(data: data, encoding: .utf8) else { return }
            webView?.evaluateJavaScript(
                "window.__sakinaNativeState && window.__sakinaNativeState(\(json))",
                completionHandler: nil)
        }
        private func timeString(_ kind: String) -> String {
            let t = SakinaNotify.adhkarTime(kind)
            return String(format: "%02d:%02d", t.hour, t.minute)
        }
        func applyNativeSetting(key: String, value: Any?) {
            switch key {
            case "adhanMaster":
                SakinaNotify.adhanMaster = value as? Bool ?? true
            case "adhkar-morning":
                SakinaNotify.setAdhkar("morning", value as? Bool ?? true)
            case "adhkar-evening":
                SakinaNotify.setAdhkar("evening", value as? Bool ?? true)
            case "adhkarTime-morning", "adhkarTime-evening":
                let kind = key.hasSuffix("morning") ? "morning" : "evening"
                let parts = (value as? String ?? "").split(separator: ":")
                    .compactMap { Int($0) }
                if parts.count == 2 {
                    SakinaNotify.setAdhkarTime(kind, hour: parts[0], minute: parts[1])
                }
            case "salawat":
                SakinaNotify.salawatInterval =
                    (value as? NSNumber)?.intValue ?? 0
            default:
                if key.hasPrefix("adhan-") {
                    SakinaNotify.setAdhan(String(key.dropFirst(6)),
                                          value as? Bool ?? true)
                }
            }
            PrayerScheduler.scheduleAll()
            WidgetCenter.shared.reloadAllTimelines()
            pushNativeState()
        }
        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            pageLoaded = true
            pushNativeState()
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
        uniqueKeysWithValues: SakinaNotify.prayers.map { ($0.0, SakinaNotify.rawAdhanOn($0.0)) })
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

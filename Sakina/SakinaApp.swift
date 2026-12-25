import SwiftUI
import CoreLocation
import WebKit
import UserNotifications
import WidgetKit
import AVFoundation

@main
struct SakinaApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) var delegate
    var body: some Scene { WindowGroup { ContentView() } }
}

/// Speaks a user-written dhikr in Arabic (foreground / on tap).
/// Honest iOS limit: a closed-app notification cannot run TTS;
/// it shows the text, and tapping it speaks the dhikr here.
final class DhikrSpeaker: NSObject, AVSpeechSynthesizerDelegate, AVAudioPlayerDelegate {
    static let shared = DhikrSpeaker()
    private let synth = AVSpeechSynthesizer()
    private var player: AVAudioPlayer?
    // Audio session as it was before we ducked it, restored when the
    // utterance ends/cancels so recitation playback is not left ducked
    // or re-categorised after a spoken dhikr.
    private var savedSession: (category: AVAudioSession.Category,
                               mode: AVAudioSession.Mode,
                               options: AVAudioSession.CategoryOptions)?
    override init() { super.init(); synth.delegate = self }
    /// «اسمع الذكر» for a ready-made dhikr plays its recorded file.
    func playPreset(_ key: String?) {
        guard let p = SakinaNotify.presetDhikr(key),
              let url = Bundle.main.url(forResource: p.sound, withExtension: nil)
        else { return }
        let session = AVAudioSession.sharedInstance()
        if savedSession == nil {
            savedSession = (session.category, session.mode, session.categoryOptions)
        }
        try? session.setCategory(.playback, mode: .spokenAudio, options: [.duckOthers])
        try? session.setActive(true)
        synth.stopSpeaking(at: .immediate)
        player = try? AVAudioPlayer(contentsOf: url)
        player?.delegate = self
        player?.play()
    }
    func speak(_ text: String) {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return }
        let session = AVAudioSession.sharedInstance()
        if savedSession == nil {
            savedSession = (session.category, session.mode, session.categoryOptions)
        }
        try? session.setCategory(.playback, mode: .spokenAudio, options: [.duckOthers])
        try? session.setActive(true)
        synth.stopSpeaking(at: .immediate)
        let u = AVSpeechUtterance(string: t)
        u.voice = AVSpeechSynthesisVoice(language: "ar-SA")
            ?? AVSpeechSynthesisVoice(language: "ar")
        u.rate = AVSpeechUtteranceDefaultSpeechRate * 0.92
        synth.speak(u)
    }
    func audioPlayerDidFinishPlaying(_ p: AVAudioPlayer, successfully flag: Bool) {
        restoreSession()
    }
    private func restoreSession() {
        guard let saved = savedSession else { return }
        savedSession = nil
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(saved.category, mode: saved.mode,
                                 options: saved.options)
        // Only deactivate (un-ducking other apps) when nothing of ours
        // is playing; if the native player is live its session must
        // stay active under the restored category.
        if !SakinaState.isPlaying {
            try? session.setActive(false, options: [.notifyOthersOnDeactivation])
        }
    }
    func speechSynthesizer(_ s: AVSpeechSynthesizer,
                           didFinish utterance: AVSpeechUtterance) {
        if !s.isSpeaking { restoreSession() }
    }
    func speechSynthesizer(_ s: AVSpeechSynthesizer,
                           didCancel utterance: AVSpeechUtterance) {
        if !s.isSpeaking { restoreSession() }
    }
}

/// Custom-dhikr notification category with «تم ✓», registered together
/// with the task/salawat categories (setNotificationCategories replaces
/// the whole set, so all three must be registered in one call).
/// NOTE: the pending custom-dhikr requests are built in
/// Shared/SakinaShared.swift (scheduleCustomAdhkar), which does not yet
/// stamp content.categoryIdentifier = customDhikrCategory; until it
/// does, iOS cannot show the action on those banners. Registering and
/// handling it here makes the action work as soon as that one line
/// lands there — rewriting pending requests from here would reset
/// their repeating-interval countdown, so we deliberately do not.
extension PrayerScheduler {
    static let customDhikrCategory = "SAKINA_CUSTOM_DHIKR"
    static func registerCategoriesWithDhikr() {
        let done = UNNotificationAction(identifier: doneActionID,
                                        title: "تم ✓", options: [])
        let categories = [taskDoneCategory, salawatCountCategory,
                          customDhikrCategory].map {
            UNNotificationCategory(identifier: $0, actions: [done],
                                   intentIdentifiers: [], options: [])
        }
        UNUserNotificationCenter.current()
            .setNotificationCategories(Set(categories))
    }
    /// scheduleAll() re-registers only its own two categories from
    /// Shared; re-register the full set right after so the dhikr
    /// category survives scheduling done through this file.
    static func scheduleAllKeepingCategories() {
        scheduleAll()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
            registerCategoriesWithDhikr()
        }
    }
}

final class AppDelegate: NSObject, UIApplicationDelegate,
                         UNUserNotificationCenterDelegate {
    func application(_ app: UIApplication, didFinishLaunchingWithOptions o: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        // Keep the launch path minimal: ask/schedule only after the first
        // frame, so nothing here can take the app down before it opens.
        // Without a delegate, iOS silently swallows notifications
        // (no banner, NO SOUND) while Sakina is in the foreground —
        // adhan/salawat/test appeared to do nothing when the app was
        // open. willPresent below fixes that.
        UNUserNotificationCenter.current().delegate = self
        // «تم» action on task/adhkar/adhan/salawat notifications.
        PrayerScheduler.registerCategoriesWithDhikr()
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
            PrayerScheduler.requestAuthorization { granted in
                if granted { PrayerScheduler.scheduleAllKeepingCategories() }
            }
        }
        return true
    }
    func userNotificationCenter(_ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler:
            @escaping (UNNotificationPresentationOptions) -> Void) {
        let info = notification.request.content.userInfo
        if let text = info["customDhikrText"] as? String {
            if (info["customDhikrPreset"] as? String ?? "").isEmpty {
                DhikrSpeaker.shared.speak(text)
                completionHandler([.banner, .list])
            } else {
                // Recorded preset: let iOS play its .caf.
                completionHandler([.banner, .sound, .list])
            }
        } else {
            completionHandler([.banner, .sound, .list])
        }
    }
    /// «تم ✓» tapped on a notification: check the task off in the
    /// shared state WITHOUT opening Sakina (the action has no
    /// .foreground option, so iOS wakes us in the background), stop
    /// that task's remaining reminders, and refresh the widgets.
    /// The page merges this state on next open/foreground.
    func userNotificationCenter(_ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void) {
        let info = response.notification.request.content.userInfo
        if let text = info["customDhikrText"] as? String {
            // «تم ✓» on a dhikr just acknowledges it; only a plain tap
            // (default action) speaks it.
            if response.actionIdentifier != PrayerScheduler.doneActionID {
                if (info["customDhikrPreset"] as? String ?? "").isEmpty {
                DhikrSpeaker.shared.speak(text)
            }
            }
            completionHandler(); return
        }
        guard response.actionIdentifier == PrayerScheduler.doneActionID
        else { completionHandler(); return }
        if (info["taskAction"] as? String) == "incrementSalawat" {
            SakinaTodayTasks.incrementSalawat()
        } else if let key = info["taskKey"] as? String {
            SakinaTodayTasks.markDone(key,
                                      taskDate: info["taskDate"] as? String)
        } else { completionHandler(); return }
        PrayerScheduler.scheduleAllKeepingCategories()
        WidgetCenter.shared.reloadAllTimelines()
        // scheduleAll() is async (prayer-times fetch + re-adding
        // requests) and has no completion API in Shared. Calling the
        // completion handler immediately lets iOS suspend us before
        // the reschedule lands, so wait until the pending set is
        // stable across two samples (capped, so we never hold the
        // background slot indefinitely), then complete exactly once.
        Self.waitForScheduleToSettle(completionHandler)
    }
    private static func waitForScheduleToSettle(
        _ completion: @escaping () -> Void) {
        let deadline = Date().addingTimeInterval(15)
        var lastIDs: [String]? = nil
        var stableSamples = 0
        func sample() {
            UNUserNotificationCenter.current()
                .getPendingNotificationRequests { pending in
                    let ids = pending.map(\.identifier).sorted()
                    if ids == lastIDs { stableSamples += 1 }
                    else { stableSamples = 0; lastIDs = ids }
                    // ~1s of stability after at least one change, or
                    // the cap — whichever comes first.
                    if stableSamples >= 2 || Date() >= deadline {
                        DispatchQueue.main.async { completion() }
                    } else {
                        DispatchQueue.global().asyncAfter(
                            deadline: .now() + 0.5) { sample() }
                    }
                }
        }
        // Give scheduleAll a head start so we do not sample the
        // pre-reschedule set and call it stable.
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.8) { sample() }
    }
}

struct ContentView: View {
    // Widget action waiting to run in the page: resume / playpause / next /
    // prev / shuffle / repeat / prayer / adhan (sakina://<action>).
    @State private var pendingAction: String?
    @State private var showNotifySettings = false
    // Splash shows once per cold start, driven by real page load
    // progress + stability — never by a fixed timer. It only leaves
    // when the page reports ready, or switches to a retry state if
    // the load fails / exceeds the emergency limit.
    enum SplashPhase: Equatable { case loading, failed, done }
    @State private var splashPhase: SplashPhase = .loading
    @State private var loadProgress: Double = 0.02
    @State private var reloadToken = 0
    @Environment(\.scenePhase) private var scenePhase
    var body: some View {
        ZStack {
        WebView(url: URL(string: "https://alsakina.neocities.org/")
                    ?? URL(fileURLWithPath: "/"),
                pendingAction: $pendingAction,
                reloadToken: reloadToken,
                onProgress: { value in
                    guard splashPhase == .loading else { return }
                    // Monotonic: estimatedProgress can dip on redirects.
                    loadProgress = max(loadProgress, min(value, 0.97))
                },
                onReady: {
                    guard splashPhase != .done else { return }
                    loadProgress = 1
                    withAnimation(.easeOut(duration: 0.35)) {
                        splashPhase = .done
                    }
                },
                onFail: {
                    // Only the first load drives the splash; a later
                    // navigation failure must not resurrect it.
                    guard splashPhase == .loading else { return }
                    splashPhase = .failed
                })
            .ignoresSafeArea()
            // Scheduling happens once, deferred, from AppDelegate —
            // not again here on the appearance path.
            .onAppear { WidgetCenter.shared.reloadAllTimelines() }
            .onDisappear { UIApplication.shared.isIdleTimerDisabled = false }
            .onOpenURL { url in
                // Adhan settings are native (per-prayer + adhkar toggles);
                // every other widget tap runs in the page, preserving the
                // silent-open rule (the tap is the explicit press).
                if url.host == "adhan" { showNotifySettings = true }
                else if let host = url.host { pendingAction = host }
            }
            .sheet(isPresented: $showNotifySettings) { NotifySettingsView() }
        if splashPhase != .done {
            splashView
                .transition(.opacity)
                .task(id: reloadToken) {
                    // Emergency limit only: if the page is still not
                    // ready after 30s, stop pretending and offer a
                    // retry instead of hiding the splash onto a
                    // half-loaded page.
                    try? await Task.sleep(nanoseconds: 30_000_000_000)
                    if splashPhase == .loading { splashPhase = .failed }
                }
        }
        }
        .onChange(of: scenePhase) { _, phase in
            // Wake lock never survives leaving the foreground; the
            // page re-requests it if reading resumes.
            if phase != .active {
                UIApplication.shared.isIdleTimerDisabled = false
            }
        }
    }

    private var splashView: some View {
        GeometryReader { geo in
            ZStack {
                // Matches LaunchBackground (the icon's ivory), so the
                // system launch screen and this view are seamless —
                // no black frame at any point.
                Color(red: 0.992, green: 0.969, blue: 0.949)
                    .ignoresSafeArea()
                VStack(spacing: 14) {
                    Spacer()
                    // Local asset (dome + mushaf + سَكِينَة wordmark),
                    // full colour, never fetched from the network.
                    Image("SplashLogo")
                        .resizable()
                        .scaledToFit()
                        .frame(width: min(geo.size.width * 0.78, 340),
                               height: min(geo.size.width * 0.78, 340))
                        .accessibilityLabel("سَكِينَة")
                    Text("إِلَّا مَنْ أَتَى اللَّهَ بِقَلْبٍ سَلِيمٍ")
                        .font(.title3.weight(.semibold))
                        .foregroundStyle(Color(red: 0.04, green: 0.35,
                                               blue: 0.25))
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 24)
                    Spacer()
                    if splashPhase == .failed {
                        Text("ما قدرناش نحمّل سكينة، اتأكد من النت وحاول تاني")
                            .font(.body)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 32)
                        Button("إعادة المحاولة") {
                            loadProgress = 0.02
                            splashPhase = .loading
                            reloadToken += 1
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(Color(red: 0.04, green: 0.35, blue: 0.25))
                    } else {
                        ProgressView(value: loadProgress)
                            .progressViewStyle(.linear)
                            .tint(Color(red: 0.04, green: 0.35, blue: 0.25))
                            .frame(width: min(geo.size.width * 0.7, 300))
                        Text("جارٍ تحميل سكينة…")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                    Spacer().frame(height: geo.size.height * 0.08)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }
}

struct WebView: UIViewRepresentable {
    let url: URL
    @Binding var pendingAction: String?
    var reloadToken: Int = 0
    var onProgress: (Double) -> Void = { _ in }
    var onReady: () -> Void = {}
    var onFail: () -> Void = {}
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
        context.coordinator.observeProgress(of: wv)
        wv.load(URLRequest(url: url))
        return wv
    }
    func updateUIView(_ uiView: WKWebView, context: Context) {
        context.coordinator.parent = self
        if context.coordinator.lastReloadToken != reloadToken {
            context.coordinator.lastReloadToken = reloadToken
            if reloadToken > 0 {
                // Splash retry: fresh load of the home page.
                context.coordinator.pageLoaded = false
                UIApplication.shared.isIdleTimerDisabled = false
                uiView.stopLoading()
                uiView.load(URLRequest(url: url))
            }
        }
        if pendingAction != nil { context.coordinator.performWhenReady() }
    }
    static func dismantleUIView(_ uiView: WKWebView, coordinator: Coordinator) {
        // View gone => wake lock gone, always.
        UIApplication.shared.isIdleTimerDisabled = false
        coordinator.stopObservingProgress()
        uiView.stopLoading()
        uiView.navigationDelegate = nil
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
          // Checks made from the widget / «تم» notification action
          // land here; the page hook merges them last-write-wins.
          try{if(st.todayTasks&&window.__sakinaTodayTasksNative)
            window.__sakinaTodayTasksNative(st.todayTasks);}catch(e){}
          try{localStorage.setItem('sakina-native-state',JSON.stringify(st));}catch(e){}
          renderNativeControls(); applySavedLocation(false);
          setTimeout(function(){applySavedLocation(true);},2500);
        };
        function escHtml(v){return String(v==null?'':v)
          .replace(/&/g,'&amp;').replace(/</g,'&lt;').replace(/>/g,'&gt;')
          .replace(/"/g,'&quot;').replace(/'/g,'&#39;');}
        function applySavedLocation(again){
          if(!nativeState||!nativeState.location)return;
          var loc=nativeState.location;
          try{document.dispatchEvent(new CustomEvent('sakina-location',
            {detail:{latitude:loc.lat,longitude:loc.lng,accuracy:0}}));}catch(e){}
          var box=document.getElementById('proto-prayer')||document.getElementById('prayer');
          if(!box||box.dataset.nativeLoc===String(loc.lat)+','+String(loc.lng))return;
          box.dataset.nativeLoc=String(loc.lat)+','+String(loc.lng);
          fetch('https://api.aladhan.com/v1/timings?latitude='+loc.lat+
                '&longitude='+loc.lng+'&method='+(nativeState.prayerMethod||4)+
                '&school='+(nativeState.prayerSchool||0))
            .then(function(r){return r.json();})
            .then(function(j){
              var t=j&&j.data&&j.data.timings;if(!t)return;
              var names=[['Fajr','الفجر'],['Sunrise','الشروق'],['Dhuhr','الظهر'],
                         ['Asr','العصر'],['Maghrib','المغرب'],['Isha','العشاء']];
              function fmt12(v){var m=String(v||'').match(/(\\d{1,2}):(\\d{2})/);
                if(!m)return String(v||'');var h=+m[1]%24;
                return (h%12||12)+':'+m[2]+' '+(h>=12?'م':'ص');}
              var rows=names.map(function(n){
                return '<tr><td>'+n[1]+'</td><td>'+escHtml(fmt12(t[n[0]]))+'</td></tr>';
              }).join('');
              box.innerHTML='<div class="proto-small">مواقيت '+
                escHtml(loc.city||'موقعك الحالي')+'</div>'+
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
          html+=row('تذكيرات مهام اليوم',toggle('todayTasksReminders',st.todayTasksReminders===true));
          // Adhkar rows live in Sakina's own adhkar card (web), which
          // syncs adhkar-morning/evening + times to native; duplicating
          // them here showed two adhkar cards.
          var opts=[[0,'إيقاف'],[15,'كل ١٥ دقيقة'],[30,'كل ٣٠ دقيقة'],[45,'كل ٤٥ دقيقة'],
                    [60,'كل ساعة'],[90,'كل ساعة ونصف'],[120,'كل ساعتين'],[180,'كل ٣ ساعات']];
          html+=row('الصلاة على النبي ﷺ','<select data-native-select="salawat">'+
            opts.map(function(o){return '<option value="'+o[0]+'"'+
              (st.salawat===o[0]?' selected':'')+'>'+o[1]+'</option>';}).join('')+'</select>');
          var voices=[[1,'الصوت الحالي'],[2,'صوت هادئ'],[3,'صوت دافئ'],[4,'صوت عميق']];
          html+=row('صوت الصلاة على النبي','<select data-native-select="salawatVoice">'+
            voices.map(function(o){return '<option value="'+o[0]+'"'+
              ((st.salawatVoice||1)===o[0]?' selected':'')+'>'+o[1]+'</option>';}).join('')+'</select>');
          html+='<div style="display:flex;gap:.5rem;flex-wrap:wrap;margin-top:.7rem">'+
            '<button class="proto-chip" data-native-btn="location">📍 '+
              (st.location?('موقعك: '+escHtml(st.location.city||'محفوظ')):'تحديد موقعي')+'</button>'+
            '<button class="proto-chip" data-native-btn="testAdhan">تجربة الأذان</button>'+
            '<button class="proto-chip" data-native-btn="testSalawat">تجربة الصلاة على النبي</button>'+

            '<button class="proto-chip" data-native-btn="testPrePrayer">تجربة تنبيه قبل الصلاة</button></div>'+
            (st.salawat>0&&st.salawatNext?'<p class="proto-small">التذكير الجاي بالصلاة على النبي الساعة '+
              new Date(st.salawatNext*1000).toLocaleTimeString('ar-EG',{hour:'numeric',minute:'2-digit',hour12:true})+'</p>':'')+
            ((st.notifyStatus==='denied'||st.notifyStatus==='soundOff')?'<p class="proto-small" style="color:#b3261e">إشعارات سكينة مقفولة من إعدادات الآيفون، فالأذان والصلاة على النبي مش هيوصلوا. فعّلها من الإعدادات ← الإشعارات ← Sakina.</p>':'');
          el.innerHTML=html;
          el.querySelectorAll('[data-native]').forEach(function(inp){
            inp.addEventListener('change',function(){
              postNative({type:'nativeSetting',key:inp.dataset.native,value:inp.checked});});});
          el.querySelectorAll('[data-native-time]').forEach(function(inp){
            inp.addEventListener('change',function(){
              postNative({type:'nativeSetting',key:'adhkarTime-'+inp.dataset.nativeTime,value:inp.value});});});
          el.querySelectorAll('[data-native-select]').forEach(function(inp){
            inp.addEventListener('change',function(){
              postNative({type:'nativeSetting',key:inp.dataset.nativeSelect,value:parseInt(inp.value,10)});});});
          el.querySelectorAll('[data-native-btn]').forEach(function(btn){
            btn.addEventListener('click',function(){
              if(btn.dataset.nativeBtn==='location')window.__sakinaRequestLocation();
              else postNative({type:btn.dataset.nativeBtn});});});
        }
        // Prayer nav icon same visual size as its neighbours.
        var stl=document.createElement('style');
        stl.textContent='#bottom-nav [data-nav="prayer"] svg,#bottom-nav [data-nav="proto-prayer"] svg{width:26px!important;height:26px!important}';
        document.head.appendChild(stl);
        // Pre-prayer reminder: the page's «تنبيه قبل الصلاة» choice lived
        // only in localStorage and fired a web Notification (impossible
        // in WKWebView / when closed), so it never reached iOS. Sync it
        // — plus the picked city/method/madhhab — to the native
        // scheduler, which now schedules real notifications.
        var lastPrayerSig='';
        function syncPrayerSettings(explicitCity){
          try{
            var raw=localStorage.getItem('sakina-prayer-v1');
            if(!raw)return;
            var o=JSON.parse(raw);if(!o)return;
            var sig=[o.pre||0,o.lat,o.lon,o.method,o.school,o.city].join('|');
            // An explicit city pick always syncs (even re-picking the
            // default city); load/visibility syncs are deduped and
            // flagged non-explicit so native never lets the page's
            // default city overwrite the app's saved location.
            if(sig===lastPrayerSig&&!explicitCity)return;lastPrayerSig=sig;
            postNative({type:'nativeSetting',key:'prayerSettings',value:{
              pre:parseInt(o.pre,10)||0,lat:+o.lat,lon:+o.lon,
              city:o.city||'',method:parseInt(o.method,10)||4,
              school:parseInt(o.school,10)||0,
              explicitCity:!!explicitCity}});
          }catch(e){}}
        syncPrayerSettings(false);
        document.addEventListener('change',function(e){
          var id=e.target&&e.target.id;
          if(id==='sp-pre'||id==='sp-city'||id==='sp-method'||id==='sp-school')
            setTimeout(function(){
              syncPrayerSettings(id==='sp-city');},0);},true);
        // No permanent poll: re-sync when the page returns to view
        // (covers changes made through any other control meanwhile).
        document.addEventListener('visibilitychange',function(){
          if(!document.hidden)syncPrayerSettings();
          // Leaving the page / hiding it ends any reading wake lock;
          // the page re-requests it when reading actually resumes.
          else postNative({type:'wakeLock',value:false});});
        window.addEventListener('pagehide',function(){
          postNative({type:'wakeLock',value:false});});
        window.addEventListener('beforeunload',function(){
          postNative({type:'wakeLock',value:false});});
        window.addEventListener('focus',syncPrayerSettings);
        postNative({type:'getNativeState'});

                function send(){try{var a=document.getElementById('audio');if(!a)return;
        var src=a.currentSrc||a.src;if(!src)return;
        var q=null,qi=0;
        try{var d=window.SakinaUI&&SakinaUI.queueData&&SakinaUI.queueData();
          if(d&&d.queue&&d.queue.length){q=d.queue.map(function(x){
            return{title:x.name,reciter:x.reciterName,url:x.url||'',key:x.key};});
            qi=Math.max(0,d.queue.findIndex(function(x){return x.key===d.nowKey;}));}}catch(e){}
        var m=navigator.mediaSession&&navigator.mediaSession.metadata;
        window.webkit.messageHandlers.sakinaNative.postMessage({
          url:src,title:(m&&m.title)||document.title||'سكينة',
          reciter:(m&&m.artist)||'',position:a.currentTime||0,
          duration:isFinite(a.duration)?a.duration:0,
          artwork:(m&&m.artwork&&m.artwork.length)?m.artwork[m.artwork.length-1].src:'',
          playing:!a.paused&&!a.ended,queue:q,index:qi});}catch(e){}}
        // No permanent poll: sync on playback events, and at most
        // every 4s of actual playback via timeupdate (position only
        // moves while playing, which is when timeupdate fires).
        var lastSend=0;
        function sendThrottled(){var now=Date.now();
          if(now-lastSend>=4000){lastSend=now;send();}}
        document.addEventListener('play',send,true);
        document.addEventListener('pause',send,true);
        document.addEventListener('seeked',send,true);
        document.addEventListener('ended',send,true);
        document.addEventListener('loadedmetadata',send,true);
        document.addEventListener('timeupdate',sendThrottled,true);})();
        """
        func userContentController(_ c: WKUserContentController,
                                   didReceive message: WKScriptMessage) {
            guard message.frameInfo.isMainFrame,
                  message.frameInfo.request.url?.scheme == "https",
                  message.frameInfo.request.url?.host
                    == "alsakina.neocities.org",
                  let b = message.body as? [String: Any] else { return }
            switch b["type"] as? String {
            case "wakeLock":
                UIApplication.shared.isIdleTimerDisabled =
                    (b["value"] as? Bool) ?? false
                return
            case "requestLocation":
                requestNativeLocation(); return
            case "getNativeState":
                pushNativeState(); return
            case "testAdhan":
                PrayerScheduler.testAdhan(); return
            case "testSalawat":
                PrayerScheduler.requestAuthorization { _ in
                    PrayerScheduler.testSalawat()
                }
                return
            case "testPrePrayer":
                PrayerScheduler.requestAuthorization { _ in
                    PrayerScheduler.testPrePrayer()
                }
                return
            case "testAdhkar":
                PrayerScheduler.requestAuthorization { _ in
                    PrayerScheduler.testAdhkar()
                }
                return
            case "nativeSetting":
                applyNativeSetting(key: b["key"] as? String ?? "", value: b["value"])
                return
            case "getPlaybackState":
                pushPlaybackState(); return
            case "syncQueue":
                // Page playlist -> native queue, so widget next/prev and
                // the in-app playlist are the same queue. Current track
                // and position are untouched.
                if let raw = b["queue"] as? [[String: Any]], !raw.isEmpty {
                    let q = raw.compactMap { item -> SakinaTrack? in
                        guard let url = item["url"] as? String,
                              Coordinator.isWebURL(url)
                        else { return nil }
                        return SakinaTrack(title: item["title"] as? String ?? "سكينة",
                                           reciter: item["reciter"] as? String ?? "",
                                           url: url, artwork: nil)
                    }
                    if !q.isEmpty {
                        SakinaState.queue = q
                        let idx = (b["index"] as? NSNumber)?.intValue ?? 0
                        SakinaState.index = min(max(0, idx), q.count - 1)
                    }
                }
                return
            case "nativeControl":
                handleNativeControl(b); return
            default: break
            }
            // While native owns playback the page mirrors it; its paused
            // web-audio sync must not overwrite the live native state.
            if SakinaState.nativeActive { return }
            guard let url = b["url"] as? String,
                  Coordinator.isWebURL(url) else { return }
            let artwork = b["artwork"] as? String
            let track = SakinaTrack(title: b["title"] as? String ?? "سكينة",
                                    reciter: b["reciter"] as? String ?? "", url: url,
                                    artwork: (artwork?.isEmpty == false) ? artwork : nil)
            let playing = b["playing"] as? Bool ?? false
            let changed = track.title != lastTitle || playing != lastPlaying
            lastTitle = track.title; lastPlaying = playing
            var webQueue: [SakinaTrack]? = nil
            if let raw = b["queue"] as? [[String: Any]], !raw.isEmpty {
                let q = raw.compactMap { item -> SakinaTrack? in
                    guard let url = item["url"] as? String,
                          Coordinator.isWebURL(url)
                    else { return nil }
                    return SakinaTrack(title: item["title"] as? String ?? "سكينة",
                                       reciter: item["reciter"] as? String ?? "",
                                       url: url, artwork: nil)
                }
                if !q.isEmpty { webQueue = q }
            }
            SakinaState.save(track: track, queue: webQueue,
                             position: b["position"] as? Double ?? 0,
                             playing: playing,
                             duration: b["duration"] as? Double ?? 0)
            if changed { WidgetCenter.shared.reloadAllTimelines() }
        }
        static func isWebURL(_ value: String) -> Bool {
            guard let url = URL(string: value) else { return false }
            return url.scheme == "https" || url.scheme == "http"
        }
        var parent: WebView
        weak var webView: WKWebView?
        var pageLoaded = false
        var lastReloadToken = 0
        private var progressObservation: NSKeyValueObservation?
        private var readyReported = false
        func observeProgress(of wv: WKWebView) {
            progressObservation = wv.observe(\.estimatedProgress,
                                             options: [.new]) { [weak self] _, change in
                guard let self, let value = change.newValue else { return }
                DispatchQueue.main.async {
                    // Cap below 1: the last stretch is page stability,
                    // reported separately via onReady.
                    self.parent.onProgress(value * 0.92)
                }
            }
        }
        func stopObservingProgress() {
            progressObservation?.invalidate()
            progressObservation = nil
        }
        static func resetWakeLock() {
            DispatchQueue.main.async {
                UIApplication.shared.isIdleTimerDisabled = false
            }
        }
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
            NotificationCenter.default.addObserver(
                self, selector: #selector(playbackChanged),
                name: .sakinaPlaybackChanged, object: nil)
            NotificationCenter.default.addObserver(
                self, selector: #selector(appForegrounded),
                name: UIApplication.didBecomeActiveNotification, object: nil)
            // Wake lock must never outlive the foreground: reading
            // mode re-requests it when the page is visible again.
            for name in [UIApplication.didEnterBackgroundNotification,
                         UIApplication.willResignActiveNotification] {
                NotificationCenter.default.addObserver(
                    self, selector: #selector(appBackgrounded),
                    name: name, object: nil)
            }
        }
        @objc private func appBackgrounded() { Self.resetWakeLock() }
        @objc private func playbackChanged() {
            DispatchQueue.main.async { [weak self] in self?.pushPlaybackState() }
        }
        @objc private func appForegrounded() {
            // Reopening Sakina while the widget session plays: the page
            // must immediately show the mini player for that session.
            pushPlaybackState()
            // Pick up مهام اليوم checks made from the widget or a
            // notification action while Sakina was in the background.
            pushNativeState()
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
            PrayerScheduler.scheduleAllKeepingCategories()
            WidgetCenter.shared.reloadAllTimelines()
            pushNativeState()
            CLGeocoder().reverseGeocodeLocation(loc) { [weak self] places, _ in
                guard let city = places?.first?.locality else { return }
                SakinaLocation.save(latitude: lat, longitude: lng, city: city)
                self?.pushNativeState()
            }
            let acc = max(loc.horizontalAccuracy, 0)
            webView?.callAsyncJavaScript(
                "if (window.__sakinaLocationResult) " +
                "window.__sakinaLocationResult(lat, lng, acc)",
                arguments: ["lat": lat, "lng": lng, "acc": acc],
                in: nil, contentWorld: .page, completionHandler: nil)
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
            webView?.callAsyncJavaScript(
                "if (window.__sakinaLocationError) " +
                "window.__sakinaLocationError(code, message)",
                arguments: ["code": code, "message": message],
                in: nil, contentWorld: .page, completionHandler: nil)
        }

        /// Full persisted native state for the in-page controls card.
        private var nativeStateGeneration = 0
        func pushNativeState() {
            nativeStateGeneration += 1
            let generation = nativeStateGeneration
            let tasks = SakinaTodayTasks.load()
            var state: [String: Any] = [
                "adhanMaster": SakinaNotify.adhanMaster,
                "adhanMuezzin": SakinaNotify.adhanMuezzin ?? "",
                "adhan": Dictionary(uniqueKeysWithValues:
                    SakinaNotify.prayers.map { ($0.0, SakinaNotify.rawAdhanOn($0.0)) }),
                "adhkarMorning": SakinaNotify.adhkarOn("morning"),
                "adhkarEvening": SakinaNotify.adhkarOn("evening"),
                "adhkarMorningTime": timeString("morning"),
                "adhkarEveningTime": timeString("evening"),
                "salawat": SakinaNotify.salawatInterval,
                "salawatVoice": SakinaNotify.salawatVoice,
                "customAdhkar": SakinaNotify.customAdhkarJSON,
                "prePrayerMinutes": SakinaNotify.prePrayerMinutes,
                "todayTasksReminders": SakinaNotify.todayTasksReminders,
                "prayerMethod": SakinaLocation.prayerMethod,
                "prayerSchool": SakinaLocation.prayerSchool,
                // False until the chosen muezzin's .caf is bundled;
                // the notification then uses the bundled adhan.caf.
                "adhanSoundBundled": SakinaNotify.adhanMuezzin.map {
                    SakinaNotify.bundledAdhanVoices.contains($0) } ?? true,
                "todayTasks": [
                    "date": tasks.date,
                    "done": tasks.done,
                    "salawat": tasks.salawat,
                    "updatedAt": tasks.updatedAt,
                ],
            ]
            if let c = SakinaLocation.coordinate {
                state["location"] = ["lat": c.latitude, "lng": c.longitude,
                                     "city": SakinaLocation.city ?? ""]
            }
            if let next = SakinaNotify.salawatNextFire {
                state["salawatNext"] = next.timeIntervalSince1970
            }
            // Include real notification permission so the card can warn
            // instead of silently never delivering (denied permission
            // was indistinguishable from a scheduling bug).
            UNUserNotificationCenter.current().getNotificationSettings {
                [weak self] settings in
                var enriched = state
                switch settings.authorizationStatus {
                case .denied: enriched["notifyStatus"] = "denied"
                case .authorized, .provisional, .ephemeral:
                    enriched["notifyStatus"] = settings.soundSetting == .enabled
                        ? "ok" : "soundOff"
                default: enriched["notifyStatus"] = "notDetermined"
                }
                DispatchQueue.main.async {
                    // A slower earlier push must not overwrite a newer one.
                    guard let self,
                          generation == self.nativeStateGeneration else { return }
                    self.webView?.callAsyncJavaScript(
                        "if (window.__sakinaNativeState) " +
                        "window.__sakinaNativeState(state)",
                        arguments: ["state": enriched],
                        in: nil, contentWorld: .page, completionHandler: nil)
                }
            }
        }
        private func timeString(_ kind: String) -> String {
            let t = SakinaNotify.adhkarTime(kind)
            return String(format: "%02d:%02d", t.hour, t.minute)
        }
        /// Keep the page's localStorage «pre» in step when the lead time
        /// is changed from the native card/settings instead of the page.
        private func mirrorPrePrayerToPage() {
            let minutes = SakinaNotify.prePrayerMinutes
            // Go through the page's own select+change handler so its
            // in-memory state saves the new value instead of later
            // overwriting localStorage with the old one.
            webView?.evaluateJavaScript(
                "(function(){try{var s=document.getElementById('sp-pre');" +
                "if(s){s.value=String(\(minutes));" +
                "s.dispatchEvent(new Event('change',{bubbles:true}));}" +
                "else{var o=JSON.parse(localStorage.getItem(" +
                "'sakina-prayer-v1')||'{}');o.pre=\(minutes);" +
                "localStorage.setItem('sakina-prayer-v1'," +
                "JSON.stringify(o));}}catch(e){}})()",
                completionHandler: nil)
        }
        func applyNativeSetting(key: String, value: Any?) {
            var needsAuthorization = false
            switch key {
            case "adhanMaster":
                SakinaNotify.adhanMaster = value as? Bool ?? true
            case "adhanMuezzin":
                // Page re-syncs on every load; rescheduling happens
                // below, and is a no-op cost when unchanged.
                if SakinaNotify.adhanMuezzin == (value as? String) { return }
                SakinaNotify.adhanMuezzin = value as? String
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
            case "prePrayerMinutes":
                SakinaNotify.prePrayerMinutes =
                    (value as? NSNumber)?.intValue ?? 0
                // Mirror back into the page setting so both stay one value.
                mirrorPrePrayerToPage()
            case "prayerSettings":
                if let o = value as? [String: Any] {
                    let pre = (o["pre"] as? NSNumber)?.intValue ?? 0
                    let lat = (o["lat"] as? NSNumber)?.doubleValue ?? 0
                    let lon = (o["lon"] as? NSNumber)?.doubleValue ?? 0
                    let method = (o["method"] as? NSNumber)?.intValue ?? 4
                    let school = (o["school"] as? NSNumber)?.intValue ?? 0
                    let city = o["city"] as? String
                    // The page syncs on every load, including with its
                    // built-in default city (Riyadh) before the user
                    // picks anything there. That default must never
                    // overwrite a real location the app already saved
                    // (native fix / earlier explicit pick): keep the
                    // saved coordinate+city and take only
                    // pre/method/school from such a sync. An explicit
                    // non-default city pick still wins, as does any
                    // pick when the app has nothing saved yet.
                    var effLat = lat, effLon = lon, effCity = city
                    let incomingValid = (-90...90).contains(lat) &&
                        (-180...180).contains(lon) && !(lat == 0 && lon == 0)
                    let nearRiyadh = abs(lat - 24.7136) < 0.5 &&
                        abs(lon - 46.6753) < 0.5
                    let cityName = (city ?? "").trimmingCharacters(
                        in: .whitespaces)
                    let looksDefault = !incomingValid || cityName.isEmpty ||
                        (nearRiyadh && ["الرياض", "Riyadh", "riyadh"]
                            .contains(cityName))
                    let explicitCity = (o["explicitCity"] as? Bool) ?? false
                    if looksDefault, !explicitCity,
                       let saved = SakinaLocation.coordinate {
                        effLat = saved.latitude
                        effLon = saved.longitude
                        effCity = SakinaLocation.city
                    }
                    let changed = pre != SakinaNotify.prePrayerMinutes ||
                        method != SakinaLocation.prayerMethod ||
                        school != SakinaLocation.prayerSchool ||
                        abs(effLat - (SakinaLocation.prayerCoordinate?.latitude ?? 0)) > 0.0001 ||
                        abs(effLon - (SakinaLocation.prayerCoordinate?.longitude ?? 0)) > 0.0001
                    SakinaNotify.prePrayerMinutes = pre
                    SakinaLocation.savePrayerSettings(
                        latitude: effLat, longitude: effLon, city: effCity,
                        method: method, school: school)
                    if !changed {
                        // Page re-syncs on every load; don't reschedule
                        // (or re-push state) when nothing actually moved.
                        return
                    }
                }
            case "todayTasksReminders":
                SakinaNotify.todayTasksReminders = value as? Bool ?? false
                if SakinaNotify.todayTasksReminders { needsAuthorization = true }
            case "todayTasksDone":
                // Legacy page sync: union only — a page load must
                // never erase a widget/notification check.
                let before = SakinaTodayTasks.load()
                SakinaTodayTasks.mergeLegacyDone(value as? String ?? "")
                if SakinaTodayTasks.load() == before { return }
            case "todayTasksState":
                // Explicit full state from the page, last-write-wins
                // by millisecond timestamp (see SakinaTodayTasks).
                guard let o = value as? [String: Any] else { return }
                let before = SakinaTodayTasks.load()
                SakinaTodayTasks.applyWebState(
                    date: o["date"] as? String ?? "",
                    done: o["done"] as? [String] ?? [],
                    salawat: (o["salawat"] as? NSNumber)?.intValue ?? 0,
                    updatedAt: (o["updatedAt"] as? NSNumber)?.doubleValue ?? 0)
                if SakinaTodayTasks.load() == before { return }
            case "smartWird":
                // الورد اليومي: amount/time/progress from the page;
                // scheduleAll below re-times the closed-app reminder.
                guard let o = value as? [String: Any] else { return }
                var clean: [String: Any] = [:]
                clean["date"] = o["date"] as? String ?? ""
                clean["remind"] = o["remind"] as? Bool ?? false
                clean["time"] = o["time"] as? String ?? "20:00"
                clean["unit"] = o["unit"] as? String ?? "pages"
                clean["amount"] = (o["amount"] as? NSNumber)?.doubleValue ?? 5
                clean["targetPages"] = (o["targetPages"] as? NSNumber)?.intValue ?? 5
                clean["readPages"] = (o["readPages"] as? NSNumber)?.intValue ?? 0
                clean["done"] = o["done"] as? Bool ?? false
                clean["updatedAt"] = (o["updatedAt"] as? NSNumber)?.doubleValue ?? 0
                if NSDictionary(dictionary: SakinaNotify.smartWird)
                    .isEqual(to: clean) { return }
                SakinaNotify.smartWird = clean
                if clean["remind"] as? Bool == true { needsAuthorization = true }
            case "customAdhkar":
                if let json = value as? String,
                   let data = json.data(using: .utf8),
                   let list = try? JSONDecoder().decode(
                       [SakinaNotify.CustomDhikr].self, from: data) {
                    // Cap at 20 and repair duplicate/empty ids before
                    // saving, so notification identifiers
                    // (custom-dhikr-<id>) can never collide.
                    let clean = CustomAdhkarSanitizer.sanitize(list)
                    if clean != SakinaNotify.customAdhkar {
                        SakinaNotify.customAdhkar = clean
                        PrayerScheduler.scheduleAllKeepingCategories()
                    }
                    return
                }
            case "playPresetDhikr":
                DhikrSpeaker.shared.playPreset(value as? String)
                return
            case "salawatVoice":
                SakinaNotify.salawatVoice =
                    (value as? NSNumber)?.intValue ?? 1
            default:
                if key.hasPrefix("adhan-") {
                    SakinaNotify.setAdhan(String(key.dropFirst(6)),
                                          value as? Bool ?? true)
                }
            }
            if needsAuthorization || SakinaNotify.prePrayerMinutes > 0 {
                PrayerScheduler.requestAuthorization { _ in
                    PrayerScheduler.scheduleAllKeepingCategories()
                }
            } else {
                PrayerScheduler.scheduleAllKeepingCategories()
            }
            WidgetCenter.shared.reloadAllTimelines()
            pushNativeState()
        }
        /// Native playback state for the web mirror: current track,
        /// queue, live position. Pushed on page load, on foreground,
        /// on every native change, and when the page asks.
        func pushPlaybackState() {
            guard let track = SakinaState.current else {
                webView?.evaluateJavaScript(
                    "window.__sakinaNativePlayback && window.__sakinaNativePlayback(null)",
                    completionHandler: nil)
                return
            }
            let state: [String: Any] = [
                "track": ["title": track.title, "reciter": track.reciter,
                          "url": track.url, "artwork": track.artwork ?? ""],
                "queue": SakinaState.queue.map {
                    ["title": $0.title, "reciter": $0.reciter, "url": $0.url]
                },
                "index": SakinaState.index,
                "position": SakinaState.livePosition,
                "duration": SakinaState.duration,
                "playing": SakinaState.isPlaying,
                "nativeActive": SakinaState.nativeActive,
                "repeatOne": SakinaState.repeatOne,
                "updatedAt": SakinaState.updatedAt,
            ]
            webView?.callAsyncJavaScript(
                "if (window.__sakinaNativePlayback) " +
                "window.__sakinaNativePlayback(state)",
                arguments: ["state": state],
                in: nil, contentWorld: .page, completionHandler: nil)
        }
        func handleNativeControl(_ b: [String: Any]) {
            let action = b["action"] as? String ?? ""
            Task { @MainActor in
                switch action {
                case "seek":
                    NativePlayer.shared.seek(
                        to: (b["position"] as? NSNumber)?.doubleValue ?? 0)
                case "seekBy":
                    NativePlayer.shared.seek(
                        to: SakinaState.livePosition +
                            ((b["delta"] as? NSNumber)?.doubleValue ?? 0))
                case "queueIndex":
                    NativePlayer.shared.playQueueIndex(
                        (b["index"] as? NSNumber)?.intValue ?? 0)
                default:
                    NativePlayer.shared.handle(action)
                }
                pushPlaybackState()
            }
        }
        func webView(_ webView: WKWebView,
                     didStartProvisionalNavigation navigation: WKNavigation!) {
            // A new navigation (reload / leaving reading) drops any
            // wake lock the previous page held.
            Self.resetWakeLock()
            if !readyReported { parent.onProgress(0.05) }
        }
        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            pageLoaded = true
            Self.resetWakeLock()
            pushNativeState()
            pushPlaybackState()
            if parent.pendingAction != nil { performWhenReady() }
            if !readyReported { checkPageStable(webView, attempt: 0) }
        }
        /// Splash readiness = load finished AND the page has painted
        /// real content (two animation frames with a non-empty body),
        /// not merely didFinish. Retries briefly while the SPA boots;
        /// the splash's own 30s emergency limit covers a page that
        /// never stabilises.
        private func checkPageStable(_ webView: WKWebView, attempt: Int) {
            parent.onProgress(0.95)
            webView.callAsyncJavaScript(
                """
                await new Promise(r => requestAnimationFrame(
                    () => requestAnimationFrame(r)));
                return document.readyState === 'complete' &&
                    !!document.body &&
                    document.body.childElementCount > 0 &&
                    (document.body.innerText || '').trim().length > 0;
                """,
                arguments: [:], in: nil, contentWorld: .page
            ) { [weak self] result in
                guard let self, !self.readyReported else { return }
                switch result {
                case .success(let value) where (value as? Bool) == true:
                    self.readyReported = true
                    self.parent.onReady()
                default:
                    if attempt < 20 {
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                            [weak self] in
                            guard let self, let wv = self.webView else { return }
                            self.checkPageStable(wv, attempt: attempt + 1)
                        }
                    }
                    // Past ~8s of instability we leave it to the
                    // splash emergency limit + retry, rather than
                    // revealing a half-booted page.
                }
            }
        }
        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!,
                     withError error: Error) {
            Self.resetWakeLock()
            if !readyReported { parent.onFail() }
        }
        func webView(_ webView: WKWebView,
                     didFailProvisionalNavigation navigation: WKNavigation!,
                     withError error: Error) {
            Self.resetWakeLock()
            // -999 = cancelled (our own stopLoading on retry, or a
            // superseding navigation) — not a load failure.
            if (error as NSError).code == NSURLErrorCancelled { return }
            if !readyReported { parent.onFail() }
        }
        /// Runs the widget action by pressing the site's own controls, so the
        /// widget behaves exactly like the in-page player. If nothing is
        /// loaded yet, play/next/prev fall back to «استكمال آخر تلاوة».
        func performWhenReady() {
            let allowed = ["resume", "playpause", "next", "prev",
                           "shuffle", "repeat", "prayer", "adhan"]
            // Cold start from a widget: keep the action until didFinish
            // (which calls back here) instead of clearing it before the
            // page has loaded. Only an unknown action is dropped.
            guard let action = parent.pendingAction else { return }
            guard allowed.contains(action) else {
                parent.pendingAction = nil
                return
            }
            guard pageLoaded, let webView else { return }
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
                  var nav=document.querySelector('[data-target="proto-prayer-card"],[data-target="prayer-card"]');
                  if(nav){nav.click();return true;}
                  var card=document.getElementById('proto-prayer-card')||document.getElementById('prayer-card');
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


/// Custom adhkar invariants enforced at every entry point in this
/// file (settings UI + page sync): at most 20 entries, and ids are
/// unique and non-empty (duplicates are repaired with a fresh UUID
/// instead of colliding in ForEach / notification identifiers).
enum CustomAdhkarSanitizer {
    static let limit = 20
    static func sanitize(_ list: [SakinaNotify.CustomDhikr])
        -> [SakinaNotify.CustomDhikr] {
        var seen = Set<String>()
        return Array(list.prefix(limit)).map { item in
            var x = item
            if x.id.isEmpty || seen.contains(x.id) {
                x.id = UUID().uuidString
            }
            seen.insert(x.id)
            return x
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
    @State private var salawatVoice = SakinaNotify.salawatVoice
    @State private var customAdhkar =
        CustomAdhkarSanitizer.sanitize(SakinaNotify.customAdhkar)
    @State private var prePrayer = SakinaNotify.prePrayerMinutes
    @State private var todayTasks = SakinaNotify.todayTasksReminders
    @FocusState private var focusedDhikrID: String?
    @State private var customSaveTask: Task<Void, Never>?

    private static func date(_ kind: String) -> Date {
        let t = SakinaNotify.adhkarTime(kind)
        return Calendar.current.date(bySettingHour: t.hour, minute: t.minute,
                                     second: 0, of: Date()) ?? Date()
    }
    /// Discrete changes (toggle / interval / delete / add) save and
    /// reschedule immediately. Typing does NOT: it only debounces
    /// (see scheduleCustomSave), so a full reschedule — and any
    /// countdown reset — never happens per keystroke. The scheduler
    /// itself also preserves an unchanged dhikr's existing trigger.
    private func saveCustom() {
        customSaveTask?.cancel(); customSaveTask = nil
        customAdhkar = CustomAdhkarSanitizer.sanitize(customAdhkar)
        SakinaNotify.customAdhkar = customAdhkar
        PrayerScheduler.scheduleAllKeepingCategories()
    }
    private func scheduleCustomSave() {
        customSaveTask?.cancel()
        customSaveTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            guard !Task.isCancelled else { return }
            saveCustom()
        }
    }
    func reschedule() {
        PrayerScheduler.scheduleAllKeepingCategories()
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
                    Picker("تنبيه قبل الصلاة", selection: $prePrayer) {
                        Text("من غير تنبيه مبكر").tag(0)
                        Text("قبلها بـ ٥ دقائق").tag(5)
                        Text("قبلها بـ ١٠ دقائق").tag(10)
                        Text("قبلها بـ ١٥ دقيقة").tag(15)
                        Text("قبلها بـ ٣٠ دقيقة").tag(30)
                    }
                    .onChange(of: prePrayer) { _, v in
                        SakinaNotify.prePrayerMinutes = v
                        PrayerScheduler.requestAuthorization { _ in
                            PrayerScheduler.scheduleAllKeepingCategories()
                            WidgetCenter.shared.reloadAllTimelines()
                        }
                    }
                    Button("تجربة تنبيه قبل الصلاة (بعد ٥ ثواني)") {
                        PrayerScheduler.requestAuthorization { _ in
                            PrayerScheduler.testPrePrayer()
                        }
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
                    Picker("الصوت", selection: $salawatVoice) {
                        Text("الصوت الحالي").tag(1)
                        Text("صوت هادئ").tag(2)
                        Text("صوت دافئ").tag(3)
                        Text("صوت عميق").tag(4)
                    }
                    .onChange(of: salawatVoice) { _, v in
                        SakinaNotify.salawatVoice = v; reschedule()
                    }
                    Button("تجربة صوت الصلاة على النبي (بعد ٥ ثواني)") {
                        PrayerScheduler.requestAuthorization { _ in
                            PrayerScheduler.testSalawat()
                        }
                    }
                }
                Section("مهام اليوم") {
                    Toggle("تذكيرات مهام اليوم", isOn: $todayTasks)
                        .onChange(of: todayTasks) { _, v in
                            SakinaNotify.todayTasksReminders = v
                            if v {
                                PrayerScheduler.requestAuthorization { _ in
                                    PrayerScheduler.scheduleAllKeepingCategories()
                                    WidgetCenter.shared.reloadAllTimelines()
                                }
                            } else {
                                reschedule()
                            }
                        }
                }

                Section {
                    ForEach($customAdhkar) { $dhikr in
                        VStack(alignment: .leading, spacing: 8) {
                            if dhikr.preset != nil {
                                Text(dhikr.text).font(.body)
                            } else {
                            TextField("نص الذكر", text: $dhikr.text, axis: .vertical)
                                .focused($focusedDhikrID, equals: dhikr.id)
                                // Typing only debounces the save; the
                                // full reschedule happens once the
                                // user pauses / finishes editing.
                                .onChange(of: dhikr.text) { _, _ in
                                    scheduleCustomSave()
                                }
                                .onSubmit { saveCustom() }
                            }
                            HStack {
                                Toggle("مفعّل", isOn: $dhikr.enabled)
                                    .onChange(of: dhikr.enabled) { _, _ in saveCustom() }
                                Picker("كل", selection: $dhikr.intervalMinutes) {
                                    ForEach(SakinaNotify.customDhikrChoices, id: \.self) { m in
                                        Text(m < 60 ? "\(m) دقيقة"
                                             : m == 60 ? "ساعة"
                                             : m == 90 ? "ساعة ونصف"
                                             : "\(m / 60) ساعات").tag(m)
                                    }
                                }
                                .onChange(of: dhikr.intervalMinutes) { _, _ in saveCustom() }
                            }
                            HStack {
                                Button("اسمع الذكر") {
                                    if dhikr.preset != nil {
                                        DhikrSpeaker.shared.playPreset(dhikr.preset)
                                    } else {
                                        DhikrSpeaker.shared.speak(dhikr.text)
                                    }
                                }
                                Spacer()
                                Button("حذف", role: .destructive) {
                                    customAdhkar.removeAll { $0.id == dhikr.id }
                                    saveCustom()
                                }
                            }
                        }
                    }
                    Menu("إضافة ذكر جاهز") {
                        ForEach(SakinaNotify.presetAdhkar, id: \.key) { p in
                            Button(p.text) {
                                guard customAdhkar.count
                                    < CustomAdhkarSanitizer.limit else { return }
                                customAdhkar.append(.init(
                                    id: UUID().uuidString, text: p.text,
                                    intervalMinutes: 60, enabled: true,
                                    preset: p.key))
                                saveCustom()
                            }
                        }
                    }
                    .disabled(customAdhkar.count
                              >= CustomAdhkarSanitizer.limit)
                    Button("إضافة ذكر") {
                        guard customAdhkar.count
                            < CustomAdhkarSanitizer.limit else { return }
                        customAdhkar.append(.init(
                            id: UUID().uuidString, text: "",
                            intervalMinutes: 60, enabled: true))
                    }
                    .disabled(customAdhkar.count
                              >= CustomAdhkarSanitizer.limit)
                } header: {
                    Text("أذكاري المخصصة (\(customAdhkar.count)/\(CustomAdhkarSanitizer.limit))")
                } footer: {
                    Text(customAdhkar.count >= CustomAdhkarSanitizer.limit
                         ? "وصلت للحد الأقصى: \(CustomAdhkarSanitizer.limit) ذكرًا. احذف ذكرًا عشان تضيف غيره."
                         : "تقدر تضيف لحد \(CustomAdhkarSanitizer.limit) ذكرًا مخصصًا.")
                }
                .onChange(of: focusedDhikrID) { old, new in
                    // Finished editing a dhikr: commit now instead of
                    // waiting for the typing debounce.
                    if old != nil, old != new { saveCustom() }
                }
                .onDisappear {
                    // Leaving settings mid-edit still commits the text.
                    if customSaveTask != nil { saveCustom() }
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
                    Button("تجربة صوت الأذكار (بعد ٥ ثواني)") {
                        PrayerScheduler.requestAuthorization { _ in
                            PrayerScheduler.testAdhkar()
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

import SwiftUI
import CoreLocation
import WebKit
import UserNotifications
import WidgetKit
import AVFoundation
import BackgroundTasks
import AuthenticationServices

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
    /// In-page scheduled salawat plays the chosen voice file.
    func playSalawat() {
        guard let url = Bundle.main.url(
            forResource: SakinaNotify.salawatSoundName,
            withExtension: nil) else { return }
        let session = AVAudioSession.sharedInstance()
        if savedSession == nil {
            savedSession = (session.category, session.mode,
                            session.categoryOptions)
        }
        try? session.setCategory(.playback, mode: .spokenAudio,
                                 options: [.duckOthers])
        try? session.setActive(true)
        synth.stopSpeaking(at: .immediate)
        player = try? AVAudioPlayer(contentsOf: url)
        player?.delegate = self
        player?.play()
    }
    func speak(_ text: String) {
        let t = String(text.trimmingCharacters(
            in: .whitespacesAndNewlines).prefix(1000))
        guard !t.isEmpty else { return }
        player?.stop(); player = nil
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
/// customDhikrCategory itself is declared once in
/// Shared/SakinaShared.swift (compiled into this target too), where
/// scheduleCustomAdhkar stamps it on the pending requests.
extension PrayerScheduler {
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
    static func scheduleAllKeepingCategories(
        completion: (() -> Void)? = nil) {
        scheduleAll {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
                registerCategoriesWithDhikr()
                completion?()
            }
        }
    }
}

final class AppDelegate: NSObject, UIApplicationDelegate,
                         UNUserNotificationCenterDelegate {
    /// Daily background refresh that renews the adhan schedule, so
    /// it no longer dies 5–7 days after the last app open (audit
    /// C2). Must match BGTaskSchedulerPermittedIdentifiers and the
    /// fetch background mode in project.yml.
    static let refreshTaskID = "org.neocities.alsakina.sakina.refresh"

    func application(_ app: UIApplication, didFinishLaunchingWithOptions o: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        // Keep the launch path minimal: schedule only after the first
        // frame, so nothing here can take the app down before it opens.
        // Without a delegate, iOS silently swallows notifications
        // (no banner, NO SOUND) while Sakina is in the foreground —
        // adhan/salawat/test appeared to do nothing when the app was
        // open. willPresent below fixes that.
        UNUserNotificationCenter.current().delegate = self
        // «تم» action on task/adhkar/adhan/salawat notifications.
        PrayerScheduler.registerCategoriesWithDhikr()
        // Background refresh must be registered before launch ends.
        BGTaskScheduler.shared.register(
            forTaskWithIdentifier: Self.refreshTaskID, using: nil) {
            [weak self] task in
            self?.handleBackgroundRefresh(task)
        }
        Self.scheduleBackgroundRefresh()
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
            // NO automatic permission prompt at launch (audit high
            // 20): an early unexplained prompt gets denied forever.
            // Permission is requested only when the user explicitly
            // enables a reminder or taps a test button. If already
            // authorized, renew the schedule as before.
            UNUserNotificationCenter.current()
                .getNotificationSettings { settings in
                    switch settings.authorizationStatus {
                    case .authorized, .provisional, .ephemeral:
                        PrayerScheduler.scheduleAllKeepingCategories()
                    default:
                        break
                    }
                }
        }
        return true
    }

    func applicationDidEnterBackground(_ app: UIApplication) {
        Self.scheduleBackgroundRefresh()
    }

    /// Ask iOS for a refresh roughly a day out. BGAppRefreshTask is
    /// discretionary (and never runs after a force-quit), so this is
    /// paired with the horizon-warning notification in
    /// PrayerScheduler: whichever path can run, the adhan renews or
    /// the user is told to open Sakina before it stops.
    static func scheduleBackgroundRefresh() {
        let request = BGAppRefreshTaskRequest(identifier: refreshTaskID)
        request.earliestBeginDate = Date().addingTimeInterval(20 * 3600)
        try? BGTaskScheduler.shared.submit(request)
    }

    private func handleBackgroundRefresh(_ task: BGTask) {
        // Chain the next daily refresh first, whatever happens below.
        Self.scheduleBackgroundRefresh()
        // setTaskCompleted must be called exactly once, including
        // from the expiration handler racing the schedule completion.
        let lock = NSLock()
        var completed = false
        func complete(_ success: Bool) {
            lock.lock()
            if completed { lock.unlock(); return }
            completed = true
            lock.unlock()
            task.setTaskCompleted(success: success)
        }
        task.expirationHandler = { complete(false) }
        // scheduleAll itself no-ops when notifications are not
        // authorized, and timings are cache-first, so this fits the
        // background budget. Categories re-register inside.
        PrayerScheduler.scheduleAllKeepingCategories {
            SakinaWidgetKinds.reloadPrayer()
            complete(true)
        }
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
        // scheduleAll has a real completion now: hold the background
        // slot until the reschedule actually lands (the old polling
        // settle-wait could finish before a slow timings fetch).
        PrayerScheduler.scheduleAllKeepingCategories {
            SakinaWidgetKinds.reloadTasks()
            completionHandler()
        }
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
                    // Main-frame site failure (offline, HTTP error):
                    // the splash's failed state IS the offline
                    // screen, with retry — whether it is the first
                    // load or a later navigation. The coordinator
                    // only reports main-frame site failures here, so
                    // a subresource or external-auth failure never
                    // covers a working page.
                    splashPhase = .failed
                })
            .ignoresSafeArea()
            // Scheduling happens once, deferred, from AppDelegate —
            // not again here on the appearance path.
            .onAppear {
                // Refresh widgets with the latest shared state, but
                // at most every 15 minutes: every appearance used to
                // burn the widget refresh budget.
                let key = "sakina-last-widget-reload"
                let last = UserDefaults.standard.double(forKey: key)
                if Date().timeIntervalSince1970 - last > 900 {
                    UserDefaults.standard.set(
                        Date().timeIntervalSince1970, forKey: key)
                    SakinaWidgetKinds.reload(
                        SakinaWidgetKinds.prayer
                            + [SakinaWidgetKinds.todayTasks])
                }
            }
            .onDisappear { UIApplication.shared.isIdleTimerDisabled = false }
            .onOpenURL { url in
                // sakina:// is callable by any app: only the known
                // widget actions are honoured, nothing else.
                guard url.scheme == "sakina" else { return }
                // Adhan settings are native (per-prayer + adhkar toggles);
                // every other widget tap runs in the page, preserving the
                // silent-open rule (the tap is the explicit press).
                if url.host == "adhan" { showNotifySettings = true }
                else if let host = url.host,
                        ["resume", "playpause", "next", "prev",
                         "shuffle", "repeat", "prayer"].contains(host) {
                    pendingAction = host
                }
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
        // Capability marker the page reads before first paint to pick
        // the shared-prayer / system-Google / native-sleep flows.
        // Frozen, official origin only, set at document start so no
        // page script can race or forge it.
        cfg.userContentController.addUserScript(WKUserScript(source: """
            if (location.origin === 'https://alsakina.neocities.org')
              Object.defineProperty(window,'__sakinaCapabilities',{
                value:Object.freeze({sharedPrayer:true,systemGoogle:true,nativeSleep:true,previewAdhan:true})});
            """, injectionTime: .atDocumentStart, forMainFrameOnly: true))
        cfg.userContentController.addUserScript(WKUserScript(
            source: Coordinator.bridgeJS, injectionTime: .atDocumentEnd,
            forMainFrameOnly: true))
        cfg.mediaTypesRequiringUserActionForPlayback = []
        let wv = WKWebView(frame: .zero, configuration: cfg)
        wv.allowsBackForwardNavigationGestures = true
        wv.navigationDelegate = context.coordinator
        // target=_blank / window.open go through the coordinator's
        // navigation policy instead of dying silently.
        wv.uiDelegate = context.coordinator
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
                // Splash/offline retry: fresh load of the home page.
                context.coordinator.resetForReload()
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
        coordinator.cancelWakeLock()
        coordinator.stopPreview()
        uiView.stopLoading()
        uiView.navigationDelegate = nil
        uiView.uiDelegate = nil
        uiView.configuration.userContentController
            .removeScriptMessageHandler(forName: "sakinaNative")
    }

    final class Coordinator: NSObject, WKNavigationDelegate, WKUIDelegate,
                             WKScriptMessageHandler,
                             CLLocationManagerDelegate,
                             AVAudioPlayerDelegate,
                             ASWebAuthenticationPresentationContextProviding {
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
        function applySavedLocation(){
          if(!nativeState||!nativeState.location)return;
          var loc=nativeState.location;
          try{document.dispatchEvent(new CustomEvent('sakina-location',
            {detail:{latitude:loc.lat,longitude:loc.lng,accuracy:0,zone:loc.zone}}));}catch(e){}
        }
        // Built once, then updated in place by key: an incoming
        // snapshot must never replace this subtree (rebuilding
        // its HTML dropped focus and reset the control under
        // the user's finger) and never touches the page's active
        // prayer tab, scroll position, or focus.
        var nativeControls=null;
        function buildNativeControls(){
          var card=document.getElementById('proto-prayer-card')||
                   document.getElementById('prayer-card')||document.body;
          var el=document.getElementById('sakina-native-controls');
          if(!el){el=document.createElement('div');el.id='sakina-native-controls';
            el.className='proto-card';
            if(card===document.body)document.body.appendChild(el);
            else card.parentNode.insertBefore(el,card.nextSibling);}
          // One-time build of this element; every later snapshot
          // only updates the keyed fields kept in refs.
          el.replaceChildren();
          var refs={root:el,toggles:{},buttons:{}};
          var title=document.createElement('h2');
          title.textContent='الأذان والأذكار';
          el.appendChild(title);
          function addRow(label){
            var rowEl=document.createElement('label');
            rowEl.style.cssText='display:flex;align-items:center;justify-content:space-between;gap:.6rem;padding:.45rem 0;border-bottom:1px solid rgba(128,128,128,.18)';
            var span=document.createElement('span');
            span.textContent=label;
            rowEl.appendChild(span);
            el.appendChild(rowEl);
            return rowEl;
          }
          function addToggle(key,label){
            var inp=document.createElement('input');
            inp.type='checkbox';
            inp.dataset.native=key;
            inp.style.cssText='width:1.35rem;height:1.35rem;accent-color:#0b6b4f';
            inp.addEventListener('change',function(){
              postNative({type:'nativeSetting',key:key,value:inp.checked});});
            addRow(label).appendChild(inp);
            refs.toggles[key]=inp;
          }
          addToggle('adhanMaster','بث الأذان وقت كل صلاة');
          [['Fajr','الفجر'],['Dhuhr','الظهر'],['Asr','العصر'],
           ['Maghrib','المغرب'],['Isha','العشاء']].forEach(function(pr){
            addToggle('adhan-'+pr[0],'أذان '+pr[1]);});
          addToggle('todayTasksReminders','تذكيرات مهام اليوم');
          // Adhkar rows live in Sakina's own adhkar card (web), which
          // syncs adhkar-morning/evening + times to native; duplicating
          // them here showed two adhkar cards.
          // v235: salawat timing lives in the schedule card only.
          var sel=document.createElement('select');
          sel.dataset.nativeSelect='salawatVoice';
          [[1,'الصوت الحالي'],[2,'صوت هادئ'],[3,'صوت دافئ'],[4,'صوت عميق']]
            .forEach(function(o){
              var opt=document.createElement('option');
              opt.value=String(o[0]);opt.textContent=o[1];
              sel.appendChild(opt);});
          sel.addEventListener('change',function(){
            postNative({type:'nativeSetting',key:'salawatVoice',
                        value:parseInt(sel.value,10)});});
          addRow('صوت الصلاة على النبي').appendChild(sel);
          refs.salawatVoice=sel;
          var btnRow=document.createElement('div');
          btnRow.style.cssText='display:flex;gap:.5rem;flex-wrap:wrap;margin-top:.7rem';
          function addButton(key,label){
            var btn=document.createElement('button');
            btn.className='proto-chip';
            btn.dataset.nativeBtn=key;
            btn.textContent=label;
            btn.addEventListener('click',function(){
              if(key==='location')window.__sakinaRequestLocation();
              else postNative({type:key});});
            btnRow.appendChild(btn);
            refs.buttons[key]=btn;
          }
          addButton('location','📍 تحديد موقعي');
          addButton('testAdhan','تجربة الأذان');
          addButton('testSalawat','تجربة الصلاة على النبي');
          addButton('testPrePrayer','تجربة تنبيه قبل الصلاة');
          el.appendChild(btnRow);
          function addNote(color){
            var note=document.createElement('p');
            note.className='proto-small';
            note.hidden=true;
            if(color)note.style.color=color;
            el.appendChild(note);
            return note;
          }
          refs.salawatNext=addNote(null);
          refs.notifyWarn=addNote('#b3261e');
          refs.notifyHint=addNote(null);
          // A snapshot that arrived while a field was focused
          // skipped that field; resync it once focus leaves.
          el.addEventListener('focusout',function(){
            setTimeout(function(){
              if(!el.contains(document.activeElement))
                renderNativeControls();
            },0);});
          nativeControls=refs;
          return refs;
        }
        function setToggle(refs,key,on){
          var inp=refs.toggles[key];
          // Never fight the control the user is touching.
          if(!inp||document.activeElement===inp)return;
          var v=on===true;
          if(inp.checked!==v)inp.checked=v;
        }
        function setNote(note,text){
          if(!note)return;
          if(text){
            if(note.textContent!==text)note.textContent=text;
            note.hidden=false;
          }else note.hidden=true;
        }
        function renderNativeControls(){
          if(!nativeState)return;
          var refs=nativeControls;
          if(!refs||!refs.root.isConnected||
             document.getElementById('sakina-native-controls')!==refs.root)
            refs=buildNativeControls();
          var st=nativeState;
          setToggle(refs,'adhanMaster',st.adhanMaster);
          ['Fajr','Dhuhr','Asr','Maghrib','Isha'].forEach(function(k){
            setToggle(refs,'adhan-'+k,st.adhan?st.adhan[k]:false);});
          setToggle(refs,'todayTasksReminders',
                    st.todayTasksReminders===true);
          var sel=refs.salawatVoice;
          if(sel&&document.activeElement!==sel){
            var v=String(st.salawatVoice||1);
            if(sel.value!==v)sel.value=v;
          }
          var locBtn=refs.buttons.location;
          if(locBtn){
            var label='📍 '+(st.location?
              ('موقعك: '+(st.location.city||'محفوظ')):'تحديد موقعي');
            if(locBtn.textContent!==label)locBtn.textContent=label;
          }
          setNote(refs.salawatNext,(st.salawat>0&&st.salawatNext)?
            'التذكير الجاي بالصلاة على النبي الساعة '+
            new Date(st.salawatNext*1000).toLocaleTimeString('ar-EG',
              {hour:'numeric',minute:'2-digit',hour12:true}):'');
          setNote(refs.notifyWarn,
            (st.notifyStatus==='denied'||st.notifyStatus==='soundOff')?
            'إشعارات سكينة مقفولة من إعدادات الآيفون، فالأذان والصلاة على النبي مش هيوصلوا. فعّلها من الإعدادات ← الإشعارات ← Sakina.':'');
          setNote(refs.notifyHint,st.notifyStatus==='notDetermined'?
            'فعّل الأذان أو أي تذكير، أو دوس «تجربة الأذان»، عشان الآيفون يطلب إذن الإشعارات.':'');
        }
        // Prayer nav icon same visual size as its neighbours.
        var stl=document.createElement('style');
        stl.textContent='#bottom-nav [data-nav="prayer"] svg,#bottom-nav [data-nav="proto-prayer"] svg{width:26px!important;height:26px!important}';
        document.head.appendChild(stl);
        // Prayer settings/times go through the sharedPrayer bridge
        // (one PrayerContext for app+widget+notifications); the old
        // prayerSettings sync is gone so a cached page cannot split
        // the times. Leaving/hiding ends any reading wake lock; the
        // page re-requests it when reading actually resumes.
        document.addEventListener('visibilitychange',function(){
          if(document.hidden)postNative({type:'wakeLock',value:false});});
        window.addEventListener('pagehide',function(){
          postNative({type:'wakeLock',value:false});});
        window.addEventListener('beforeunload',function(){
          postNative({type:'wakeLock',value:false});});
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
        // MARK: Bridge input validation (audit C3)
        //
        // Every value from the page is untrusted, even from our own
        // site (a compromised page must not crash or DoS the app):
        // numbers must be finite and in range, strings and lists are
        // capped, booleans must be real booleans. Anything invalid
        // is rejected or clamped here, centrally, before it can
        // reach UserDefaults, the widget, or a notification trigger.
        enum BridgeInput {
            static func bool(_ v: Any?) -> Bool? {
                guard let v, CFGetTypeID(v as CFTypeRef)
                        == CFBooleanGetTypeID() else { return nil }
                return v as? Bool
            }
            static func double(_ v: Any?,
                               in range: ClosedRange<Double>) -> Double? {
                guard let n = v as? NSNumber,
                      CFGetTypeID(n as CFTypeRef) != CFBooleanGetTypeID(),
                      n.doubleValue.isFinite,
                      range.contains(n.doubleValue) else { return nil }
                return n.doubleValue
            }
            static func int(_ v: Any?,
                            in range: ClosedRange<Int>) -> Int? {
                guard let d = double(v, in: Double(range.lowerBound)
                                        ... Double(range.upperBound))
                else { return nil }
                return Int(d)
            }
            static func string(_ v: Any?, max: Int) -> String? {
                guard let str = v as? String else { return nil }
                return String(str.prefix(max))
            }
            static func stringList(_ v: Any?, maxCount: Int,
                                   maxLength: Int) -> [String] {
                guard let raw = v as? [Any] else { return [] }
                return raw.prefix(maxCount).compactMap {
                    string($0, max: maxLength)
                }
            }
            static func queue(_ v: Any?) -> [SakinaTrack] {
                guard let raw = v as? [Any] else { return [] }
                return raw.prefix(SakinaState.maxQueueCount)
                    .compactMap { item -> SakinaTrack? in
                        guard let item = item as? [String: Any],
                              let url = string(item["url"], max: 2048),
                              Coordinator.isWebURL(url)
                        else { return nil }
                        return SakinaTrack(
                            title: string(item["title"], max: 300)
                                ?? "سكينة",
                            reciter: string(item["reciter"], max: 200)
                                ?? "",
                            url: url, artwork: nil)
                    }
            }
        }

        func userContentController(_ c: WKUserContentController,
                                   didReceive message: WKScriptMessage) {
            guard message.frameInfo.isMainFrame,
                  message.frameInfo.request.url?.scheme == "https",
                  message.frameInfo.request.url?.host
                    == "alsakina.neocities.org",
                  let b = message.body as? [String: Any],
                  b.count <= 32 else { return }
            switch BridgeInput.string(b["type"], max: 64) {
            case "wakeLock":
                setWakeLock(BridgeInput.bool(b["value"]) ?? false)
                return
            case "requestLocation":
                requestNativeLocation(); return
            case "getNativeState":
                pushNativeState(); return
            case "sharedPrayer":
                prayerRequest(b); return
            case "systemGoogleLogin":
                beginGoogleLogin(b["url"] as? String)
                return
            case "googleSignIn":
                // Explicit sign-in tap in the page: run OAuth in
                // ASWebAuthenticationSession (Google blocks embedded
                // WKWebView user agents). Inert until the page sends
                // this with a Supabase authorize URL and Supabase
                // allows the sakina://auth-callback redirect.
                if let raw = BridgeInput.string(b["url"], max: 4096) {
                    startGoogleSignIn(raw)
                }
                return
            case "testAdhan":
                PrayerScheduler.requestAuthorization { _ in
                    PrayerScheduler.testAdhan()
                }
                return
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
                guard let key = BridgeInput.string(b["key"], max: 64),
                      !key.isEmpty else { return }
                applyNativeSetting(
                    key: key, value: b["value"],
                    requestId: validatedRequestId(b["requestId"]))
                return
            case "previewAdhan":
                previewAdhan(
                    voiceId: BridgeInput.string(b["voiceId"], max: 64),
                    requestId: validatedRequestId(b["requestId"]))
                return
            case "getPlaybackState":
                pushPlaybackState(); return
            case "syncQueue":
                // Page playlist -> native queue, so widget next/prev and
                // the in-app playlist are the same queue. Current track
                // and position are untouched.
                let q = BridgeInput.queue(b["queue"])
                if !q.isEmpty {
                    if q != SakinaState.queue { SakinaState.queue = q }
                    let idx = BridgeInput.int(
                        b["index"], in: 0...SakinaState.maxQueueCount) ?? 0
                    SakinaState.index = min(idx, q.count - 1)
                }
                return
            case "nativeControl":
                handleNativeControl(b); return
            default: break
            }
            // Playback sync (no type): while native owns playback the
            // page mirrors it; its paused web-audio sync must not
            // overwrite the live native state.
            if SakinaState.nativeActive { return }
            guard let url = BridgeInput.string(b["url"], max: 2048),
                  Coordinator.isWebURL(url),
                  let position = BridgeInput.double(
                    b["position"], in: 0...SakinaState.maxTrackSeconds),
                  let duration = BridgeInput.double(
                    b["duration"], in: 0...SakinaState.maxTrackSeconds)
            else { return }
            let artwork = BridgeInput.string(b["artwork"], max: 2048)
            let track = SakinaTrack(
                title: BridgeInput.string(b["title"], max: 300) ?? "سكينة",
                reciter: BridgeInput.string(b["reciter"], max: 200) ?? "",
                url: url,
                artwork: (artwork?.isEmpty == false
                    && URL(string: artwork ?? "")?.scheme == "https")
                    ? artwork : nil)
            let playing = BridgeInput.bool(b["playing"]) ?? false
            let changed = track.title != lastTitle || playing != lastPlaying
            lastTitle = track.title; lastPlaying = playing
            let webQueue = BridgeInput.queue(b["queue"])
            SakinaState.save(track: track,
                             queue: webQueue.isEmpty ? nil : webQueue,
                             position: position,
                             playing: playing,
                             duration: duration)
            if changed { SakinaWidgetKinds.reloadPlayer() }
        }
        static func isWebURL(_ value: String) -> Bool {
            guard value.count <= 2048, let url = URL(string: value)
            else { return false }
            return url.scheme == "https" || url.scheme == "http"
        }

        // MARK: Wake lock (capped)
        private var wakeLockWork: DispatchWorkItem?
        /// Reading wake lock with a hard 2-hour cap: a page that
        /// forgets to release it (or is compromised) cannot keep the
        /// screen on forever. Re-requesting resets the cap.
        func setWakeLock(_ on: Bool) {
            wakeLockWork?.cancel(); wakeLockWork = nil
            guard on, UIApplication.shared.applicationState == .active
            else {
                UIApplication.shared.isIdleTimerDisabled = false
                return
            }
            UIApplication.shared.isIdleTimerDisabled = true
            let work = DispatchWorkItem {
                UIApplication.shared.isIdleTimerDisabled = false
            }
            wakeLockWork = work
            DispatchQueue.main.asyncAfter(
                deadline: .now() + 2 * 3600, execute: work)
        }
        func cancelWakeLock() {
            wakeLockWork?.cancel(); wakeLockWork = nil
            UIApplication.shared.isIdleTimerDisabled = false
        }

        // MARK: Shared prayer context + system Google (1.2.4)

        private var prayerGeneration = 0
        private static func isOfficialPage(_ url: URL?) -> Bool {
            guard let url else { return false }
            return url.scheme == "https"
                && url.host == "alsakina.neocities.org"
                && (url.port == nil || url.port == 443)
                && url.user == nil && url.password == nil
        }
        private func callOfficialPage(_ function: String,
                                      value: [String: Any]) {
            guard let webView, Self.isOfficialPage(webView.url)
            else { return }
            webView.callAsyncJavaScript(
                "if (window.\(function)) window.\(function)(state)",
                arguments: ["state": value], in: nil, in: .page,
                completionHandler: nil)
        }

        /// The page's one prayer request: it sends its pick
        /// (manual city / gps / unset + method/school/pre), native
        /// stores the single PrayerContext and replies with the same
        /// timings the widget and notifications will use. No longer
        /// gated on the App Group (1.2.6): update() also writes the
        /// dual defaults + pasteboard sync channel, and
        /// PrayerContext.current falls back to loc-*/Rafha, so the
        /// widget fetches its own times either way.
        private func prayerRequest(_ b: [String: Any]) {
            guard let requestID = b["requestID"] as? String,
                  requestID.count <= 20,
                  let settings = b["settings"] as? [String: Any],
                  settings.count <= 16,
                  let source = BridgeInput.string(
                      settings["source"], max: 16),
                  ["manual", "gps", "unset"].contains(source)
            else { return }
            prayerGeneration += 1
            let generation = prayerGeneration
            func fail(_ reason: String) {
                callOfficialPage("__sakinaSharedPrayer", value: [
                    "requestID": requestID, "reason": reason])
            }
            let preRaw = BridgeInput.int(settings["pre"], in: 0...30) ?? 0
            let pre = SakinaNotify.prePrayerChoices.contains(preRaw)
                ? preRaw : 0
            let preChanged = SakinaNotify.prePrayerMinutes != pre
            let needsAuthorization = pre > 0
                && SakinaNotify.prePrayerMinutes == 0
            SakinaNotify.prePrayerMinutes = pre
            let method = BridgeInput.int(settings["method"], in: 0...20) ?? 4
            let school = BridgeInput.int(settings["school"], in: 0...1) ?? 0
            var context: PrayerContext?
            if source == "gps",
               let coordinate = SakinaLocation.coordinate {
                // Upgrade path: coords saved before loc-timezone
                // existed. Fall back to page/device zone and
                // backfill loc-timezone instead of failing.
                let tz = SakinaLocation.timeZoneID
                    ?? BridgeInput.string(settings["zone"], max: 64)
                    ?? TimeZone.current.identifier
                if SakinaLocation.timeZoneID == nil {
                    SakinaLocation.save(
                        latitude: coordinate.latitude,
                        longitude: coordinate.longitude,
                        city: SakinaLocation.city, zone: tz)
                }
                context = PrayerContext.make(
                    source: source, latitude: coordinate.latitude,
                    longitude: coordinate.longitude,
                    city: SakinaLocation.city ?? "موقعي الحالي",
                    zone: tz, method: method, school: school)
            } else if source == "manual",
                      let lat = BridgeInput.double(
                          settings["latitude"], in: -90...90),
                      let lon = BridgeInput.double(
                          settings["longitude"], in: -180...180),
                      let city = BridgeInput.string(
                          settings["city"], max: 100),
                      let zone = BridgeInput.string(
                          settings["zone"], max: 64) {
                context = PrayerContext.make(
                    source: source, latitude: lat, longitude: lon,
                    city: city, zone: zone,
                    method: method, school: school)
            }
            let changed: Bool
            if source == "unset" {
                PrayerContext.clear(); changed = true
            } else {
                changed = PrayerContext.update(context)
            }
            if changed || preChanged {
                SakinaWidgetKinds.reloadPrayer()
                if needsAuthorization {
                    PrayerScheduler.requestAuthorization { _ in
                        PrayerScheduler.scheduleAllKeepingCategories()
                    }
                } else {
                    PrayerScheduler.scheduleAllKeepingCategories()
                }
            }
            guard let context else {
                fail(source == "unset" ? "unset" : "location")
                return
            }
            let now = Date(), day = context.civilDate(now)
            let tomorrow = context.calendar.date(
                byAdding: .day, value: 1, to: now)
            let hadCache = PrayerScheduler.cachedTimings(
                date: now, context: context) != nil
            func row(_ key: String, _ raw: String,
                     _ date: Date) -> [String: Any]? {
                guard let stamp = context.prayerTime(raw, day: date)
                else { return nil }
                let time = String(raw.split(separator: " ").first ?? "")
                return ["key": key, "time": time,
                        "epoch": stamp.timeIntervalSince1970]
            }
            PrayerScheduler.fetchTimings(date: now, context: context) {
                [weak self] timings in
                func send(_ fajr: [String: Any]?) {
                    DispatchQueue.main.async {
                        guard let self,
                              self.prayerGeneration == generation,
                              PrayerContext.current == context
                        else { return }
                        guard let timings else { fail("network"); return }
                        let today = PrayerScheduler.orderedPrayerKeys
                            .compactMap { key in
                                timings[key].flatMap {
                                    row(key, $0, now)
                                }
                            }
                        var payload: [String: Any] = [
                            "requestID": requestID, "day": day,
                            "city": context.city, "zone": context.zone,
                            "today": today, "cached": hadCache]
                        if let fajr { payload["tomorrowFajr"] = fajr }
                        self.callOfficialPage(
                            "__sakinaSharedPrayer", value: payload)
                    }
                }
                guard timings != nil, let tomorrow else {
                    send(nil); return
                }
                PrayerScheduler.fetchTimings(date: tomorrow,
                                             context: context) { t in
                    send(t?["Fajr"].flatMap {
                        row("Fajr", $0, tomorrow)
                    })
                }
            }
        }

        /// System Google login (capabilities.systemGoogle): strict
        /// Supabase authorize URL only, PKCE S256, code handed back
        /// to the page via __sakinaNativeGoogleResult. The legacy
        /// googleSignIn flow below stays for older cached pages.
        private func beginGoogleLogin(_ text: String?) {
            guard authSession == nil else { return }
            guard let urlText = text, urlText.count < 4000,
                  let u = URLComponents(string: urlText),
                  u.scheme == "https",
                  u.host == "yxwfrcxnojaybskdtzvu.supabase.co",
                  u.port == nil, u.user == nil, u.password == nil,
                  u.fragment == nil,
                  u.path == "/auth/v1/authorize", let url = u.url
            else {
                callOfficialPage("__sakinaNativeGoogleResult", value: [:])
                return
            }
            let args = u.queryItems ?? []
            func value(_ key: String) -> String? {
                let matches = args.filter { $0.name == key }
                return matches.count == 1 ? matches[0].value : nil
            }
            guard value("provider") == "google",
                  value("redirect_to") == "sakina://auth-callback",
                  value("code_challenge_method")?.lowercased() == "s256",
                  let challenge = value("code_challenge"),
                  (43...128).contains(challenge.count)
            else {
                callOfficialPage("__sakinaNativeGoogleResult", value: [:])
                return
            }
            let session = ASWebAuthenticationSession(
                url: url, callbackURLScheme: "sakina") {
                [weak self] callback, _ in
                DispatchQueue.main.async {
                    guard let self else { return }
                    self.authSession = nil
                    var result: [String: Any] = [:]
                    if let callback,
                       let c = URLComponents(
                           url: callback, resolvingAgainstBaseURL: false),
                       c.scheme == "sakina", c.host == "auth-callback",
                       c.path.isEmpty, c.user == nil,
                       c.password == nil, c.port == nil,
                       c.fragment == nil {
                        let items = c.queryItems ?? []
                        let codes = items.filter { $0.name == "code" }
                        if !items.contains(where: { $0.name == "error" }),
                           codes.count == 1,
                           let code = codes[0].value, !code.isEmpty,
                           code.count < 1024 {
                            result["code"] = code
                        }
                    }
                    self.callOfficialPage(
                        "__sakinaNativeGoogleResult", value: result)
                }
            }
            session.presentationContextProvider = self
            session.prefersEphemeralWebBrowserSession = false
            authSession = session
            if !session.start() {
                authSession = nil
                callOfficialPage("__sakinaNativeGoogleResult", value: [:])
            }
        }

        // MARK: Google sign-in via ASWebAuthenticationSession
        private var authSession: ASWebAuthenticationSession?
        /// Only a Supabase authorize URL for the Google provider may
        /// open the system auth sheet; the callback must come back
        /// on our own scheme and is handed to the page, which owns
        /// exchanging it (PKCE verifier lives in the page). Until
        /// the page adopts this and Supabase allows
        /// sakina://auth-callback, the in-page flow is untouched.
        func startGoogleSignIn(_ raw: String) {
            guard let url = URL(string: raw), url.scheme == "https",
                  let host = url.host, host.hasSuffix(".supabase.co"),
                  url.path == "/auth/v1/authorize",
                  let comps = URLComponents(url: url,
                                            resolvingAgainstBaseURL: false),
                  comps.queryItems?.contains(where: {
                      $0.name == "provider" && $0.value == "google"
                  }) == true
            else { return }
            let session = ASWebAuthenticationSession(
                url: url, callbackURLScheme: "sakina") {
                [weak self] callback, _ in
                guard let self, let callback,
                      callback.scheme == "sakina",
                      callback.host == "auth-callback" else { return }
                self.webView?.callAsyncJavaScript(
                    "if (window.__sakinaAuthCallback) " +
                    "window.__sakinaAuthCallback(url)",
                    arguments: ["url": callback.absoluteString],
                    in: nil, in: .page, completionHandler: nil)
            }
            session.presentationContextProvider = self
            session.prefersEphemeralWebBrowserSession = false
            authSession = session
            session.start()
        }
        func presentationAnchor(
            for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
            webView?.window
                ?? UIApplication.shared.connectedScenes
                    .compactMap { $0 as? UIWindowScene }
                    .first?.windows.first
                ?? ASPresentationAnchor()
        }

        var parent: WebView
        weak var webView: WKWebView?
        var pageLoaded = false
        var lastReloadToken = 0
        /// Offline/splash retry: the next load must re-report
        /// readiness, or the retry screen would never leave.
        func resetForReload() {
            pageLoaded = false
            readyReported = false
            cancelWakeLock()
        }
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
        @objc private func appBackgrounded() { cancelWakeLock() }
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
            // The page may still be booting (cold open from the
            // widget) when the first push lands, before its
            // __sakinaNativePlayback handler exists — push once more
            // shortly after so the mini player always appears.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.7) {
                [weak self] in
                self?.pushPlaybackState()
                self?.pushNativeState()
            }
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
            // Reject invalid fixes: non-finite/out-of-range
            // coordinates or a negative/absurd accuracy radius.
            guard let loc = locations.last,
                  loc.coordinate.latitude.isFinite,
                  loc.coordinate.longitude.isFinite,
                  (-90...90).contains(loc.coordinate.latitude),
                  (-180...180).contains(loc.coordinate.longitude),
                  loc.horizontalAccuracy >= 0,
                  loc.horizontalAccuracy <= 10_000 else {
                if locationPending {
                    locationPending = false
                    sendLocationError(code: 2, message:
                        "ما قدرتش أحدد موقعك، اختر مدينة يدويًا")
                }
                return
            }
            locationPending = false
            // Rounded (~11 m) before it is stored or handed to the
            // page; prayer times need nowhere near GPS precision.
            let lat = SakinaLocation.rounded(loc.coordinate.latitude)
            let lng = SakinaLocation.rounded(loc.coordinate.longitude)
            SakinaLocation.save(latitude: lat, longitude: lng)
            // Adhan schedule + widgets now follow the user's real city.
            PrayerScheduler.scheduleAllKeepingCategories()
            SakinaWidgetKinds.reloadPrayer()
            pushNativeState()
            CLGeocoder().reverseGeocodeLocation(loc) { [weak self] places, _ in
                guard let place = places?.first,
                      let timezone = place.timeZone,
                      let latest = SakinaLocation.coordinate,
                      latest.latitude == lat,
                      latest.longitude == lng else { return }
                // City + loc-timezone: the zone the gps
                // PrayerContext is built from on the next
                // sharedPrayer request.
                SakinaLocation.save(latitude: lat, longitude: lng,
                                    city: place.locality,
                                    zone: timezone.identifier)
                self?.pushNativeState()
            }
            let acc = max(loc.horizontalAccuracy, 0)
            webView?.callAsyncJavaScript(
                "if (window.__sakinaLocationResult) " +
                "window.__sakinaLocationResult(lat, lng, acc)",
                arguments: ["lat": lat, "lng": lng, "acc": acc],
                in: nil, in: .page, completionHandler: nil)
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
                in: nil, in: .page, completionHandler: nil)
        }

        /// Full persisted native state for the in-page controls card.
        private var nativeStateGeneration = 0
        private var lastNativeStateJSON = ""
        func pushNativeState() {
            nativeStateGeneration += 1
            let generation = nativeStateGeneration
            // Alternate sync channel (1.2.6): every push republishes
            // tasks + prayer context to the named pasteboard, so
            // the widget timeline merges the newest state even when
            // the App Group does not open in its process. Identical
            // re-publishes write nothing.
            SakinaPasteboardSync.publishCurrent()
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
                "adhkarSchedule": SakinaNotify.adhkarScheduleJSON,
                "prePrayerMinutes": SakinaNotify.prePrayerMinutes,
                "todayTasksReminders": SakinaNotify.todayTasksReminders,
                "groupDiagnostics": SakinaShared.groupDiagnostics,
                "prayerMethod": SakinaLocation.prayerMethod,
                "prayerSchool": SakinaLocation.prayerSchool,
                // False if the chosen muezzin's .caf is not bundled;
                // scheduling then logs and skips instead of silently
                // substituting another voice (adhan.caf).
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
                                     "city": SakinaLocation.city ?? "",
                                     "zone": SakinaLocation.timeZoneID ?? ""]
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
                    let json = (try? JSONSerialization.data(
                        withJSONObject: enriched, options: [.sortedKeys]))
                        .flatMap { String(data: $0, encoding: .utf8) } ?? ""
                    if json == self.lastNativeStateJSON { return }
                    self.lastNativeStateJSON = json
                    self.callOfficialPage("__sakinaNativeState",
                                          value: enriched)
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
        /// Optional correlation id the page attaches to a
        /// nativeSetting / previewAdhan request so it can match
        /// the ack/result to its tap. String or finite number;
        /// anything else is dropped (ack still sent, id null).
        private func validatedRequestId(_ v: Any?) -> Any? {
            if let s = v as? String {
                return s.count <= 128 ? s : nil
            }
            if let n = v as? NSNumber,
               CFGetTypeID(n as CFTypeRef) != CFBooleanGetTypeID(),
               n.doubleValue.isFinite {
                return n
            }
            return nil
        }
        /// Explicit reply to the page via evaluateJavaScript:
        /// window.<name>(payload). The payload is JSON-encoded
        /// twice so no value in it can break out of the JS string
        /// literal; official origin only, like every native push.
        private func callPageFunction(_ name: String,
                                      payload: [String: Any]) {
            guard let webView, Self.isOfficialPage(webView.url),
                  let data = try? JSONSerialization.data(
                      withJSONObject: payload),
                  let json = String(data: data, encoding: .utf8),
                  let literalData = try? JSONSerialization.data(
                      withJSONObject: [json]),
                  let literal = String(data: literalData,
                                       encoding: .utf8)
            else { return }
            // literal is ["<json>"]; stripping the brackets leaves
            // a safely quoted JS string literal.
            let jsString = String(literal.dropFirst().dropLast())
            webView.evaluateJavaScript(
                "if (window.\(name)) " +
                "window.\(name)(JSON.parse(\(jsString)))",
                completionHandler: nil)
        }
        /// Setting ack: the value actually saved (re-read from the
        /// shared suite by the caller), sent even when the request
        /// changed nothing — silence used to leave the page
        /// guessing whether native had accepted its value.
        private func sendSettingAck(requestId: Any?, key: String,
                                    value: Any) {
            callPageFunction("__sakinaSettingAck", payload: [
                "requestId": requestId ?? NSNull(),
                "key": key, "value": value])
        }
        private func sendSettingError(requestId: Any?, key: String,
                                      error: String) {
            callPageFunction("__sakinaSettingAck", payload: [
                "requestId": requestId ?? NSNull(),
                "key": key, "error": error])
        }

        // MARK: Instant adhan preview (previewAdhan capability)
        //
        // Plays the bundled adhan-<voiceId>.caf right now with a
        // retained AVAudioPlayer. Deliberately NOT
        // PrayerScheduler.testAdhan(): that schedules a
        // notification 5s out, which is a delivery test, not a
        // preview, and stacking taps queued notifications.
        private var previewPlayer: AVAudioPlayer?
        func stopPreview() {
            previewPlayer?.stop()
            previewPlayer = nil
        }
        private func previewAdhan(voiceId: String?,
                                  requestId: Any?) {
            func reply(status: String, error: String?) {
                var payload: [String: Any] = [
                    "voiceId": voiceId ?? "",
                    "status": status,
                    "playing": status == "playing",
                    "ok": status == "playing",
                ]
                if let error { payload["error"] = error }
                if let requestId { payload["requestId"] = requestId }
                callPageFunction("__sakinaPreviewResult",
                                 payload: payload)
            }
            guard let voiceId,
                  SakinaNotify.adhanVoices.contains(voiceId)
            else { reply(status: "error", error: "invalid-voice"); return }
            guard let url = Bundle.main.url(
                forResource: "adhan-\(voiceId)", withExtension: "caf")
            else {
                NSLog("[Sakina] preview adhan-%@.caf missing from bundle",
                      voiceId as NSString)
                reply(status: "error", error: "sound-missing")
                return
            }
            // A new preview replaces the previous one.
            stopPreview()
            let session = AVAudioSession.sharedInstance()
            try? session.setCategory(.playback, mode: .default,
                                     options: [.duckOthers])
            try? session.setActive(true)
            do {
                let player = try AVAudioPlayer(contentsOf: url)
                player.delegate = self
                player.prepareToPlay()
                previewPlayer = player
                guard player.play() else {
                    previewPlayer = nil
                    reply(status: "error", error: "playback-failed")
                    return
                }
            } catch {
                previewPlayer = nil
                reply(status: "error", error: "playback-failed")
                return
            }
            reply(status: "playing", error: nil)
        }
        func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer,
                                         successfully flag: Bool) {
            if previewPlayer === player { previewPlayer = nil }
            // Un-duck other audio, unless native recitation is
            // live under this session.
            if !SakinaState.isPlaying {
                try? AVAudioSession.sharedInstance().setActive(
                    false, options: [.notifyOthersOnDeactivation])
            }
        }
        func audioPlayerDecodeErrorDidOccur(_ player: AVAudioPlayer,
                                            error: Error?) {
            if previewPlayer === player { previewPlayer = nil }
        }

        func applyNativeSetting(key: String, value: Any?,
                                requestId: Any? = nil) {
            // Permission is requested only when this call *changes* a
            // reminder from off to on — an explicit user enable. The
            // page re-syncs identical settings on every load; that
            // must never prompt (audit high 20).
            var needsAuthorization = false
            switch key {
            case "adhanMaster":
                guard let on = BridgeInput.bool(value) else { return }
                if on, !SakinaNotify.adhanMaster {
                    needsAuthorization = true
                }
                SakinaNotify.adhanMaster = on
            case "adhanMuezzin":
                // Single owner: native validates the voice against
                // the 13 bundled ids, saves it to the shared suite,
                // re-reads it, and acks the saved value even when
                // unchanged. An invalid id is rejected with an
                // error ack and the saved voice is left alone
                // (the old path silently cleared it). Empty/null
                // is an explicit clear.
                let requested: String?
                if let value, !(value is NSNull) {
                    guard let raw = BridgeInput.string(value, max: 64),
                          raw.isEmpty
                            || SakinaNotify.adhanVoices.contains(raw)
                    else {
                        sendSettingError(requestId: requestId, key: key,
                                         error: "invalid-voice")
                        return
                    }
                    requested = raw.isEmpty ? nil : raw
                } else {
                    requested = nil
                }
                if let requested,
                   Bundle.main.url(forResource: "adhan-\(requested)",
                                   withExtension: "caf") == nil {
                    // Valid id, missing clip: refuse rather than
                    // save a voice notifications cannot play (and
                    // never fall back to another muezzin silently).
                    NSLog("[Sakina] adhan-%@.caf missing from bundle; "
                          + "keeping saved voice %@",
                          requested as NSString,
                          (SakinaNotify.adhanMuezzin ?? "none")
                              as NSString)
                    sendSettingError(requestId: requestId, key: key,
                                     error: "sound-missing")
                    return
                }
                let changed = SakinaNotify.adhanMuezzin != requested
                SakinaNotify.adhanMuezzin = requested
                sendSettingAck(requestId: requestId, key: key,
                               value: SakinaNotify.adhanMuezzin ?? "")
                if !changed { return }
            case "adhkar-morning", "adhkar-evening":
                guard let on = BridgeInput.bool(value) else { return }
                let kind = key.hasSuffix("morning") ? "morning" : "evening"
                if on, !SakinaNotify.adhkarOn(kind) {
                    needsAuthorization = true
                }
                SakinaNotify.setAdhkar(kind, on)
            case "adhkarTime-morning", "adhkarTime-evening":
                let kind = key.hasSuffix("morning") ? "morning" : "evening"
                let parts = (BridgeInput.string(value, max: 8) ?? "")
                    .split(separator: ":").compactMap { Int($0) }
                if parts.count == 2, (0...23).contains(parts[0]),
                   (0...59).contains(parts[1]) {
                    SakinaNotify.setAdhkarTime(kind, hour: parts[0],
                                               minute: parts[1])
                }
            case "salawat":
                guard let v = BridgeInput.int(value, in: 0...180),
                      SakinaNotify.salawatChoices.contains(v)
                else { return }
                if v > 0, SakinaNotify.salawatInterval == 0 {
                    needsAuthorization = true
                }
                SakinaNotify.salawatInterval = v
            case "prePrayerMinutes":
                guard let v = BridgeInput.int(value, in: 0...30),
                      SakinaNotify.prePrayerChoices.contains(v)
                else { return }
                if v > 0, SakinaNotify.prePrayerMinutes == 0 {
                    needsAuthorization = true
                }
                SakinaNotify.prePrayerMinutes = v
                // Mirror back into the page setting so both stay one value.
                mirrorPrePrayerToPage()
            case "prayerSettings":
                // Older cached site: do not let its separate
                // calculation overwrite the shared PrayerContext.
                return
            case "todayTasksReminders":
                // Same ack model as adhanMuezzin: validate, save
                // to the shared suite, re-read, ack the saved
                // value even when unchanged; reject non-booleans.
                guard let on = BridgeInput.bool(value) else {
                    sendSettingError(requestId: requestId, key: key,
                                     error: "invalid-boolean")
                    return
                }
                let changed = SakinaNotify.todayTasksReminders != on
                if on, changed {
                    needsAuthorization = true
                }
                SakinaNotify.todayTasksReminders = on
                sendSettingAck(requestId: requestId, key: key,
                               value: SakinaNotify.todayTasksReminders)
                if !changed { return }
            case "todayTasksDone":
                // Legacy page sync: union only — a page load must
                // never erase a widget/notification check.
                guard let v = BridgeInput.string(value, max: 500)
                else { return }
                let before = SakinaTodayTasks.load()
                SakinaTodayTasks.mergeLegacyDone(v)
                if SakinaTodayTasks.load() == before { return }
            case "todayTasksState":
                // Explicit full state from the page, last-write-wins
                // by millisecond timestamp (see SakinaTodayTasks).
                guard let o = value as? [String: Any], o.count <= 16,
                      let date = BridgeInput.string(o["date"], max: 10),
                      let salawat = BridgeInput.int(o["salawat"],
                                                    in: 0...1000),
                      let updatedAt = BridgeInput.double(
                        o["updatedAt"], in: 0...4_102_444_800_000)
                else { return }
                let before = SakinaTodayTasks.load()
                SakinaTodayTasks.applyWebState(
                    date: date,
                    done: BridgeInput.stringList(o["done"], maxCount: 20,
                                                 maxLength: 32),
                    salawat: salawat, updatedAt: updatedAt)
                if SakinaTodayTasks.load() == before {
                    // Rejected as stale (widget/notification check is
                    // newer): push the native state back so the page
                    // corrects itself instead of staying out of sync
                    // with the widget until the next foreground.
                    if before.updatedAt > updatedAt {
                        pushNativeState()
                    }
                    return
                }
            case "smartWird":
                // الورد اليومي: amount/time/progress from the page;
                // scheduleAll below re-times the closed-app reminder.
                guard let o = value as? [String: Any], o.count <= 16
                else { return }
                var clean: [String: Any] = [:]
                clean["date"] = BridgeInput.string(o["date"], max: 10)
                    ?? ""
                clean["remind"] = BridgeInput.bool(o["remind"]) ?? false
                let time = BridgeInput.string(o["time"], max: 8)
                    ?? "20:00"
                let timeParts = time.split(separator: ":")
                    .compactMap { Int($0) }
                clean["time"] = (timeParts.count == 2
                    && (0...23).contains(timeParts[0])
                    && (0...59).contains(timeParts[1]))
                    ? time : "20:00"
                clean["unit"] = BridgeInput.string(o["unit"], max: 32)
                    ?? "pages"
                clean["amount"] = BridgeInput.double(
                    o["amount"], in: 0...100_000) ?? 5
                clean["targetPages"] = BridgeInput.int(
                    o["targetPages"], in: 0...10_000) ?? 5
                clean["readPages"] = BridgeInput.int(
                    o["readPages"], in: 0...10_000) ?? 0
                clean["done"] = BridgeInput.bool(o["done"]) ?? false
                clean["updatedAt"] = BridgeInput.double(
                    o["updatedAt"], in: 0...4_102_444_800_000) ?? 0
                if NSDictionary(dictionary: SakinaNotify.smartWird)
                    .isEqual(to: clean) { return }
                let wasReminding = SakinaNotify.smartWirdRemind
                SakinaNotify.smartWird = clean
                if clean["remind"] as? Bool == true, !wasReminding {
                    needsAuthorization = true
                }
            case "customAdhkar":
                guard let json = BridgeInput.string(value, max: 100_000),
                      let data = json.data(using: .utf8),
                      let list = try? JSONDecoder().decode(
                        [SakinaNotify.CustomDhikr].self, from: data)
                else { return }
                // Cap at 20 and repair duplicate/empty ids before
                // saving, so notification identifiers
                // (custom-dhikr-<id>) can never collide.
                let clean = CustomAdhkarSanitizer.sanitize(list)
                if clean != SakinaNotify.customAdhkar {
                    let hadEnabled = SakinaNotify.customAdhkar
                        .contains(where: \.enabled)
                    SakinaNotify.customAdhkar = clean
                    if clean.contains(where: \.enabled), !hadEnabled {
                        PrayerScheduler.requestAuthorization { _ in
                            PrayerScheduler
                                .scheduleAllKeepingCategories()
                        }
                    } else {
                        PrayerScheduler.scheduleAllKeepingCategories()
                    }
                }
                return
            case "adhkarSchedule":
                guard let json = BridgeInput.string(value, max: 2000),
                      let data = json.data(using: .utf8),
                      let sched = try? JSONDecoder().decode(
                        SakinaNotify.AdhkarSchedule.self, from: data)
                else { return }
                if sched == SakinaNotify.adhkarSchedule { return }
                let wasEnabled = SakinaNotify.adhkarSchedule.anyEnabled
                SakinaNotify.adhkarSchedule = sched
                if sched.anyEnabled, !wasEnabled {
                    PrayerScheduler.requestAuthorization { _ in
                        PrayerScheduler.scheduleAllKeepingCategories()
                    }
                } else {
                    PrayerScheduler.scheduleAllKeepingCategories()
                }
                return
            case "playSalawat":
                DhikrSpeaker.shared.playSalawat()
                return
            case "playPresetDhikr":
                DhikrSpeaker.shared.playPreset(
                    BridgeInput.string(value, max: 64))
                return
            case "salawatVoice":
                guard let v = BridgeInput.int(value, in: 1...4)
                else { return }
                SakinaNotify.salawatVoice = v
            default:
                if key.hasPrefix("adhan-") {
                    let prayer = String(key.dropFirst(6))
                    guard SakinaNotify.prayers.contains(
                            where: { $0.0 == prayer }),
                          let on = BridgeInput.bool(value)
                    else { return }
                    if on, !SakinaNotify.rawAdhanOn(prayer) {
                        needsAuthorization = true
                    }
                    SakinaNotify.setAdhan(prayer, on)
                } else {
                    return
                }
            }
            if needsAuthorization {
                PrayerScheduler.requestAuthorization { _ in
                    PrayerScheduler.scheduleAllKeepingCategories()
                }
            } else {
                PrayerScheduler.scheduleAllKeepingCategories()
            }
            SakinaWidgetKinds.reloadPrayer()
            if key == "todayTasksReminders" || key == "smartWird"
                || key == "todayTasksState" || key == "todayTasksDone" {
                SakinaWidgetKinds.reloadTasks()
            }
            pushNativeState()
        }
        /// Native playback state for the web mirror: current track,
        /// queue, live position. Pushed on page load, on foreground,
        /// on every native change, and when the page asks.
        func pushPlaybackState() {
            guard Self.isOfficialPage(webView?.url) else { return }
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
                "sleep": NativePlayer.shared.sleepSnapshot,
            ]
            webView?.callAsyncJavaScript(
                "if (window.__sakinaNativePlayback) " +
                "window.__sakinaNativePlayback(state)",
                arguments: ["state": state],
                in: nil, in: .page, completionHandler: nil)
        }
        func handleNativeControl(_ b: [String: Any]) {
            guard let action = BridgeInput.string(b["action"], max: 32)
            else { return }
            let position = BridgeInput.double(
                b["position"], in: 0...SakinaState.maxTrackSeconds)
            let delta = BridgeInput.double(
                b["delta"],
                in: -SakinaState.maxTrackSeconds
                    ... SakinaState.maxTrackSeconds)
            let index = BridgeInput.int(
                b["index"], in: 0...SakinaState.maxQueueCount)
            let sleepMode = BridgeInput.string(b["mode"], max: 16)
            let sleepSeconds = BridgeInput.double(
                b["seconds"], in: 0...7200) ?? 0
            Task { @MainActor in
                switch action {
                case "sleep":
                    guard let sleepMode,
                          ["off", "surah", "minutes"].contains(sleepMode)
                    else { return }
                    NativePlayer.shared.setSleep(mode: sleepMode,
                                                 seconds: sleepSeconds)
                case "seek":
                    if let position {
                        NativePlayer.shared.seek(to: position)
                    }
                case "seekBy":
                    if let delta {
                        NativePlayer.shared.seek(
                            to: SakinaState.livePosition + delta)
                    }
                case "queueIndex":
                    if let index {
                        NativePlayer.shared.playQueueIndex(index)
                    }
                case "playpause", "resume", "next", "prev",
                     "shuffle", "repeat", "stop":
                    NativePlayer.shared.handle(action)
                default:
                    return
                }
                pushPlaybackState()
            }
        }
        // MARK: Navigation policy (audit high 17/18)
        //
        // The app is one site. Main-frame navigation stays on
        // alsakina.neocities.org (plus the auth hosts the current
        // in-page Google flow redirects through); external links
        // open in Safari instead of trapping the user in a web view
        // with no chrome; target=_blank/window.open follow the same
        // rule instead of dying; non-web schemes go to the system.
        static func isSiteURL(_ url: URL) -> Bool {
            url.scheme == "https"
                && url.host == "alsakina.neocities.org"
        }
        static func isAuthURL(_ url: URL) -> Bool {
            guard url.scheme == "https", let host = url.host
            else { return false }
            return host == "accounts.google.com"
                || host.hasSuffix(".supabase.co")
        }
        private func openExternally(_ url: URL) {
            UIApplication.shared.open(url)
        }
        func webView(_ webView: WKWebView,
                     decidePolicyFor navigationAction: WKNavigationAction,
                     decisionHandler: @escaping (WKNavigationActionPolicy)
                        -> Void) {
            guard let url = navigationAction.request.url else {
                decisionHandler(.cancel); return
            }
            let scheme = url.scheme ?? ""
            if ["tel", "mailto", "sms"].contains(scheme) {
                openExternally(url)
                decisionHandler(.cancel); return
            }
            if scheme == "about" || scheme == "blob" || scheme == "data" {
                // Only as subframe/about:blank plumbing, never as a
                // main-frame page replacing Sakina.
                decisionHandler(navigationAction.targetFrame?.isMainFrame
                    == true && scheme != "about" ? .cancel : .allow)
                return
            }
            guard scheme == "https" || scheme == "http" else {
                decisionHandler(.cancel); return
            }
            let isMainFrame = navigationAction.targetFrame?.isMainFrame
                ?? true
            if !isMainFrame {
                // Embeds: https only (ATS would block http anyway).
                decisionHandler(scheme == "https" ? .allow : .cancel)
                return
            }
            if scheme == "http", url.host == "alsakina.neocities.org",
               var comps = URLComponents(url: url,
                                         resolvingAgainstBaseURL: false) {
                comps.scheme = "https"
                if let secure = comps.url {
                    webView.load(URLRequest(url: secure))
                }
                decisionHandler(.cancel)
                return
            }
            if Self.isSiteURL(url) || Self.isAuthURL(url) {
                if navigationAction.targetFrame == nil {
                    // target=_blank to our own site/auth: load here.
                    webView.load(navigationAction.request)
                    decisionHandler(.cancel)
                } else {
                    decisionHandler(.allow)
                }
                return
            }
            // External main-frame link (incl. target=_blank): Safari.
            openExternally(url)
            decisionHandler(.cancel)
        }
        func webView(_ webView: WKWebView,
                     decidePolicyFor navigationResponse: WKNavigationResponse,
                     decisionHandler: @escaping (WKNavigationResponsePolicy)
                        -> Void) {
            // An HTTP error page from our site is not the app:
            // cancel and show the offline/retry screen instead of
            // rendering a 404/500 as if it were Sakina.
            if navigationResponse.isForMainFrame,
               let http = navigationResponse.response
                   as? HTTPURLResponse,
               http.statusCode >= 400,
               let url = http.url, Self.isSiteURL(url) {
                decisionHandler(.cancel)
                pageLoaded = false
                parent.onFail()
                return
            }
            decisionHandler(.allow)
        }
        /// window.open: same policy as target=_blank, never a
        /// second unmanaged web view.
        func webView(_ webView: WKWebView,
                     createWebViewWith configuration: WKWebViewConfiguration,
                     for navigationAction: WKNavigationAction,
                     windowFeatures: WKWindowFeatures) -> WKWebView? {
            if let url = navigationAction.request.url {
                if Self.isSiteURL(url) || Self.isAuthURL(url) {
                    webView.load(navigationAction.request)
                } else if url.scheme == "https" || url.scheme == "http"
                    || ["tel", "mailto", "sms"].contains(url.scheme ?? "") {
                    openExternally(url)
                }
            }
            return nil
        }
        /// True when a navigation error is the main site failing
        /// (offline screen), not an external/auth/subresource error.
        private func isSiteFailure(_ error: Error) -> Bool {
            let ns = error as NSError
            if let failing = ns.userInfo[NSURLErrorFailingURLErrorKey]
                as? URL {
                return Self.isSiteURL(failing)
            }
            return webView?.url.map(Self.isSiteURL) ?? true
        }

        func webView(_ webView: WKWebView,
                     didStartProvisionalNavigation navigation: WKNavigation!) {
            // A new navigation (reload / leaving reading) drops any
            // wake lock the previous page held.
            cancelWakeLock()
            if !readyReported { parent.onProgress(0.05) }
        }
        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            pageLoaded = true
            cancelWakeLock()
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
                arguments: [:], in: nil, in: .page,
                completionHandler: { [weak self] (result: Result<Any, Error>) in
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
                })
        }
        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!,
                     withError error: Error) {
            cancelWakeLock()
            if isSiteFailure(error) { parent.onFail() }
        }
        func webView(_ webView: WKWebView,
                     didFailProvisionalNavigation navigation: WKNavigation!,
                     withError error: Error) {
            cancelWakeLock()
            // -999 = cancelled (our own stopLoading on retry, or a
            // superseding navigation) — not a load failure.
            if (error as NSError).code == NSURLErrorCancelled { return }
            if isSiteFailure(error) { parent.onFail() }
        }
        /// Runs the widget action by pressing the site's own controls, so the
        /// widget behaves exactly like the in-page player. If nothing is
        /// loaded yet, play/next/prev fall back to «استكمال آخر تلاوة».
        private var performingAction: String?
        func performWhenReady() {
            let allowed = ["resume", "playpause", "next", "prev",
                           "shuffle", "repeat", "prayer", "adhan"]
            // Cold start from a widget: keep the action until didFinish
            // (which calls back here) instead of clearing it before the
            // page has loaded. Only an unknown action is dropped.
            // updateUIView calls this on every SwiftUI update, so an
            // in-flight guard + consuming the action before running
            // the JS prevents the double press (play then pause)
            // the old code could deliver (audit high 22).
            guard performingAction == nil else { return }
            guard let action = parent.pendingAction else { return }
            guard allowed.contains(action) else {
                parent.pendingAction = nil
                return
            }
            guard pageLoaded, let webView else { return }
            parent.pendingAction = nil
            performingAction = action
            attempts = 0
            runWidgetAction(action, in: webView)
        }
        private func runWidgetAction(_ action: String,
                                     in webView: WKWebView) {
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
            webView.evaluateJavaScript(js) { [weak self] result, error in
                guard let self else { return }
                DispatchQueue.main.async {
                    // A JS error may mean the click already ran:
                    // never retry it. Only an explicit false (no
                    // control found, nothing clicked) retries while
                    // controls render late.
                    if error != nil || (result as? Bool) == true {
                        self.performingAction = nil
                        self.attempts = 0
                    } else if self.attempts < 10 {
                        self.attempts += 1
                        DispatchQueue.main.asyncAfter(
                            deadline: .now() + 1) { [weak self] in
                            guard let self, let wv = self.webView,
                                  self.performingAction == action
                            else { return }
                            self.runWidgetAction(action, in: wv)
                        }
                    } else {
                        self.performingAction = nil
                        self.attempts = 0
                    }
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
    /// explicitEnable = the user just turned a reminder ON in this
    /// sheet: that (or a test button) is the only moment permission
    /// is requested — never automatically at launch.
    func reschedule(explicitEnable: Bool = false) {
        if explicitEnable {
            PrayerScheduler.requestAuthorization { _ in
                PrayerScheduler.scheduleAllKeepingCategories()
                SakinaWidgetKinds.reloadPrayer()
            }
        } else {
            PrayerScheduler.scheduleAllKeepingCategories()
            SakinaWidgetKinds.reloadPrayer()
        }
    }
    @State private var adhkarTimeTask: Task<Void, Never>?
    /// DatePicker wheels fire per minute-step: debounce the full
    /// reschedule until the user settles on a time.
    private func rescheduleDebounced() {
        adhkarTimeTask?.cancel()
        adhkarTimeTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            guard !Task.isCancelled else { return }
            reschedule()
        }
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("بث الأذان") {
                    Toggle("الأذان وقت كل صلاة", isOn: $master)
                        .onChange(of: master) { _, v in
                            SakinaNotify.adhanMaster = v
                            reschedule(explicitEnable: v)
                        }
                    ForEach(SakinaNotify.prayers, id: \.0) { key, arabic in
                        Toggle("أذان \(arabic)", isOn: Binding(
                            get: { adhan[key] ?? true },
                            set: { adhan[key] = $0
                                   SakinaNotify.setAdhan(key, $0)
                                   reschedule(explicitEnable: $0) }))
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
                        reschedule(explicitEnable: v > 0)
                    }
                    Button("تجربة تنبيه قبل الصلاة (بعد ٥ ثواني)") {
                        PrayerScheduler.requestAuthorization { _ in
                            PrayerScheduler.testPrePrayer()
                        }
                    }
                    Button("تجربة صوت الأذان (بعد ٥ ثواني)") {
                        PrayerScheduler.requestAuthorization { _ in
                            PrayerScheduler.testAdhan()
                        }
                    }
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
                        SakinaNotify.salawatInterval = v
                        reschedule(explicitEnable: v > 0)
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
                            reschedule(explicitEnable: v)
                            SakinaWidgetKinds.reloadTasks()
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
                                    .onChange(of: dhikr.enabled) { _, v in
                                        if v {
                                            PrayerScheduler
                                                .requestAuthorization { _ in
                                                    saveCustom()
                                                }
                                        } else { saveCustom() }
                                    }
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
                                PrayerScheduler.requestAuthorization { _ in
                                    saveCustom()
                                }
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
                            SakinaNotify.setAdhkar("morning", v)
                            reschedule(explicitEnable: v)
                        }
                    if morning {
                        DatePicker("وقت أذكار الصباح", selection: $morningTime,
                                   displayedComponents: .hourAndMinute)
                            .onChange(of: morningTime) { _, v in
                                let c = Calendar.current.dateComponents([.hour, .minute], from: v)
                                SakinaNotify.setAdhkarTime("morning", hour: c.hour ?? 6,
                                                           minute: c.minute ?? 0)
                                rescheduleDebounced()
                            }
                    }
                    Toggle("أذكار المساء", isOn: $evening)
                        .onChange(of: evening) { _, v in
                            SakinaNotify.setAdhkar("evening", v)
                            reschedule(explicitEnable: v)
                        }
                    if evening {
                        DatePicker("وقت أذكار المساء", selection: $eveningTime,
                                   displayedComponents: .hourAndMinute)
                            .onChange(of: eveningTime) { _, v in
                                let c = Calendar.current.dateComponents([.hour, .minute], from: v)
                                SakinaNotify.setAdhkarTime("evening", hour: c.hour ?? 17,
                                                           minute: c.minute ?? 0)
                                rescheduleDebounced()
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

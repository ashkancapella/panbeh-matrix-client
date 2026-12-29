import UIKit
import WebKit
import BackgroundTasks

/// Looks for new messages while the app isn't open. Only a push could wake it the moment one comes, and there is none
/// (IOS.md). But iOS lets an app run for half a minute now and then, when it sees fit: often for one that's used a lot, hours
/// apart for one that isn't, never for one swiped away in the app switcher. The page then syncs once and notifies as always.
enum Check {
    static let id = Bundle.main.bundleIdentifier! + ".check"
    /// Made for a check, with iOS having ended the app since: the window takes it over if the app is opened (SceneDelegate).
    private static var made: RootController?
    static func takeMade() -> RootController? { defer { made = nil }; return made }

    /// Before launch ends, as iOS wants it.
    static func register() {
        BGTaskScheduler.shared.register(forTaskWithIdentifier: id, using: .main) { run($0) }
    }

    /// The next one, not before ten minutes from now.
    static func schedule() {
        let r = BGAppRefreshTaskRequest(identifier: id)
        r.earliestBeginDate = Date(timeIntervalSinceNow: 10 * 60)
        do { try BGTaskScheduler.shared.submit(r) } catch { note("not planned: \(error)") }
    }

    private static func run(_ task: BGTask) {
        schedule()
        let stop = look { task.setTaskCompleted(success: $0) }
        task.expirationHandler = { DispatchQueue.main.async(execute: stop) }
    }

    /// done: whether the page got an answer. Returns what gives up on it.
    @discardableResult private static func look(_ done: @escaping (Bool) -> Void) -> () -> Void {
        let began = Date(), open = UIApplication.shared.connectedScenes.lazy.compactMap { (($0 as? UIWindowScene)?.delegate as? SceneDelegate)?.window?.rootViewController as? RootController }.first
        let old = open ?? made, root = old ?? RootController()
        if open == nil { made = root }
        root.loadViewIfNeeded()
        // once the app has slept, WebKit keeps its page still until the app is back in front; it goes by these two
        let wake = { (on: Bool) in
            guard old != nil, UIApplication.shared.applicationState == .background else { return }
            NotificationCenter.default.post(name: on ? UIApplication.willEnterForegroundNotification : UIApplication.didEnterBackgroundNotification, object: UIApplication.shared)
        }
        wake(true)
        var over = false
        let end = { (ok: Bool) in
            guard !over else { return }
            over = true
            wake(false)
            note("\(ok ? "ok" : "no answer") \(open == nil ? "new page " : "")\(String(format: "%.1f", -began.timeIntervalSinceNow)) s")
            done(ok)
        }
        func ask() {
            guard !over else { return }
            // a script that waits keeps the page running, which iOS otherwise stops with the app off the screen
            root.page.webView?.callAsyncJavaScript("return window.panbehCheck ? await window.panbehCheck() : false", in: nil, in: .page) { r in
                if case .success(let ok as Bool) = r, ok { end(true) } else { DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { ask() } } // still loading
            }
        }
        ask()
        DispatchQueue.main.asyncAfter(deadline: .now() + 27) { end(false) } // the page may not answer at all
        return { end(false) }
    }

    /// When iOS let it run, the last 40 times: it decides that alone, and there's no other way to tell.
    private static func note(_ what: String) {
        let all = (UserDefaults.standard.stringArray(forKey: "checks") ?? []) + [ISO8601DateFormatter().string(from: Date()) + " " + what]
        UserDefaults.standard.set(Array(all.suffix(40)), forKey: "checks")
    }
}

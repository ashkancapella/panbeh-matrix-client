import Foundation
import Capacitor

/// The page's requests to its server, on connections we can let go of. WebKit keeps one HTTP/2 connection to a server and
/// doesn't notice that it died while the app slept: everything asked after coming back waited on it for half a minute, and
/// cancelling a request doesn't close it. Here coming back starts new connections (reset). There are no CORS preflights
/// either, which took a round trip of their own for every sync. The page's side is phoneFetch in src/native.ts.
final class Http: NSObject, URLSessionDataDelegate {
    /// One request. What it hands over: its answer, whole if it's there soon after its headers, else the headers alone and the body later.
    final class Job {
        fileprivate let request: URLRequest, file: URL?, progress: ((_ loaded: Int64, _ total: Int64) -> Void)?
        fileprivate var task: URLSessionTask?, told = Date.distantPast, again = false
        fileprivate(set) var response: HTTPURLResponse?, data = Data(), ended = false, error: Error?
        fileprivate var onHead: ((Job) -> Void)?, onBody: ((Job) -> Void)?
        fileprivate init(_ request: URLRequest, _ file: URL?, _ progress: ((Int64, Int64) -> Void)?, _ onHead: @escaping (Job) -> Void) {
            (self.request, self.file, self.progress, self.onHead) = (request, file, progress, onHead)
        }
        /// Asking twice does no harm: reads, sends with a transaction id, uploads, what's asked of the keys, and read receipts.
        fileprivate var repeatable: Bool {
            guard request.httpMethod == "POST", file == nil else { return true }
            let path = request.url?.path ?? ""
            return path.contains("/keys/") || path.contains("/receipt/") || path.hasSuffix("/read_markers")
        }
        fileprivate var bytes: Int64 { (task?.countOfBytesSent ?? 0) + (task?.countOfBytesReceived ?? 0) }
    }
    private var jobs: [String: Job] = [:]
    private let lock = NSRecursiveLock()
    private lazy var session = make()

    /// Nothing is kept: no cookies, no cache, no credentials.
    private func make() -> URLSession {
        let c = URLSessionConfiguration.ephemeral
        c.httpCookieStorage = nil
        c.httpShouldSetCookies = false
        c.urlCredentialStorage = nil
        c.urlCache = nil
        c.requestCachePolicy = .reloadIgnoringLocalCacheData
        c.httpMaximumConnectionsPerHost = 8 // servers without HTTP/2: the sync holds one all the time
        return URLSession(configuration: c, delegate: self, delegateQueue: nil)
    }

    /// file: what to upload, removed afterwards. head: once there are headers, or it failed.
    func send(_ id: String, _ request: URLRequest, file: URL?, progress: ((Int64, Int64) -> Void)?, head: @escaping (Job) -> Void) {
        lock.withLock {
            let j = Job(request, file, progress, head)
            jobs[id] = j
            start(id, j)
        }
    }

    /// The rest of an answer whose headers came first. nil: no such request.
    func body(_ id: String, _ done: @escaping (Job?) -> Void) {
        lock.withLock {
            guard let j = jobs[id] else { return done(nil) }
            j.onBody = done
            if j.ended { finish(id, j) }
        }
    }

    func cancel(_ id: String) {
        lock.withLock {
            guard let j = jobs.removeValue(forKey: id) else { return }
            j.task?.cancel()
            clean(j)
        }
    }

    /// Leaves the open connections. What's waiting on them is asked again on new ones, if that does no harm; the rest may still
    /// end there.
    func reset() {
        lock.withLock {
            let old = session
            session = make()
            for (id, j) in jobs where j.repeatable && !j.ended {
                guard j.file != nil || j.response != nil else { restart(id, j); continue }
                // an upload, or an answer on its way: its connection may be alive, so only if nothing more comes over it
                let t = j.task, had = j.bytes
                DispatchQueue.global().asyncAfter(deadline: .now() + 4) { [weak self] in
                    guard let self else { return }
                    self.lock.withLock {
                        guard self.jobs[id] === j, j.task === t, !j.ended, j.bytes == had else { return }
                        if j.response == nil || j.onHead != nil { self.restart(id, j) } else { t?.cancel() } // the page has the headers: it has to ask anew
                    }
                }
            }
            old.finishTasksAndInvalidate()
        }
    }

    private func start(_ id: String, _ j: Job) {
        (j.response, j.data) = (nil, Data())
        let t: URLSessionTask = j.file.map { session.uploadTask(with: j.request, fromFile: $0) } ?? session.dataTask(with: j.request)
        t.taskDescription = id
        j.task = t
        t.resume()
    }

    private func restart(_ id: String, _ j: Job) {
        let t = j.task
        start(id, j)
        t?.cancel()
    }

    /// The task's request, unless it was cancelled or asked again since.
    private func job(_ t: URLSessionTask) -> (String, Job)? {
        guard let id = t.taskDescription, let j = jobs[id], j.task === t else { return nil }
        return (id, j)
    }

    /// Hands over what the page waits for, and forgets the request once it has everything.
    private func finish(_ id: String, _ j: Job) {
        guard let f = j.onHead ?? j.onBody else { return } // the page has the headers and hasn't asked for the body yet
        (j.onHead, j.onBody) = (nil, nil)
        jobs[id] = nil
        clean(j)
        f(j)
    }
    private func clean(_ j: Job) { if let f = j.file { try? FileManager.default.removeItem(at: f.deletingLastPathComponent()) } }

    private func tell(_ j: Job, _ loaded: Int64, _ total: Int64) {
        guard let progress = j.progress, loaded == total || -j.told.timeIntervalSinceNow > 0.1 else { return }
        j.told = Date()
        progress(loaded, total)
    }

    // ---------- URLSession ----------

    func urlSession(_ s: URLSession, dataTask t: URLSessionDataTask, didReceive r: URLResponse, completionHandler go: @escaping (URLSession.ResponseDisposition) -> Void) {
        lock.withLock {
            guard let (id, j) = job(t) else { return }
            j.response = r as? HTTPURLResponse
            DispatchQueue.global().asyncAfter(deadline: .now() + 0.3) { [weak self] in
                self?.lock.withLock {
                    guard self?.jobs[id] === j, j.task === t, !j.ended, let f = j.onHead else { return }
                    j.onHead = nil
                    f(j)
                }
            }
        }
        go(.allow)
    }

    func urlSession(_ s: URLSession, dataTask t: URLSessionDataTask, didReceive d: Data) {
        lock.withLock {
            guard let (_, j) = job(t) else { return }
            j.data.append(d)
            if j.file == nil { tell(j, t.countOfBytesReceived, t.countOfBytesExpectedToReceive) }
        }
    }

    func urlSession(_ s: URLSession, task t: URLSessionTask, didSendBodyData n: Int64, totalBytesSent sent: Int64, totalBytesExpectedToSend total: Int64) {
        lock.withLock { if let (_, j) = job(t), j.file != nil { tell(j, sent, total) } }
    }

    func urlSession(_ s: URLSession, task t: URLSessionTask, didCompleteWithError e: Error?) {
        lock.withLock {
            guard let (id, j) = job(t) else { return }
            // the connection was closed while the app slept
            if (e as? URLError)?.code == .networkConnectionLost, j.repeatable, j.onHead != nil, !j.again {
                j.again = true
                return start(id, j)
            }
            j.ended = true
            j.error = e ?? (j.response == nil ? URLError(.badServerResponse) : nil)
            finish(id, j)
        }
    }

    /// The token isn't for the place a server sends a download on to.
    func urlSession(_ s: URLSession, task: URLSessionTask, willPerformHTTPRedirection r: HTTPURLResponse, newRequest: URLRequest,
                    completionHandler done: @escaping (URLRequest?) -> Void) {
        var next = newRequest
        let from = task.originalRequest?.url
        if next.url?.host != from?.host || next.url?.port != from?.port || next.url?.scheme != from?.scheme { next.setValue(nil, forHTTPHeaderField: "Authorization") }
        done(next)
    }
}

extension PanbehPlugin {
    /// file: an upload, written with shareOpen and saveChunk. progress: "httpProgress" events with its bytes.
    /// Resolves { status, headers } and, if it's there already, the body (as httpBody), else more: true. Rejects with URLError's code.
    @objc func httpSend(_ call: CAPPluginCall) {
        guard let id = call.getString("id"), let url = call.getString("url").flatMap({ URL(string: $0) }), url.scheme == "https" else { return call.reject("bad url") }
        var r = URLRequest(url: url, timeoutInterval: call.getDouble("timeout", 120)) // without a byte coming in
        r.httpMethod = call.getString("method", "GET")
        for (k, v) in call.getObject("headers") ?? [:] { if let v = v as? String { r.setValue(v, forHTTPHeaderField: k) } }
        r.httpBody = call.getString("body")?.data(using: .utf8)
        var file: URL?
        if let f = call.getString("file") {
            guard let s = files.take(f) else { return call.reject("no such file") }
            try? s.handle.close()
            file = s.url
        }
        let progress: ((Int64, Int64) -> Void)? = !call.getBool("progress", false) ? nil : { [weak self] loaded, total in
            self?.notifyListeners("httpProgress", data: ["id": id, "loaded": loaded, "total": total])
        }
        http.send(id, r, file: file, progress: progress) { j in
            guard let res = j.response, j.error == nil else { return Self.fail(call, j.error) }
            var out: [String: Any] = ["status": res.statusCode]
            out["headers"] = Dictionary(res.allHeaderFields.compactMap { k, v in (k as? String).map { ($0.lowercased(), "\(v)") } }, uniquingKeysWith: { a, _ in a })
            if j.ended { Self.answer(call, j, out) } else { call.resolve(out.merging(["more": true]) { $1 }) }
        }
    }

    /// Resolves { text } for text and JSON, { uri } for the rest: a file, read through Capacitor's file bridge and gone a minute later.
    @objc func httpBody(_ call: CAPPluginCall) {
        http.body(call.getString("id", "")) { j in
            guard let j, j.error == nil else { return Self.fail(call, j?.error) }
            Self.answer(call, j, [:])
        }
    }

    private static func fail(_ call: CAPPluginCall, _ e: Error?) { call.reject(e?.localizedDescription ?? "failed", String((e as? URLError)?.errorCode ?? 0)) }

    private static func answer(_ call: CAPPluginCall, _ j: Http.Job, _ head: [String: Any]) {
        var out = head
        let type = j.response?.value(forHTTPHeaderField: "Content-Type")?.lowercased() ?? ""
        if j.data.isEmpty || type.contains("json") || type.hasPrefix("text/"), let s = String(data: j.data, encoding: .utf8) { out["text"] = s } else {
            do {
                let f = try Files.fresh("body")
                try j.data.write(to: f)
                out["uri"] = f.absoluteString
                DispatchQueue.global().asyncAfter(deadline: .now() + 60) { try? FileManager.default.removeItem(at: f.deletingLastPathComponent()) }
            } catch { return call.reject(error.localizedDescription) }
        }
        call.resolve(out)
    }

    @objc func httpCancel(_ call: CAPPluginCall) {
        http.cancel(call.getString("id", ""))
        call.resolve()
    }

    @objc func httpReset(_ call: CAPPluginCall) {
        http.reset()
        call.resolve()
    }
}

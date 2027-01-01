import Foundation

/// 外部 URL 校验与带重定向策略/下载上限的 session。
/// URLSession.shared 挂不了 delegate，凡要校验重定向终点或
/// 限制响应大小的请求都走 GuardedSession；配置照抄原 session，
/// urlCache/httpCookieStorage 仍可指向共享实例，不丢缓存与登录态。
enum URLPolicy {
    static func host(_ url: URL, isUnder domain: String) -> Bool {
        guard let h = url.host?.lowercased() else { return false }
        return h == domain || h.hasSuffix("." + domain)
    }

    static func isPrivateHost(_ host: String) -> Bool {
        let h = host.lowercased()
        if h == "localhost" || h.hasSuffix(".local") || h == "::1"
            || h.hasPrefix("fe80:") { return true }
        let p = h.split(separator: ".").compactMap { Int($0) }
        guard p.count == 4 else { return false }
        return p[0] == 10 || p[0] == 127 || p[0] == 0
            || (p[0] == 172 && (16...31).contains(p[1]))
            || (p[0] == 192 && p[1] == 168)
            || (p[0] == 169 && p[1] == 254)
            || (p[0] == 100 && (64...127).contains(p[1]))
    }

    /// 外部 URL（封面/头像/音频）规范化：http 仅网易云 CDN
    /// 升级 https；其余非 https、私网、带 userinfo 一律拒绝。
    /// allowHTTP 仅音频直链用（域名集合未实测前不强制 https，
    /// 但仍拦私网与非 http(s) scheme）。
    static func normalizedExternal(_ raw: String,
                                   allowHTTP: Bool = false) -> URL? {
        guard var c = URLComponents(string: raw),
              let host = c.host?.lowercased(), !host.isEmpty,
              !isPrivateHost(host) else { return nil }
        if c.scheme?.lowercased() == "http",
           host == "music.126.net" || host.hasSuffix(".music.126.net") {
            c.scheme = "https"
            c.port = nil
        }
        let scheme = c.scheme?.lowercased()
        guard scheme == "https" || (allowHTTP && scheme == "http")
        else { return nil }
        c.user = nil
        c.password = nil
        return c.url
    }
}

final class GuardedSession: NSObject, URLSessionDataDelegate,
    @unchecked Sendable {
    typealias RedirectPolicy = @Sendable (_ from: URL, _ to: URL) -> Bool

    private let policy: RedirectPolicy
    private var session: URLSession!

    private struct State {
        var data = Data()
        var response: URLResponse?
        let maxBytes: Int
        let cont: CheckedContinuation<(Data, URLResponse), Error>
    }

    private var states: [Int: State] = [:]
    private let lock = NSLock()

    init(configuration: URLSessionConfiguration,
         policy: @escaping RedirectPolicy) {
        self.policy = policy
        super.init()
        session = URLSession(configuration: configuration,
                             delegate: self, delegateQueue: nil)
    }

    func data(for request: URLRequest,
              maxBytes: Int = .max) async throws -> (Data, URLResponse) {
        final class Box: @unchecked Sendable {
            var task: URLSessionDataTask?
        }
        let box = Box()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { cont in
                let task = session.dataTask(with: request)
                box.task = task
                lock.withLock {
                    states[task.taskIdentifier] =
                        State(maxBytes: maxBytes, cont: cont)
                }
                task.resume()
            }
        } onCancel: {
            box.task?.cancel()
        }
    }

    /// 重定向：策略不过不跟随（3xx 原样返回，调用方状态码校验
    /// 会当失败）；跨 host 剥手动 Cookie/配对码/Authorization 头
    /// （URLSession 只自动剥 Authorization，自定义头会跟过去）。
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        guard let from = task.originalRequest?.url, let to = request.url,
              to.scheme?.lowercased() == "https", policy(from, to) else {
            completionHandler(nil)
            return
        }
        var r = request
        if to.host?.lowercased() != from.host?.lowercased() {
            r.setValue(nil, forHTTPHeaderField: "Cookie")
            r.setValue(nil, forHTTPHeaderField: "X-Bobo-Library-Token")
            r.setValue(nil, forHTTPHeaderField: "Authorization")
        }
        completionHandler(r)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask,
                    didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        var over = false
        lock.withLock {
            states[dataTask.taskIdentifier]?.response = response
            if let st = states[dataTask.taskIdentifier],
               response.expectedContentLength > Int64(st.maxBytes) {
                over = true
            }
        }
        completionHandler(over ? .cancel : .allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask,
                    didReceive data: Data) {
        var over = false
        lock.withLock {
            states[dataTask.taskIdentifier]?.data.append(data)
            if let st = states[dataTask.taskIdentifier],
               st.data.count > st.maxBytes {
                over = true
            }
        }
        if over { dataTask.cancel() }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    didCompleteWithError error: Error?) {
        let st = lock.withLock {
            states.removeValue(forKey: task.taskIdentifier)
        }
        guard let st else { return }
        if let error {
            st.cont.resume(throwing: error)
            return
        }
        guard let resp = st.response else {
            st.cont.resume(throwing: URLError(.badServerResponse))
            return
        }
        st.cont.resume(returning: (st.data, resp))
    }
}

/// 带大小上限与重定向策略的文件下载（音频缓存用）：超限取消，
/// 失败走调用方现有清理路径。音频直链可能是 http，重定向
/// 放行同 host 或网易云域名，其余不跟随。
final class CappedDownloader: NSObject, URLSessionDownloadDelegate,
    @unchecked Sendable {
    private var continuation:
        CheckedContinuation<(URL, URLResponse), Error>?
    private var session: URLSession?
    private let maxBytes: Int64

    init(maxBytes: Int64) {
        self.maxBytes = maxBytes
    }

    func download(from url: URL) async throws -> (URL, URLResponse) {
        try await withCheckedThrowingContinuation { cont in
            continuation = cont
            let session = URLSession(configuration: .default,
                                     delegate: self, delegateQueue: nil)
            self.session = session
            session.downloadTask(with: url).resume()
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        guard let from = task.originalRequest?.url,
              let to = request.url,
              to.host?.lowercased() == from.host?.lowercased()
                || URLPolicy.host(to, isUnder: "126.net")
                || URLPolicy.host(to, isUnder: "163.com"),
              !URLPolicy.isPrivateHost(to.host ?? "") else {
            completionHandler(nil)
            return
        }
        var r = request
        if to.host?.lowercased() != from.host?.lowercased() {
            r.setValue(nil, forHTTPHeaderField: "Cookie")
            r.setValue(nil, forHTTPHeaderField: "Authorization")
        }
        completionHandler(r)
    }

    func urlSession(_ session: URLSession,
                    downloadTask: URLSessionDownloadTask,
                    didWriteData bytesWritten: Int64,
                    totalBytesWritten: Int64,
                    totalBytesExpectedToWrite: Int64) {
        if totalBytesWritten > maxBytes
            || totalBytesExpectedToWrite > maxBytes {
            downloadTask.cancel()
        }
    }

    func urlSession(_ session: URLSession,
                    downloadTask: URLSessionDownloadTask,
                    didFinishDownloadingTo location: URL) {
        guard let response = downloadTask.response else {
            finish(.failure(URLError(.badServerResponse)))
            return
        }
        let dest = FileManager.default.temporaryDirectory
            .appendingPathComponent("bobo-audio-\(UUID().uuidString).tmp")
        do {
            try FileManager.default.moveItem(at: location, to: dest)
            finish(.success((dest, response)))
        } catch {
            finish(.failure(error))
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    didCompleteWithError error: Error?) {
        if let error { finish(.failure(error)) }
    }

    private func finish(
        _ result: Result<(URL, URLResponse), Error>) {
        let cont = continuation
        continuation = nil
        session?.finishTasksAndInvalidate()
        cont?.resume(with: result)
    }
}

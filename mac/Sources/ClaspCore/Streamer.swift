import Foundation

/// Streams an HTTP response as it arrives, in the chunks the network delivers (AsyncBytes goes
/// byte by byte, which is slow for large bodies). Redirects are never followed.
public final class Streamer: NSObject, URLSessionDataDelegate {
    public enum Event { case response(HTTPURLResponse), data(Data) }

    private var continuations: [Int: AsyncThrowingStream<Event, Error>.Continuation] = [:]
    private let lock = NSLock()
    private var session: URLSession!

    public init(timeout: TimeInterval) {
        super.init()
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = timeout
        cfg.timeoutIntervalForResource = 24 * 3600
        cfg.urlCache = nil
        cfg.httpCookieStorage = nil
        cfg.connectionProxyDictionary = [:]  // straight to this computer, never through a proxy
        session = URLSession(configuration: cfg, delegate: self, delegateQueue: nil)
    }

    public func stream(_ req: URLRequest) -> AsyncThrowingStream<Event, Error> {
        AsyncThrowingStream { cont in
            let task = session.dataTask(with: req)
            lock.withLock { continuations[task.taskIdentifier] = cont }
            cont.onTermination = { _ in task.cancel() }
            task.resume()
        }
    }

    private func cont(_ t: URLSessionTask) -> AsyncThrowingStream<Event, Error>.Continuation? {
        lock.withLock { continuations[t.taskIdentifier] }
    }

    public func urlSession(_ s: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                           completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        if let h = response as? HTTPURLResponse { cont(dataTask)?.yield(.response(h)) }
        completionHandler(.allow)
    }

    public func urlSession(_ s: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        cont(dataTask)?.yield(.data(data))
    }

    public func urlSession(_ s: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        let c = lock.withLock { continuations.removeValue(forKey: task.taskIdentifier) }
        if let error { c?.finish(throwing: error) } else { c?.finish() }
    }

    public func urlSession(_ s: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                           newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

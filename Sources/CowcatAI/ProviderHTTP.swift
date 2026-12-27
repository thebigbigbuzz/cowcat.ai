import Foundation

/// Refuses HTTP redirects for provider requests. A redirect target on another
/// host would otherwise receive the request headers URLSession replayed,
/// including a Copilot bearer token or a llama-swap server key.
final class NoRedirectTaskDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        // Returning nil cancels the redirect and yields the 3xx response to
        // the caller, which reports the HTTP error without contacting the target.
        completionHandler(nil)
    }
}

/// Centralized authenticated HTTP for providers. Every key-bearing request in
/// the Swift app uses this session so redirect handling and connection reuse
/// live in one place (mirrors the dispatcher's `_NO_REDIRECT_OPENER`).
enum ProviderHTTP {
    static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.urlCache = nil
        return URLSession(configuration: config,
                          delegate: NoRedirectTaskDelegate(),
                          delegateQueue: nil)
    }()
}

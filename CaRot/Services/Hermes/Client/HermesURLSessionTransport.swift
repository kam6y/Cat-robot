import Foundation

/// 通常会話の transport。server trust は標準の OS 検証（hostname・期限・信頼済みの CA）に任せる。
/// redirect は追わず（3xx はそのまま応答として返す）、本文は 1 MiB まで、cookie・cache を使わず、https 以外は送らない。
/// run の event stream も同じ session・同じ delegate で読む（`readLines`）。
class HermesURLSessionTransport: NSObject, HermesTransport, URLSessionTaskDelegate, @unchecked Sendable {
    static let maximumBodyBytes = 1_048_576

    private let session: URLSession

    init(sessionConfiguration: URLSessionConfiguration = .ephemeral) {
        sessionConfiguration.httpShouldSetCookies = false
        sessionConfiguration.httpCookieAcceptPolicy = .never
        sessionConfiguration.urlCache = nil
        sessionConfiguration.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        session = URLSession(configuration: sessionConfiguration)
        super.init()
    }

    /// event stream の 1 行と、1 本の stream 全体の上限。超えたら読むのをやめて、未対応と同じく poll に任せる。
    static let maximumEventLineBytes = 262_144
    static let maximumEventStreamBytes = 4_194_304

    func send(_ request: HermesHTTPRequest) async throws -> HermesHTTPResponse {
        let urlRequest = try Self.urlRequest(for: request)
        let http: HTTPURLResponse
        var data = Data()
        do {
            let (bytes, response) = try await session.bytes(for: urlRequest, delegate: self)
            guard let response = response as? HTTPURLResponse else {
                bytes.task.cancel()
                throw HermesClientError.transport("non-HTTP response")
            }
            http = response
            if http.statusCode == 401 {
                // The status is definitive even when the refusal body never finishes.
                bytes.task.cancel()
            } else {
                for try await byte in bytes {
                    guard data.count < Self.maximumBodyBytes else {
                        bytes.task.cancel()
                        throw HermesClientError.transport("response body exceeds 1 MiB")
                    }
                    data.append(byte)
                }
            }
        } catch let error as HermesClientError {
            throw error
        } catch {
            throw HermesClientError.transport(Self.describe(error))
        }
        var headers: [String: String] = [:]
        for (key, value) in http.allHeaderFields { headers[String(describing: key)] = String(describing: value) }
        return HermesHTTPResponse(statusCode: http.statusCode, headers: headers, body: data)
    }

    /// SSE を 1 行ずつ渡す。trust・redirect・https だけ・cookie と cache を使わないことは `send` と同じ（同じ session と delegate）。
    func readLines(_ request: HermesHTTPRequest, until stop: @Sendable (String) -> Bool) async throws -> Bool? {
        let urlRequest = try Self.urlRequest(for: request)
        do {
            let (bytes, response) = try await session.bytes(for: urlRequest, delegate: self)
            let task = bytes.task
            defer { task.cancel() }
            return try await withTaskCancellationHandler {
                guard let http = response as? HTTPURLResponse else { return nil }
                if http.statusCode == 401 { throw HermesClientError.unauthorized }
                guard http.statusCode == 200,
                      http.value(forHTTPHeaderField: "Content-Type")?.lowercased().hasPrefix("text/event-stream") == true else {
                    return nil
                }
                var line = Data()
                var total = 0
                for try await byte in bytes {
                    total += 1
                    guard total <= Self.maximumEventStreamBytes else { return nil }
                    guard byte == UInt8(ascii: "\n") else {
                        guard line.count < Self.maximumEventLineBytes else { return nil }
                        line.append(byte)
                        continue
                    }
                    if line.last == UInt8(ascii: "\r") { line.removeLast() }
                    if stop(String(decoding: line, as: UTF8.self)) { return true }
                    line.removeAll(keepingCapacity: true)
                }
                return false
            } onCancel: {
                task.cancel()
            }
        } catch let error as HermesClientError {
            throw error
        } catch {
            throw HermesClientError.transport(Self.describe(error))
        }
    }

    private static func urlRequest(for request: HermesHTTPRequest) throws -> URLRequest {
        guard request.url.scheme?.lowercased() == "https" else { throw HermesClientError.insecureEndpoint }
        var urlRequest = URLRequest(url: request.url, cachePolicy: .reloadIgnoringLocalAndRemoteCacheData, timeoutInterval: request.timeout)
        urlRequest.httpMethod = request.method
        for (field, value) in request.headers { urlRequest.setValue(value, forHTTPHeaderField: field) }
        urlRequest.httpBody = request.body
        return urlRequest
    }

    /// URL・本文・鍵を含めない短い説明。
    private static func describe(_ error: Error) -> String {
        let nsError = error as NSError
        return "\(nsError.domain) \(nsError.code)"
    }

    // MARK: - URLSessionTaskDelegate

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        // 3xx はそのまま応答として返し、新しい場所へは決して要求しない（鍵を別の origin へ送らない）。
        completionHandler(nil)
    }

    /// server trust を含め、認証の判定は OS の既定処理に任せる（自己署名の受け入れや検証の省略はしない）。
    func urlSession(_ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        completionHandler(.performDefaultHandling, nil)
    }
}

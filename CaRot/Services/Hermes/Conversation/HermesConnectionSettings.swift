import Foundation
import Observation

/// 通常会話の接続設定。接続先は HTTPS のルートか /p/<profile> を UserDefaults に置き、
/// API キーは Keychain にプロファイルを含む接続先ごとに置く。
/// 会話はターンごとに `connection()` を読む。保存直後のターンからそのまま効く。
/// モデルと effort の選択（`models`）も接続先の origin ごとに置き、候補は同じ transport でその接続先から読む。
@MainActor @Observable
final class HermesConnectionSettings {
    enum SaveError: Error, Equatable { case invalidEndpoint, invalidKey }

    struct Draft {
        var endpointText: String {
            didSet {
                if Self.normalized(oldValue) != endpoint {
                    key = ""
                    revision = UUID()
                }
            }
        }
        private var key = ""
        private(set) var revision = UUID()

        init(endpointText: String) { self.endpointText = endpointText }

        var endpoint: URL? { Self.normalized(endpointText) }

        var apiKey: String {
            get { key }
            set {
                guard endpoint != nil, key != newValue else { return }
                key = newValue
                revision = UUID()
            }
        }

        private static func normalized(_ text: String) -> URL? {
            HermesConnectionSettings.endpoint(from: text)
        }
    }

    static let endpointKey = "hermesConversationEndpoint"

    /// 保存済みの接続先。未設定なら nil。
    private(set) var endpoint: URL?
    /// 保存済みの接続先の origin にキーがあるか（値は持たない。表示用で、会話はこれを見ない）。
    private(set) var hasSavedKey = false
    @ObservationIgnored private var keyStatusRevision = UUID()
    @ObservationIgnored private var pendingSave: Task<Void, Error>?
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let credentials: @Sendable (String) -> any HermesCredentialStore
    /// 保存済みの接続先で選んだモデルと effort、その候補。
    let models: HermesModelSettings
    let transport: any HermesTransport

    init(defaults: UserDefaults = .standard,
         credentials: @escaping @Sendable (String) -> any HermesCredentialStore = { HermesConnectionSettings.keychainStore(origin: $0) },
         transport: any HermesTransport = HermesURLSessionTransport()) {
        self.transport = transport
        self.defaults = defaults
        self.credentials = credentials
        let saved = defaults.string(forKey: Self.endpointKey).flatMap(Self.endpoint(from:))
        endpoint = saved
        models = HermesModelSettings(defaults: defaults, transport: transport, origin: saved.map(HermesConnection.origin(of:)))
    }

    nonisolated static func keychainStore(origin: String) -> any HermesCredentialStore {
        KeychainHermesCredentialStore(service: KeychainHermesCredentialStore.conversationService, account: origin)
    }

    /// HTTPS のルートと Hermes の /p/<profile> だけを許可し、末尾の / と既定の 443 を省く。
    nonisolated static func endpoint(from text: String) -> URL? {
        guard let parts = URLComponents(string: text.trimmingCharacters(in: .whitespacesAndNewlines)),
              parts.scheme?.lowercased() == "https",
              parts.user == nil, parts.password == nil, parts.query == nil, parts.fragment == nil,
              let host = parts.host?.lowercased(), isHostName(host) else { return nil }
        if let port = parts.port, !(1...65535).contains(port) { return nil }
        var root = URLComponents()
        root.scheme = "https"
        root.host = host
        root.port = parts.port == 443 ? nil : parts.port
        let path = parts.percentEncodedPath
        if !path.isEmpty && path != "/" {
            guard let match = path.wholeMatch(of: #//p/([a-z0-9][a-z0-9_-]{0,63})/?/#) else { return nil }
            root.path = "/p/\(match.1)"
        }
        return root.url
    }

    private nonisolated static func isHostName(_ host: String) -> Bool {
        !host.isEmpty && !host.hasPrefix(".") && !host.hasSuffix(".") && !host.hasPrefix("-") && !host.contains("..")
            && host.unicodeScalars.allSatisfy { ("a"..."z").contains($0) || ("0"..."9").contains($0) || $0 == "." || $0 == "-" }
    }

    /// HTTP の header にそのまま入る可視 ASCII だけ。前後の空白と改行は貼り付けの名残として落とす。空なら nil。
    private nonisolated static func credential(from text: String) throws -> HermesCredential? {
        let key = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { return nil }
        guard key.utf8.allSatisfy({ (0x21...0x7E).contains($0) }) else { throw SaveError.invalidKey }
        return HermesCredential(apiKey: key)
    }

    /// 「保存」の操作中に登録し、直後に設定を閉じても接続先の読み取りが追い越さないようにする。
    func beginSave(draft: Draft) -> Task<Void, Error> {
        let previous = pendingSave
        let write = Task {
            _ = await previous?.result
            try await save(endpointText: draft.endpointText, apiKey: draft.apiKey)
        }
        pendingSave = write
        return write
    }

    /// 接続先とキーを確かめ、入力されたキーをその origin に保存してから接続先を保存する。
    /// キーを保存できなければ接続先も変えない（動いていた設定を残す）。空のキーは、その origin に保存済みのキーをそのまま使う。
    func save(endpointText: String, apiKey: String) async throws {
        guard let url = Self.endpoint(from: endpointText) else { throw SaveError.invalidEndpoint }
        let credential = try Self.credential(from: apiKey)
        let store = credentials(HermesConnection.origin(of: url))
        if let credential { try await store.save(credential) }
        defaults.set(url.absoluteString, forKey: Self.endpointKey)
        if endpoint != url { hasSavedKey = false }
        endpoint = url
        models.connectionChanged(origin: HermesConnection.origin(of: url))
        let revision = UUID()
        keyStatusRevision = revision
        let saved = (try? await store.load()) != nil
        if keyStatusRevision == revision { hasSavedKey = saved }
    }

    func hasSavedKey(for endpointText: String) -> Bool {
        guard let endpoint, endpoint == Self.endpoint(from: endpointText) else { return false }
        return hasSavedKey
    }

    /// Delete only the saved origin that matches the draft at the time the action begins.
    func deleteKey(for endpointText: String) async throws -> Bool {
        guard let endpoint, hasSavedKey(for: endpointText) else { return false }
        let revision = UUID()
        keyStatusRevision = revision
        try await credentials(HermesConnection.origin(of: endpoint)).delete()
        if self.endpoint == endpoint {
            models.connectionChanged(origin: HermesConnection.origin(of: endpoint))
            if keyStatusRevision == revision {
                keyStatusRevision = UUID()
                hasSavedKey = false
            } else {
                await refresh()
            }
        }
        return true
    }

    /// 表示用に、保存済みの接続先にキーがあるかを読み直す。
    func refresh() async {
        guard let endpoint else { hasSavedKey = false; return }
        let revision = keyStatusRevision
        let saved = (try? await credentials(HermesConnection.origin(of: endpoint)).load()) != nil
        if keyStatusRevision == revision { hasSavedKey = saved }
    }

    /// モデルの候補を、保存済みの接続先とキーで読み直す。force は利用者の明示の再取得。
    func refreshModels(force: Bool) async {
        let revision = models.connectionRevision
        let saved = await connection()
        guard models.connectionRevision == revision, !Task.isCancelled else { return }
        await models.refresh(connection: saved, force: force)
    }

    /// そのターンの接続。接続先と、その origin に保存されたキーがそろっていなければ nil（未設定）。
    func connection() async -> HermesConnection? {
        // 失敗した場合も書込みの完了を待ち、保存済みの接続先とキーを使う。
        while let write = pendingSave {
            _ = await write.result
            if pendingSave == write { pendingSave = nil }
        }
        guard let endpoint else { return nil }
        guard let credential = try? await credentials(HermesConnection.origin(of: endpoint)).load() else { return nil }
        return HermesConnection(endpoint: endpoint, credential: credential)
    }
}

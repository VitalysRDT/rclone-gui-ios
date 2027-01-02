//
//  RcloneCore.swift
//  Rclone GUI — Core
//
//  Singleton actor that exposes typed and raw access to rclone RPC.
//  Delegates to a concrete RcloneEngine (Librclone or Mock).
//
//  Usage:
//    let version = try await RcloneCore.shared.version()
//    let listJSON = try await RcloneCore.shared.rpcRaw("config/listremotes")
//

import Foundation

public actor RcloneCore {
    public static let shared = makeShared()

    private let engine: any RcloneEngine
    private var initialized = false

    // Singletons réutilisés pour tous les RPC : évite ~200-500µs d'allocation
    // par appel sous polling intensif (TransferQueue, FileProvider, MediaCache).
    private static let sharedEncoder = JSONEncoder()
    private static let sharedDecoder = JSONDecoder()

    // Cache court pour les RPC stables côté config (listremotes, dump).
    // Invalidé via invalidateConfigCache() à chaque modification de config.
    private var cachedRemoteNames: (value: [String], expires: Date)?
    private var cachedConfigDump: (value: [String: [String: String]], expires: Date)?
    private static let configCacheTTL: TimeInterval = 30

    /// Empty payload used by rc methods that accept no input.
    /// Defined at the actor level (not nested in a generic function,
    /// which Swift forbids).
    private struct EmptyInput: Encodable {}

    /// `true` when the in-process engine is the mock (no real librclone).
    /// Used by the UI to show a "mock mode" banner.
    public var isMockEngine: Bool {
        engine is MockRcloneEngine
    }

    public init(engine: any RcloneEngine) {
        self.engine = engine
    }

    // MARK: - Raw RPC

    /// Méthodes RPC à HAUTE FRÉQUENCE (polling) : leurs traces `→`/`←` noyaient
    /// les logs ET coûtaient deux hops sur l'actor `LogService` + une allocation
    /// de string à CHAQUE poll (500 ms job/status, 800 ms core/stats, bascule
    /// bwlimit…), soit une charge CPU/énergie permanente pendant un transfert.
    /// On saute la trace verbeuse pour elles — les erreurs restent loggées.
    private static let quietPollingMethods: Set<String> = [
        "job/status", "core/stats", "core/bwlimit", "core/version",
    ]

    nonisolated static func isSensitiveRPC(_ method: String) -> Bool {
        method.hasPrefix("config/") || method == "bridge/copyurl" || method == "bridge/pcloud-exchange"
    }

    /// Send a raw RPC call. Lazily initializes the engine on first use.
    public func rpcRaw(_ method: String, _ inputJSON: String = "{}") async throws -> String {
        try await ensureInit()
        let started = Date()
        let verbose = !Self.quietPollingMethods.contains(method)
        if verbose {
            let inputPreview = Self.isSensitiveRPC(method) ? "[redacted]" : String(inputJSON.prefix(200))
            await LogService.shared.log(
                .debug,
                category: "rpc",
                message: "→ \(method) input=\(inputPreview)"
            )
        }
        do {
            let result = try await engine.rpcRaw(method: method, inputJSON: inputJSON)
            if verbose {
                let ms = Int(Date().timeIntervalSince(started) * 1000)
                await LogService.shared.log(
                    .debug,
                    category: "rpc",
                    message: "← \(method) ok in \(ms)ms (\(result.count) bytes)"
                )
            }
            return result
        } catch {
            let ms = Int(Date().timeIntervalSince(started) * 1000)
            await LogService.shared.log(
                .error,
                category: "rpc",
                message: "✗ \(method) FAILED in \(ms)ms : \(Self.isSensitiveRPC(method) ? "[redacted]" : error.localizedDescription)"
            )
            throw error
        }
    }

    // MARK: - Typed RPC helpers

    /// Send an RPC with `Codable` input/output.
    public func rpc<I: Encodable, O: Decodable>(_ method: String, input: I) async throws -> O {
        let inputData = try Self.sharedEncoder.encode(input)
        let inputJSON = String(decoding: inputData, as: UTF8.self)
        // Route via rpcRaw so every typed RPC inherits the instrumentation
        // (timing, → / ← / ✗ console traces). Without this, only raw RPCs
        // were visible in the Xcode console and listing calls pretended to
        // never start.
        let outputJSON = try await rpcRaw(method, inputJSON)
        let outputData = Data(outputJSON.utf8)
        do {
            return try Self.sharedDecoder.decode(O.self, from: outputData)
        } catch {
            throw RcloneError.invalidJSON(method: method, raw: outputJSON, underlying: error)
        }
    }

    /// Send an RPC with no input.
    public func rpc<O: Decodable>(_ method: String) async throws -> O {
        return try await rpc(method, input: EmptyInput())
    }

    // MARK: - Convenience

    /// `core/version` → `version` field. Mis en cache : la version ne change
    /// JAMAIS pendant un run, et `liveSession` l'appelle comme sonde de vivacité
    /// avant CHAQUE vignette → c'était un RPC CGo par miniature (rafale au scroll
    /// d'une grille). Une fois connue, on la renvoie sans appel.
    private var cachedVersion: String?
    public func version() async throws -> String {
        if let cachedVersion { return cachedVersion }
        struct Response: Decodable { let version: String }
        let resp: Response = try await rpc("core/version")
        cachedVersion = resp.version
        return resp.version
    }

    /// `config/listremotes` → array of remote names. Cache 30s pour éviter
    /// les rafales lors des navigations Settings ↔ Remote ↔ Folder.
    public func listRemoteNames() async throws -> [String] {
        if let cached = cachedRemoteNames, cached.expires > Date() {
            return cached.value
        }
        struct Response: Decodable { let remotes: [String] }
        let resp: Response = try await rpc("config/listremotes")
        cachedRemoteNames = (resp.remotes, Date().addingTimeInterval(Self.configCacheTTL))
        return resp.remotes
    }

    /// Renvoie le `config/dump` complet (cache 30s, partagé avec les services).
    public func configDump() async throws -> [String: [String: String]] {
        if let cached = cachedConfigDump, cached.expires > Date() {
            return cached.value
        }
        let resp: [String: [String: String]] = try await rpc("config/dump")
        cachedConfigDump = (resp, Date().addingTimeInterval(Self.configCacheTTL))
        return resp
    }

    /// À appeler après création/édition/suppression de remote pour invalider
    /// les caches sans attendre l'expiration TTL.
    public func invalidateConfigCache() {
        cachedRemoteNames = nil
        cachedConfigDump = nil
    }

    /// Déchiffre une configuration rclone chiffrée nativement
    /// (`RCLONE_ENCRYPT_V0`, produite par `rclone config encryption set`)
    /// et renvoie l'INI en clair. Passe par le bridge Go — jamais par le
    /// chemin interactif de rclone, qui est fatal sur iOS.
    /// - Throws: `RcloneError.configPasswordRequired` si le mot de passe est vide,
    ///           `RcloneError.configPasswordIncorrect` s'il ne déchiffre pas.
    public func decryptEncryptedConfig(_ data: Data, password: String) async throws -> Data {
        guard !password.isEmpty else {
            throw RcloneError.configPasswordRequired
        }
        // Le bridge lit depuis un fichier : on écrit le blob dans un dossier
        // temporaire unique, supprimé quoi qu'il arrive.
        let tmpDir = FileManager.default.temporaryDirectory
            .appending(path: "rclone-gui-decrypt-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        let tmp = tmpDir.appending(path: "rclone.conf")
        try data.write(to: tmp, options: [.atomic, .completeFileProtection])

        let plaintext = try await engine.decryptConfig(path: tmp.path, password: password)
        return Data(plaintext.utf8)
    }

    /// Pointe le moteur sur une configuration vide après un wipe complet.
    /// Sans ça, librclone garde en mémoire les remotes déjà chargés et continue
    /// d'y répondre (`config/listremotes`, navigation) alors que le store
    /// chiffré a été supprimé — d'où des remotes encore « accessibles » après
    /// effacement. Best-effort : n'échoue jamais.
    public func resetToEmptyConfig() async {
        guard let caches = try? FileManager.default.url(
            for: .cachesDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: true
        ) else {
            invalidateConfigCache()
            return
        }
        let confURL = caches.appending(path: "rclone.conf")
        try? Data().write(to: confURL, options: [.atomic, .completeFileProtection])
        engine.setEnv(name: "RCLONE_CONFIG", value: confURL.path)
        if initialized {
            struct SetPathInput: Encodable { let path: String }
            if let payloadData = try? Self.sharedEncoder.encode(SetPathInput(path: confURL.path)) {
                let pathPayload = String(decoding: payloadData, as: UTF8.self)
                _ = try? await engine.rpcRaw(method: "config/setpath", inputJSON: pathPayload)
            }
        }
        invalidateConfigCache()
        await LogService.shared.log(
            .debug,
            category: "engine",
            message: "Configuration rclone réinitialisée (vide) après wipe"
        )
    }

    /// Rewrites the decrypted config file and points the running engine at it.
    /// Call after import or local config edits so long-lived tabs do not keep
    /// the previous `config/listremotes` / `config/dump` values.
    public func reloadConfigurationFromStore() async throws {
        let confURL = try await ConfigStore.shared.writeDecryptedToTempFile()
        let confPath = confURL.path
        engine.setEnv(name: "RCLONE_CONFIG", value: confPath)

        if initialized {
            struct SetPathInput: Encodable { let path: String }
            let payloadData = try Self.sharedEncoder.encode(SetPathInput(path: confPath))
            let pathPayload = String(decoding: payloadData, as: UTF8.self)
            _ = try await engine.rpcRaw(method: "config/setpath", inputJSON: pathPayload)
        } else {
            try await ensureInit()
        }

        invalidateConfigCache()
        await LogService.shared.log(
            .debug,
            category: "engine",
            message: "Configuration rclone rechargée depuis \(confPath)"
        )
    }

    // MARK: - Init

    private func ensureInit() async throws {
        guard !initialized else { return }
        // Resolve the config path used to boot librclone.
        //
        // • Config déjà importée → ConfigStore déchiffre l'enveloppe ChaChaPoly
        //   et écrit une copie en clair dans Caches/.
        // • AUCUNE config importée → on démarre le moteur sur une config VIDE
        //   au lieu d'abandonner. Sinon un premier lancement est un blocage
        //   œuf-et-poule : le catalogue STATIQUE `config/providers` et la
        //   création du tout premier remote (config/create écrit dans ce
        //   fichier runtime) exigent un moteur initialisé, alors même que le
        //   seul moyen de créer un remote EST le wizard. Le remote créé est
        //   ensuite re-chiffré dans le store (persistRuntimeConfigToStore),
        //   ce qui crée le store pour la première fois.
        //
        // Une config chiffrée nativement par rclone (RCLONE_ENCRYPT_V0) lève
        // toujours (configPasswordRequired) pour réclamer le mot de passe : elle
        // ne doit surtout pas démarrer silencieusement « vide ».
        let confPath: String
        if await ConfigStore.shared.hasStoredConf() {
            do {
                let confURL = try await ConfigStore.shared.writeDecryptedToTempFile()
                confPath = confURL.path
            } catch {
                await LogService.shared.log(
                    .error,
                    category: "engine",
                    message: "ConfigStore.writeDecryptedToTempFile a échoué : \(error.localizedDescription)"
                )
                throw error
            }
        } else {
            confPath = try Self.emptyRuntimeConfigPath()
            await LogService.shared.log(
                .info,
                category: "engine",
                message: "Aucune config importée — moteur démarré sur une config vide (catalogue + création du 1er remote possibles)"
            )
        }
        // RCLONE_CONFIG is intentionally set even though rclone v1.68 does
        // NOT honor it as a config path (it's only consulted at package
        // init() as a boolean to decide whether to skip mkdir of the
        // default config dir — see fs/config/config.go:254). We set it
        // anyway so the Diagnostic JSON surfaces the intended path.
        engine.setEnv(name: "RCLONE_CONFIG", value: confPath)
        try await engine.initialize()
        // The actual override that makes rclone read OUR file: invoke the
        // built-in `config/setpath` RPC, which calls config.SetConfigPath.
        // Initialize() only installs the storage handler; the file isn't
        // read until first config access, so setpath here is in time.
        struct SetPathInput: Encodable { let path: String }
        let payloadData = try Self.sharedEncoder.encode(SetPathInput(path: confPath))
        let pathPayload = String(decoding: payloadData, as: UTF8.self)
        _ = try await engine.rpcRaw(method: "config/setpath", inputJSON: pathPayload)
        initialized = true

        // Probe the engine for diagnostics. Best effort — failures here
        // are not fatal, the user just won't see version/remote count in
        // the in-app log.
        let diag = engine.diagnosticJSON()
        await LogService.shared.log(
            .info,
            category: "engine",
            message: "Initialized — confPath=\(confPath) diag=\(diag)"
        )
        if let version = try? await engine.rpcRaw(method: "core/version", inputJSON: "{}") {
            await LogService.shared.log(
                .debug,
                category: "engine",
                message: "core/version raw=\(version.prefix(200))"
            )
        }
        if let listRaw = try? await engine.rpcRaw(method: "config/listremotes", inputJSON: "{}") {
            await LogService.shared.log(
                .info,
                category: "engine",
                message: "config/listremotes : \(listRaw.prefix(400))"
            )
        }
    }

    /// Chemin d'un rclone.conf VIDE dans Caches/, créé s'il est absent. Sert à
    /// démarrer le moteur avant tout import de configuration, pour que le
    /// catalogue statique (`config/providers`) et la création du premier remote
    /// fonctionnent. Ne clobbe jamais un fichier runtime existant (il peut déjà
    /// contenir un remote créé plus tôt dans la session).
    private static func emptyRuntimeConfigPath() throws -> String {
        let caches = try FileManager.default.url(
            for: .cachesDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: true
        )
        let confURL = caches.appending(path: "rclone.conf")
        if !FileManager.default.fileExists(atPath: confURL.path) {
            try Data().write(to: confURL, options: [.atomic, .completeFileProtection])
        }
        return confURL.path
    }

    /// Returns the engine's diagnostic JSON. Surfaced in Settings → Diagnostic
    /// to help confirm that `RCLONE_CONFIG` is wired through to the Go runtime.
    public func diagnosticJSON() -> String {
        engine.diagnosticJSON()
    }



    // MARK: - Factory

    private static func makeShared() -> RcloneCore {
        #if canImport(RcloneKit)
        return RcloneCore(engine: LibrcloneEngine())
        #else
        // RcloneKit.xcframework absent. In DEBUG we keep a stubbed engine so the
        // SwiftUI previews and unit tests can run on bare simulators. In RELEASE
        // we refuse to ship a non-functional binary to the App Store.
        #if DEBUG
        return RcloneCore(engine: MockRcloneEngine())
        #else
        fatalError(
            "RcloneKit.xcframework is missing from the Release build. " +
            "MockRcloneEngine must never reach end users — link RcloneKit before archiving."
        )
        #endif
        #endif
    }
}

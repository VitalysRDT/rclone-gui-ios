//
//  PhotoSyncService.swift
//  Rclone GUI — Services
//
//  Opportunistic Photo Library backup. iOS decides when background work
//  actually runs, so this service is designed around idempotent scans and
//  resumable enqueueing rather than a permanent daemon.
//

#if os(iOS)
import BackgroundTasks
#endif
import CryptoKit
import Foundation
import Photos
import SwiftData
#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

public enum PhotoSyncAuthorizationState: String, Sendable, Equatable {
    case authorized
    case limited
    case denied
    case restricted
    case notDetermined
    case unknown

    public var isUsable: Bool {
        self == .authorized || self == .limited
    }
}

public struct PhotoSyncFilters: Sendable, Equatable {
    public var includePhotos: Bool
    public var includeVideos: Bool
    public var includeLivePhotos: Bool
    public var includeScreenshots: Bool
    public var includeSlowMo: Bool
    public var includePanoramas: Bool
    public var dateRangeStart: Date?
    public var dateRangeEnd: Date?
    /// `nil` ou ≤ 0 = pas de limite. Sert à exclure les vidéos plus longues
    /// que ce seuil — proxy pratique pour la taille (les vidéos longues sont
    /// les seuls fichiers vraiment lourds en pratique).
    public var maxVideoDurationSeconds: Double?

    public nonisolated init(
        includePhotos: Bool = true,
        includeVideos: Bool = true,
        includeLivePhotos: Bool = true,
        includeScreenshots: Bool = true,
        includeSlowMo: Bool = true,
        includePanoramas: Bool = true,
        dateRangeStart: Date? = nil,
        dateRangeEnd: Date? = nil,
        maxVideoDurationSeconds: Double? = nil
    ) {
        self.includePhotos = includePhotos
        self.includeVideos = includeVideos
        self.includeLivePhotos = includeLivePhotos
        self.includeScreenshots = includeScreenshots
        self.includeSlowMo = includeSlowMo
        self.includePanoramas = includePanoramas
        self.dateRangeStart = dateRangeStart
        self.dateRangeEnd = dateRangeEnd
        self.maxVideoDurationSeconds = maxVideoDurationSeconds
    }

    public nonisolated static let allEnabled = PhotoSyncFilters()

    public var isDefault: Bool {
        self == .allEnabled
    }
}

// Conformance Codable via extension avec init(from:) / encode(to:)
// explicitement nonisolated. Sans ça, le projet utilise MainActor
// comme default isolation et la conformance synthétisée hérite de
// MainActor, ce qui empêche son utilisation depuis un contexte
// nonisolated (loadFilters, JSONDecoder appelé hors MainActor).
extension PhotoSyncFilters: Codable {
    enum CodingKeys: String, CodingKey {
        case includePhotos, includeVideos, includeLivePhotos
        case includeScreenshots, includeSlowMo, includePanoramas
        case dateRangeStart, dateRangeEnd, maxVideoDurationSeconds
    }

    public nonisolated init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            includePhotos: try c.decodeIfPresent(Bool.self, forKey: .includePhotos) ?? true,
            includeVideos: try c.decodeIfPresent(Bool.self, forKey: .includeVideos) ?? true,
            includeLivePhotos: try c.decodeIfPresent(Bool.self, forKey: .includeLivePhotos) ?? true,
            includeScreenshots: try c.decodeIfPresent(Bool.self, forKey: .includeScreenshots) ?? true,
            includeSlowMo: try c.decodeIfPresent(Bool.self, forKey: .includeSlowMo) ?? true,
            includePanoramas: try c.decodeIfPresent(Bool.self, forKey: .includePanoramas) ?? true,
            dateRangeStart: try c.decodeIfPresent(Date.self, forKey: .dateRangeStart),
            dateRangeEnd: try c.decodeIfPresent(Date.self, forKey: .dateRangeEnd),
            maxVideoDurationSeconds: try c.decodeIfPresent(Double.self, forKey: .maxVideoDurationSeconds)
        )
    }

    public nonisolated func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(includePhotos, forKey: .includePhotos)
        try c.encode(includeVideos, forKey: .includeVideos)
        try c.encode(includeLivePhotos, forKey: .includeLivePhotos)
        try c.encode(includeScreenshots, forKey: .includeScreenshots)
        try c.encode(includeSlowMo, forKey: .includeSlowMo)
        try c.encode(includePanoramas, forKey: .includePanoramas)
        try c.encodeIfPresent(dateRangeStart, forKey: .dateRangeStart)
        try c.encodeIfPresent(dateRangeEnd, forKey: .dateRangeEnd)
        try c.encodeIfPresent(maxVideoDurationSeconds, forKey: .maxVideoDurationSeconds)
    }

    /// Compteur de filtres actifs (i.e. différents du défaut). Sert juste au
    /// libellé "Filtres (3)" dans le NavigationLink.
    public var activeCount: Int {
        var n = 0
        if !includePhotos { n += 1 }
        if !includeVideos { n += 1 }
        if !includeLivePhotos { n += 1 }
        if !includeScreenshots { n += 1 }
        if !includeSlowMo { n += 1 }
        if !includePanoramas { n += 1 }
        if dateRangeStart != nil || dateRangeEnd != nil { n += 1 }
        if let max = maxVideoDurationSeconds, max > 0 { n += 1 }
        return n
    }
}

/// Avancement live d'un batch rclone copy en cours, alimenté par
/// `core/stats` toutes les 500ms pendant la sync photo. Nil quand
/// aucun batch n'est actif.
/// Progression live de la commande « Vérifier l'intégrité sur le
/// remote » qui re-stat tous les assets déjà marqués completed/skipped
/// pour confirmer leur présence et leur hash MD5 sur le serveur.
public struct PhotoSyncVerifyProgress: Sendable, Equatable {
    public let totalToCheck: Int
    public let checked: Int
    public let verified: Int
    public let missing: Int
    public let mismatch: Int
    public let unsupported: Int
    public let isRunning: Bool

    public var percentage: Double {
        guard totalToCheck > 0 else { return 0 }
        return Double(checked) / Double(totalToCheck)
    }
}

public struct PhotoBatchLiveProgress: Sendable, Equatable {
    public let bytesTransferred: Int64
    public let bytesTotal: Int64
    public let speedBytesPerSec: Double
    public let etaSeconds: Int64?
    public let currentFilename: String?
    /// Liste complète des fichiers actuellement en cours de transfert
    /// côté rclone (vide si aucun ou rclone n'expose pas le détail).
    /// Permet d'afficher dans l'UI une vue type « transferts fichier
    /// par fichier » comme la sortie de `rclone copy --progress`.
    public let transferringFiles: [TransferringFile]

    public struct TransferringFile: Sendable, Equatable, Identifiable {
        public let name: String
        public let bytesTransferred: Int64
        public let bytesTotal: Int64
        public let speedBytesPerSec: Double
        public let etaSeconds: Int64?
        public var id: String { name }
    }
}

/// C2 : phase courante du pipeline live, observée par les Views pour
/// éviter le flash 200ms entre 2 batches où `liveBatchProgress` redevient
/// nil. Permet d'afficher « Préparation du prochain lot… » sur les
/// dernières lignes de fichier en `opacity(0.6)` au lieu de tout faire
/// disparaître.
public enum LiveBatchPhase: Sendable, Equatable {
    /// Aucun batch en cours, aucun pipeline en flight.
    case idle
    /// Sleep inter-batch / Phase 1 SwiftData / Phase 2a dédup pré-export
    /// / Phase 2 export PhotoKit / Phase 3 hash. Les dernières lignes
    /// transferringFiles du batch précédent sont conservées pour fluidité.
    case preparing(lastTransferringFiles: [PhotoBatchLiveProgress.TransferringFile], startedAt: Date)
    /// `uploadPreparedBatch` actif — c'est l'état canonique « rclone copy ».
    case uploading(PhotoBatchLiveProgress)
}

public struct PhotoSyncRunSummary: Sendable, Equatable {
    public let authorization: PhotoSyncAuthorizationState
    public let visibleAssetCount: Int
    public let indexedCount: Int
    public let newlyIndexedCount: Int
    public let enqueuedCount: Int
    public let pendingCount: Int
    public let activeCount: Int
    public let completedCount: Int
    public let failedCount: Int
    /// Photos en état terminal `.skipped` (asset supprimé/déplacé dans Photos,
    /// accès perdu, ou illisible). Jamais uploadées et jamais réessayées
    /// automatiquement — surfacées ici pour ne plus être un « trou » invisible
    /// qui laisse la barre plafonner sans explication.
    public let skippedCount: Int
    public let totalBytes: Int64
    public let transferredBytes: Int64
    public let averageBytesPerSecond: Double
    public let estimatedTimeRemaining: TimeInterval?
    public let pausedByUser: Bool
    /// Compteurs de la session de sync en cours pour afficher « X/Y
    /// photos uploadées » dans la bannière Transferts. Reset à chaque
    /// runPipeline.
    public let sessionUploaded: Int
    public let sessionInitialPending: Int
    /// ETA basé sur le débit en photos/s mesuré depuis le début de la
    /// session. nil avant le 1er batch complété ou si session inactive.
    public let sessionEstimatedRemaining: TimeInterval?

    public var isLimitedAccess: Bool {
        authorization == .limited
    }

    public var byteProgress: Double {
        guard totalBytes > 0 else { return 0 }
        return min(1.0, Double(transferredBytes) / Double(totalBytes))
    }

    /// Progression « X/Y » de la session en cours (0..1) ou nil si pas
    /// de session active.
    public var sessionProgress: Double? {
        guard sessionInitialPending > 0 else { return nil }
        return min(1.0, Double(sessionUploaded) / Double(sessionInitialPending))
    }

    // MARK: - Unified display counters (used by every PhotoSync surface)

    /// Effective total photo count for the X/Y display: the cumulative
    /// pipeline length (completed + active + pending + failed) bounded
    /// below by the discovered library size (`indexedCount`). Failed are
    /// included so the user doesn't "lose" them visually.
    public var effectiveTotal: Int {
        max(completedCount + activeCount + pendingCount + failedCount + skippedCount, indexedCount)
    }

    /// Travail réellement en cours ou à faire (hors `.skipped`, terminal). Sert
    /// à afficher « N restantes » de façon honnête : atteint 0 quand il ne reste
    /// que des ignorées, au lieu de rester bloqué à `total - completed`.
    public var outstandingCount: Int {
        pendingCount + activeCount + failedCount
    }

    /// Monotonic 0..1 progress ratio. Combined with the service-side ratchet,
    /// this never decreases mid-session even if the indexer discovers new
    /// pending photos — fixing the "ça reset" perception.
    public var displayProgress: Double {
        let total = effectiveTotal
        guard total > 0 else { return 0 }
        return min(1.0, Double(completedCount) / Double(total))
    }

    /// Localized status label "X / Y photos · N restantes". Used by both
    /// the Transfers card and the Settings progress bar so they show
    /// identical text.
    public var displayLabel: String {
        let total = effectiveTotal
        if total > 0 {
            var label = String(localized: "\(completedCount) / \(total) photos uploadées")
            if outstandingCount > 0 {
                label += String(localized: " · \(outstandingCount) restantes")
            }
            // Explique le plateau : les ignorées ne sont ni terminées ni en
            // attente, elles n'apparaissaient nulle part avant ce correctif.
            if skippedCount > 0 {
                label += String(localized: " · \(skippedCount) ignorées")
            }
            return label
        }
        if indexedCount > 0 {
            return String(localized: "\(indexedCount) élément(s) indexé(s)")
        }
        return String(localized: "Aucun élément en attente")
    }

    /// True if any PhotoSync activity has happened (used to decide whether
    /// the Transfers tab should show the activity card at all).
    public var hasTrackedPhotoSyncWork: Bool {
        indexedCount > 0
            || pendingCount > 0
            || activeCount > 0
            || completedCount > 0
            || failedCount > 0
            || totalBytes > 0
            || transferredBytes > 0
            || pausedByUser
    }
}

struct PhotoSyncLimits: Sendable, Equatable {
    var indexSaveBatchSize = 250
    /// Sweet spot empirique : 10 photos par batch. Tester 50, 85, 200
    /// a systématiquement fait dégénérer les exports (PhotoKit
    /// déprio dès qu'il y a 50+ records .exporting dans la queue
    /// SwiftData, même avec concurrence limitée à 2). Avec batch=10
    /// + concurrence=4, exports stables à ~80ms/photo, T_prep ~6s,
    /// 1 batch / 30s en SFTP — c'est la config qui MARCHE.
    var enqueueBatchSize = 10
    /// Cap réel par batch rclone copy. Aligné sur enqueueBatchSize.
    var maxActiveUploads = 10
    var maxRetries = 3

    static let standard = PhotoSyncLimits()
}

struct PhotoSyncCandidate: Sendable, Equatable {
    let localIdentifier: String
    let mediaType: String
    let creationDate: Date?
    /// Fingerprint pré-export, calculé pendant le scan PhotoKit (sans
    /// télécharger les bytes iCloud). Format :
    /// `<localIdentifier>#<modificationDateEpochMs>#<byteCount>`.
    /// Sert à la Phase 2a (`prepareBatch`) pour skipper les doublons
    /// AVANT d'envoyer l'export PHAssetResourceManager — qui sinon
    /// déclenche le téléchargement iCloud complet, même pour un asset
    /// qui sera `.skipped`. Optionnel pour les anciens enregistrements
    /// déjà persistés (legacy) → fallback hash post-export MD5.
    let contentFingerprint: String?
}

private struct PhotoSyncIndexResult: Sendable {
    let visibleAssetCount: Int
    let newlyIndexedCount: Int
}

private struct PhotoSyncCounts {
    let indexed: Int
    let pending: Int
    let active: Int
    let completed: Int
    let failed: Int
    /// Assets en état terminal `.skipped` (asset supprimé/déplacé, accès Photos
    /// perdu, ou illisible) — jamais uploadés, jamais réessayés automatiquement.
    /// Comptés à part pour ne plus les faire passer pour « en attente ».
    let skipped: Int
    let totalBytes: Int64
    let transferredBytes: Int64
}

private struct PhotoSyncScanResult: Sendable {
    let visibleAssetCount: Int
    let candidates: [PhotoSyncCandidate]
}

/// Bridges Swift task cancellation to PhotoKit's request-ID based API.
/// A PhotoKit data request may be downloading an iCloud original, so abandoning its
/// continuation would leave large exports running after the user tapped Cancel.
private nonisolated final class PhotoAssetWriteRequestState: @unchecked Sendable {
    private let lock = NSLock()
    private var requestID: PHAssetResourceDataRequestID?
    private var cancellationRequested = false

    nonisolated init() {}

    nonisolated func setRequestID(_ requestID: PHAssetResourceDataRequestID) {
        lock.lock()
        self.requestID = requestID
        let shouldCancel = cancellationRequested
        lock.unlock()
        if shouldCancel {
            PHAssetResourceManager.default().cancelDataRequest(requestID)
        }
    }

    nonisolated func cancel() {
        lock.lock()
        cancellationRequested = true
        let requestID = self.requestID
        lock.unlock()
        if let requestID {
            PHAssetResourceManager.default().cancelDataRequest(requestID)
        }
    }
}

/// Serializes PhotoKit's data callbacks into a file and remembers the first
/// disk error so the completion handler can resume the async continuation once.
private nonisolated final class PhotoAssetDataWriter: @unchecked Sendable {
    private let lock = NSLock()
    private let handle: FileHandle
    private var writeError: Error?

    nonisolated init(target: URL) throws {
        guard FileManager.default.createFile(atPath: target.path, contents: nil) else {
            throw CocoaError(.fileWriteUnknown)
        }
        handle = try FileHandle(forWritingTo: target)
    }

    nonisolated func append(_ data: Data) {
        lock.lock()
        defer { lock.unlock() }
        guard writeError == nil else { return }
        do {
            try handle.write(contentsOf: data)
        } catch {
            writeError = error
        }
    }

    nonisolated func finish(requestError: Error?) -> Error? {
        lock.lock()
        defer { lock.unlock() }
        do {
            try handle.close()
        } catch where writeError == nil {
            writeError = error
        } catch {}
        return writeError ?? requestError
    }
}

@MainActor
public final class PhotoSyncService: NSObject, PHPhotoLibraryChangeObserver {
    public static let shared = PhotoSyncService()

    public nonisolated static let processingIdentifier = "com.rougetet.rclone-gui.photo-sync"

    #if os(macOS)
    /// Planificateur d'activité d'arrière-plan macOS (équivalent BGProcessingTask).
    private lazy var backgroundActivityScheduler = NSBackgroundActivityScheduler(
        identifier: PhotoSyncService.processingIdentifier
    )
    #endif

    private let limits = PhotoSyncLimits.standard
    private var modelContext: ModelContext?
    private var observerRegistered = false
    private var isSyncing = false
    /// Cooperative stop flag shared by pause, cancel, and album-scope changes.
    /// The task that called `startFullSync()` is owned by the caller, so a
    /// separate flag is required to interrupt it from another UI task.
    private var isRunStopRequested = false
    /// The producer owns PhotoKit exports while the consumer uploads the
    /// previous batch. Keeping the task lets pause/cancel propagate Swift task
    /// cancellation all the way to PHAssetResourceManager.
    private var pipelineProducerTask: Task<Void, Never>?
    /// PhotoSync uses a direct rclone `sync/copy` job rather than TransferQueue.
    /// Remember its ID so Cancel can call `job/stop` immediately.
    private var activeRcloneJobID: Int?
    private var observerSyncTask: Task<Void, Never>?
    private var continuationTask: Task<Void, Never>?
    /// Rolling sample of (timestamp, transferredBytes) used to compute the
    /// instantaneous throughput and ETA shown in the hero card. Capped to the
    /// last 30 s by pruning on each insert so it stays O(n) in time, not in
    /// session length. Lives in-memory only — restarted from zero on cold launch.
    private var throughputSamples: [(date: Date, bytes: Int64)] = []
    private let throughputWindow: TimeInterval = 30

    /// Progression live du batch rclone copy en cours. Mise à jour par
    /// `waitForRcloneJob` à chaque tick de polling, lue par
    /// `statusSnapshot` pour qu'elle apparaisse dans la hero card de
    /// PhotoSyncSettingsView (bar de progression + débit + ETA).
    /// `nil` entre deux batches.
    public private(set) var liveBatchProgress: PhotoBatchLiveProgress?

    /// C2 : phase courante du pipeline. Évolue idle → preparing →
    /// uploading → preparing → … → idle. Permet aux Views de continuer
    /// à afficher les transferringFiles entre 2 batches au lieu d'avoir
    /// un flash vide pendant ~200ms (le temps que Phase 1/2a/2/3 du
    /// batch suivant exporte).
    public private(set) var liveBatchPhase: LiveBatchPhase = .idle

    /// Progression live de la vérification d'intégrité remote. Nil quand
    /// aucune vérif n'est en cours. La UI peut poll cette valeur dans sa
    /// boucle .task pour afficher X/Y et le détail (verified, missing, …).
    public private(set) var verifyProgress: PhotoSyncVerifyProgress?

    /// Exposition publique de isSyncing pour que TransfersView garde la
    /// bannière live affichée même pendant l'inter-batch (200ms où
    /// liveBatchProgress redevient nil entre deux sync/copy).
    public var isSyncingPublic: Bool { isSyncing }

    /// Timestamp du dernier `indexLibrary()` complet. Permet de skipper
    /// le scan PhotoKit (coûteux : ~1-2s sur 18k photos) entre deux
    /// batches consécutifs — l'index ne change pas significativement
    /// en 60s, et photoLibraryDidChange réinitialise déjà ce cache.
    private var lastFullIndexAt: Date?
    private static let indexCacheTTL: TimeInterval = 60

    /// Timestamp (haute résolution) du moment où le dernier sync/copy
    /// rclone s'est terminé. Sert à mesurer dans `enqueuePending`
    /// combien de temps a duré la « préparation du prochain batch »
    /// (marquage .completed + sleep 200ms + re-entry runSync + auth +
    /// indexLibrary). Catégorie `batch-perf`. nil avant le 1er batch.
    private var lastBatchEndedAt: ContinuousClock.Instant?

    /// Invalide le cache d'index — force un scan PhotoKit complet au
    /// prochain runSync. Appelé par photoLibraryDidChange et après un
    /// changement de filtres / album.
    public func invalidateIndexCache() { lastFullIndexAt = nil }

    /// Vrai tant qu'un sync/copy rclone est actif. Sert au pipeline
    /// pour réduire la concurrence des exports PhotoKit pendant un
    /// upload SFTP (4 → 2) afin de ne pas saturer le CPU/réseau.
    private var isUploadingBatch = false

    /// Concurrence d'exports PhotoKit : 4 si pas d'upload en cours
    /// (full speed), 2 si un sync/copy tourne (anti-saturation). C'est
    /// le motif observé empiriquement : avec 4 exports + 1 upload SFTP
    /// les exports passent de 80ms à 17000ms à cause de la contention.
    private var exportConcurrencyForCurrentLoad: Int {
        // Sweet spot empirique CONFIRMÉ par les logs prod (commit
        // 733a1a3 / 67cf208) : 4 idle / 2 active. Le débat 4 IA a
        // proposé 2/1 mais en prod c'est PIRE car PhotoKit déprio
        // dès qu'il y a trop de records .exporting en file —
        // l'ennemi c'est le nombre total en queue, pas la concurrence.
        isUploadingBatch ? 2 : 4
    }

    /// Compteur global de la session en cours. uploadedThisSession est
    /// incrémenté à chaque batch upload réussi. Reset quand une nouvelle
    /// session démarre (premier batch d'un cycle). Sert au compteur
    /// « X / Y photos » affiché dans la bannière Transferts.
    public private(set) var uploadedThisSession: Int = 0
    public private(set) var sessionInitialPending: Int = 0
    public private(set) var sessionStartedAt: Date?

    /// Ratchet de l'affichage X/Y : le total visible et le compteur de
    /// photos uploadées ne descendent JAMAIS pendant une session — même
    /// si l'indexer découvre soudainement 1000 nouvelles photos.
    /// Reset à 0 entre 2 cycles complets (`resetSessionCounters`).
    /// Évite la perception « ça reset » signalée par l'utilisateur.
    private var ratchetTotal: Int = 0
    private var ratchetCompleted: Int = 0

    /// Cache des compteurs SwiftData. `photoSyncCounts()` est appelée par
    /// chaque `statusSnapshot` (≈4 s par View, 10 s par stats heartbeat) ;
    /// sans cache, c'est 6 `fetchCount` + 1 scan complet `Transfer`
    /// (potentiellement des milliers de lignes) à chaque tick. Avec un
    /// TTL d'1 s, on coupe 5/6 des appels SwiftData sans jamais voir
    /// l'UI se désynchroniser de plus d'une seconde — c'est moins que
    /// la cadence de polling. Invalidé par les saves du pipeline.
    private var countsCache: (counts: PhotoSyncCounts, computedAt: Date)?
    private static let countsCacheTTL: TimeInterval = 1.0

    /// Marque le cache compteurs comme stale. À appeler après chaque
    /// modification de PhotoSyncAsset.status (Phase 1, Phase 3, upload
    /// success/fail, transferDidFinish, reconcile, verify, retry, clear).
    private func invalidateCountsCache() {
        countsCache = nil
    }

    /// Reset les compteurs de session — appelé au début d'un cycle
    /// drainant (runPipeline). Initialise sessionInitialPending au
    /// nombre de pending courant pour avoir un dénominateur stable.
    private func resetSessionCounters(pendingNow: Int) {
        uploadedThisSession = 0
        sessionInitialPending = pendingNow
        sessionStartedAt = Date()
        // Reset le ratchet : nouvelle session = nouveau cycle X/Y.
        ratchetTotal = 0
        ratchetCompleted = 0
    }

    /// Cap dur à 10 photos. La fenêtre adaptative ne sert plus que
    /// si l'espace tmp est CRITIQUEMENT bas (descend jusqu'à 5).
    nonisolated static func adaptiveBatchSize(_ requested: Int) -> Int {
        let hardCap = 10
        let nominal = min(requested, hardCap)
        let bytesPerPhotoEstimate: UInt64 = 8 * 1024 * 1024 // 8 MB
        let attrs = try? FileManager.default.attributesOfFileSystem(
            forPath: NSTemporaryDirectory()
        )
        guard let attrs, let freeNum = attrs[.systemFreeSize] as? NSNumber else {
            return nominal
        }
        let free = freeNum.uint64Value
        let allowedBytes = free / 4
        let allowedCount = Int(allowedBytes / bytesPerPhotoEstimate)
        return max(5, min(nominal, allowedCount))
    }

    /// Convertit un délai `ContinuousClock` depuis `since` en millisecondes
    /// entières. Utilisé par les logs `[batch-perf]`.
    nonisolated static func elapsedMs(since: ContinuousClock.Instant) -> Int {
        let dur = ContinuousClock.now - since
        // dur.components.seconds + attoseconds → ms
        let s = dur.components.seconds
        let atto = dur.components.attoseconds
        return Int(s) * 1000 + Int(atto / 1_000_000_000_000_000)
    }

    /// Formatter partagé pour les timestamps `HH:mm:ss.SSS` des logs
    /// `[batch-perf]`. Statique pour éviter de recréer un formatter à
    /// chaque log dans la boucle d'exports parallèles.
    nonisolated static let perfTimeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss.SSS"
        f.locale = Locale(identifier: "en_US_POSIX")
        return f
    }()

    /// Préfixe `[HH:mm:ss.SSS]` à insérer en tête de chaque message
    /// `[batch-perf]` pour visualiser le chevauchement des exports
    /// parallèles. Toujours basé sur l'horloge système (heure réelle),
    /// indépendamment de ContinuousClock.
    nonisolated static func perfTs() -> String {
        "[" + perfTimeFormatter.string(from: Date()) + "]"
    }
    /// Periodic safety net that re-kicks the continuation if it ever stalls
    /// (e.g. transferDidFinish failed to match a remotePath because of a
    /// path-normalisation drift, or the queue dropped a callback). Set up
    /// once per attach() and torn down implicitly on app termination.
    private var heartbeatTask: Task<Void, Never>?

    private override init() {
        super.init()
    }

    // MARK: - Setup

    public func attach(modelContext: ModelContext) {
        guard self.modelContext !== modelContext else { return }
        self.modelContext = modelContext
        Task { await registerPhotoObserverIfNeeded() }
        startHeartbeatIfNeeded()
    }

    /// Start the recovery heartbeat. The loop wakes every 15s; if there are
    /// pending records, it reconciles orphans and relaunches the chain. This
    /// is the safety net for the case where `transferDidFinish` fails to match
    /// a record (path drift, queue glitch, app cold-start dropping poll tasks),
    /// which would otherwise leave the pipeline silently stuck — the exact
    /// symptom of "ça ne rajoute pas ceux en attente si je ne vais pas dans
    /// réglage".
    private func startHeartbeatIfNeeded() {
        guard heartbeatTask == nil else { return }
        heartbeatTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(15))
                guard let self else { return }
                await self.heartbeatTick()
            }
        }
    }

    private func heartbeatTick() async {
        guard isEnabled, configuredRemote != nil else { return }
        guard !isSyncing else { return }
        // Rien à relancer si l'utilisateur a mis la sync en pause, ou si la
        // politique énergie/réseau la bloque : sans ce garde, le battement (15 s)
        // appelait quand même runSync qui ne faisait que logguer « ignorée :
        // pause » à chaque fois — réveils + logs inutiles (ex. 18 556 en attente).
        guard !isPausedByUser, canStartNewWork else { return }

        // First, recycle any asset whose Transfer counterpart is terminal or
        // missing — these would otherwise inflate `active` and block the
        // pipeline forever (the previous design's silent failure mode).
        let recycled = reconcileOrphanedAssets()
        if recycled > 0 {
            await LogService.shared.log(
                .info,
                category: "photos",
                message: "Heartbeat : \(recycled) asset(s) orphelin(s) repris."
            )
        }

        let pending = (try? pendingWorkCount(includeFailedRetries: true)) ?? 0
        // We deliberately don't gate on active==0. Even with N records still
        // genuinely active, if there's pending work and we're under the active
        // ceiling, we should be enqueuing more — the runSync internal cap does
        // the right thing. The previous gate was the bug that made the user
        // see "ne rajoute pas ceux en attente".
        guard pending > 0 else { return }

        await LogService.shared.log(
            .info,
            category: "photos",
            message: "Heartbeat photo sync : \(pending) en attente, relance auto."
        )
        shouldContinueUntilEmpty = true
        _ = await runSync(
            requestedLimit: limits.enqueueBatchSize,
            continueUntilEmpty: true,
            includeFailedRetries: true
        )
    }

    /// Resume an interrupted full sync if one was in flight when the app
    /// last quit. Reads the persisted `shouldContinueUntilEmpty` flag and the
    /// pending count from SwiftData; if there's still work to do, kick off a
    /// background `startFullSync()` so the user doesn't have to revisit
    /// Settings to tap "Synchroniser" every time.
    ///
    /// Idempotent and cheap: returns immediately when sync is disabled, no
    /// remote is configured, or no pending records remain.
    public func resumeIfNeeded() async {
        guard isEnabled, configuredRemote != nil else { return }
        // Critical: reconcile before counting. Records that were `.enqueued`
        // when the app quit are orphaned at launch — TransferQueue.pollLoop
        // doesn't survive a relaunch, so transferDidFinish was never called.
        // Without this remap, the orphan records would inflate `active` count
        // and prevent the heartbeat from re-kicking the pipeline forever.
        let recovered = reconcileOrphanedAssets()
        if recovered > 0 {
            await LogService.shared.log(
                .info,
                category: "photos",
                message: "Reconciliation au lancement : \(recovered) asset(s) orphelin(s) remis en file."
            )
        }
        let pending = (try? pendingWorkCount(includeFailedRetries: true)) ?? 0
        guard shouldContinueUntilEmpty || pending > 0 else { return }
        await LogService.shared.log(
            .info,
            category: "photos",
            message: "Reprise auto de la synchro photos au lancement (pending=\(pending))."
        )
        _ = await startFullSync()
    }

    /// Walk every `PhotoSyncAsset` whose status is `.enqueued` or `.exporting`
    /// and reconcile it with the matching `Transfer` record:
    ///
    ///  - Transfer is `.completed` → mark the asset `.completed` (the missed
    ///    callback we never got to deliver)
    ///  - Transfer is `.failed` → mark `.failed` + bump retryCount
    ///  - No Transfer found, or it's older than `staleAfter` and not `.running`
    ///    → reset asset to `.pending` so the next runSync picks it up
    ///  - Transfer is genuinely still `.running` with a recent attempt → leave it
    ///
    /// Returns the number of records that were moved back to `.pending`. The
    /// caller uses this as a signal that the pipeline can resume.
    @discardableResult
    private func reconcileOrphanedAssets() -> Int {
        guard let modelContext else { return 0 }

        // Anything still claiming to be active. We keep the fetchLimit high
        // because at relaunch every previously-active asset shows up here,
        // not just maxActiveUploads worth.
        let activeDescriptor = FetchDescriptor<PhotoSyncAsset>(
            predicate: #Predicate { $0.statusRaw == "enqueued" || $0.statusRaw == "exporting" }
        )
        guard let activeAssets = try? modelContext.fetch(activeDescriptor),
              !activeAssets.isEmpty else { return 0 }

        // Pull only photoLibrary Transfers in matching statuses; we filter
        // in memory because SwiftData #Predicate can't express
        // "destinationPath in [String]". On exclut .pending et .paused qui
        // ne matchent jamais le destinationPath d'un asset enqueued/exporting.
        // Budget B5 : cap à 200 et fenêtre temporelle 1h — les transfers
        // plus vieux sont assurément terminaux (staleAfter = 3min) et ne
        // sont pas pertinents pour la réconciliation. Sort startedAt desc
        // pour que les plus récents gagnent la collision sur
        // destinationPath en cas de retry.
        let oneHourAgo = Date().addingTimeInterval(-3600)
        var transferDescriptor = FetchDescriptor<Transfer>(
            predicate: #Predicate {
                $0.sourceKindRaw == "photoLibrary"
                && $0.startedAt >= oneHourAgo
                && ($0.statusRaw == "running"
                    || $0.statusRaw == "completed"
                    || $0.statusRaw == "failed")
            },
            sortBy: [SortDescriptor(\.startedAt, order: .reverse)]
        )
        transferDescriptor.fetchLimit = 200
        let allTransfers = (try? modelContext.fetch(transferDescriptor)) ?? []
        // Premier wins (sort desc → le plus récent), pas le dernier.
        let transfersByPath: [String: Transfer] = Dictionary(
            allTransfers.map { ($0.destinationPath, $0) },
            uniquingKeysWith: { first, _ in first }
        )

        let staleAfter: TimeInterval = 3 * 60  // 3 minutes
        let now = Date()
        var resetCount = 0

        for asset in activeAssets {
            // No remote paths recorded yet (asset was claimed by enqueuePending
            // but the upload call threw before append) → safe to reset.
            guard !asset.remotePaths.isEmpty else {
                asset.status = .pending
                resetCount += 1
                continue
            }

            // For multi-resource assets (paired video + photo), all transfers
            // must be terminal for us to call the asset finished.
            let transfers = asset.remotePaths.compactMap { transfersByPath[$0] }

            // No matching Transfer found at all (purged, never enqueued) → recycle.
            if transfers.count != asset.remotePaths.count {
                asset.status = .pending
                asset.lastError = "Transfer correspondant introuvable, remis en file."
                resetCount += 1
                continue
            }

            let allCompleted = transfers.allSatisfy { $0.status == .completed }
            let anyFailed = transfers.contains { $0.status == .failed }
            let allTerminal = transfers.allSatisfy { $0.status == .completed || $0.status == .failed }
            let staleAttempt = (now.timeIntervalSince(asset.lastAttemptAt ?? .distantPast)) > staleAfter

            if allCompleted {
                asset.status = .completed
                asset.completedAt = .now
                asset.lastError = nil
            } else if anyFailed && allTerminal {
                asset.status = .failed
                asset.retryCount += 1
                asset.lastError = transfers.first { $0.status == .failed }?.lastError
                    ?? String(localized: "Upload PhotoSync échoué")
            } else if staleAttempt {
                // Some transfers still .running but the last attempt is old —
                // most likely an orphan (poll task dropped at app relaunch).
                // Reset to .pending so the next pass re-enqueues fresh.
                asset.status = .pending
                asset.lastError = "Pipeline interrompu, repris automatiquement."
                resetCount += 1
            }
        }
        try? modelContext.save()
        return resetCount
    }

    /// Corps de travail d'une passe de synchro en arrière-plan. Partagé entre le
    /// handler BGProcessingTask (iOS) et NSBackgroundActivityScheduler (macOS),
    /// pour qu'iOS et macOS exécutent strictement la même logique de drain.
    private func runBackgroundPass() async {
        if shouldContinueUntilEmpty {
            _ = await runSync(
                requestedLimit: limits.enqueueBatchSize,
                continueUntilEmpty: true,
                includeFailedRetries: false
            )
        } else {
            await syncNow(limit: limits.enqueueBatchSize)
        }
    }

    #if os(iOS)
    public nonisolated func registerBackgroundTasks() {
        BGTaskScheduler.shared.register(
            forTaskWithIdentifier: Self.processingIdentifier,
            using: nil
        ) { task in
            guard let task = task as? BGProcessingTask else {
                task.setTaskCompleted(success: false)
                return
            }
            Task { @MainActor in
                await PhotoSyncService.shared.handleProcessingTask(task)
            }
        }
    }

    public func scheduleBackgroundProcessing() {
        guard isEnabled, configuredRemote != nil else { return }
        let request = BGProcessingTaskRequest(identifier: Self.processingIdentifier)
        request.requiresNetworkConnectivity = true
        request.requiresExternalPower = requiresExternalPower
        request.earliestBeginDate = Date(timeIntervalSinceNow: 20 * 60)
        try? BGTaskScheduler.shared.submit(request)
    }
    #elseif os(macOS)
    // macOS n'a pas BGTaskScheduler : on utilise NSBackgroundActivityScheduler,
    // qui respecte automatiquement les conditions d'énergie/thermiques (analogue
    // à requiresExternalPower). Pas d'enregistrement préalable requis.
    public nonisolated func registerBackgroundTasks() {}

    public func scheduleBackgroundProcessing() {
        guard isEnabled, configuredRemote != nil else { return }
        let scheduler = backgroundActivityScheduler
        scheduler.repeats = true
        scheduler.interval = 20 * 60
        scheduler.tolerance = 5 * 60
        scheduler.qualityOfService = .background
        scheduler.schedule { completion in
            Task { @MainActor in
                await PhotoSyncService.shared.runBackgroundPass()
                completion(.finished)
            }
        }
    }
    #else
    public nonisolated func registerBackgroundTasks() {}
    public func scheduleBackgroundProcessing() {}
    #endif

    // MARK: - Settings

    public var isEnabled: Bool {
        get { UserDefaults.standard.bool(forKey: "photoSync.enabled") }
        set {
            UserDefaults.standard.set(newValue, forKey: "photoSync.enabled")
            if newValue {
                Task { await registerPhotoObserverIfNeeded() }
                scheduleBackgroundProcessing()
            }
        }
    }

    public var configuredRemote: String? {
        let value = UserDefaults.standard.string(forKey: "photoSync.remote") ?? ""
        return value.isEmpty ? nil : value
    }

    public var configuredFolder: String {
        UserDefaults.standard.string(forKey: "photoSync.folder") ?? "Phototheque"
    }

    public var requiresExternalPower: Bool {
        get {
            if UserDefaults.standard.object(forKey: "photoSync.requiresExternalPower") == nil {
                return true
            }
            return UserDefaults.standard.bool(forKey: "photoSync.requiresExternalPower")
        }
        set { UserDefaults.standard.set(newValue, forKey: "photoSync.requiresExternalPower") }
    }

    public var allowsCellular: Bool {
        get { UserDefaults.standard.bool(forKey: "photoSync.allowsCellular") }
        set { UserDefaults.standard.set(newValue, forKey: "photoSync.allowsCellular") }
    }

    private var shouldContinueUntilEmpty: Bool {
        get { UserDefaults.standard.bool(forKey: "photoSync.continueUntilEmpty") }
        set { UserDefaults.standard.set(newValue, forKey: "photoSync.continueUntilEmpty") }
    }

    /// Active media filters. Stored as JSON in `UserDefaults` so the scan
    /// task (nonisolated static) can load them without taking a MainActor hop.
    /// Modifying invalidates the next scan only — already-indexed assets keep
    /// their current status.
    public var filters: PhotoSyncFilters {
        get {
            guard let data = UserDefaults.standard.data(forKey: "photoSync.filters.v1"),
                  let decoded = try? JSONDecoder().decode(PhotoSyncFilters.self, from: data) else {
                return .allEnabled
            }
            return decoded
        }
        set {
            if let data = try? JSONEncoder().encode(newValue) {
                UserDefaults.standard.set(data, forKey: "photoSync.filters.v1")
            }
        }
    }

    nonisolated public static func loadFilters() -> PhotoSyncFilters {
        guard let data = UserDefaults.standard.data(forKey: "photoSync.filters.v1"),
              let decoded = try? JSONDecoder().decode(PhotoSyncFilters.self, from: data) else {
            return .allEnabled
        }
        return decoded
    }

    /// Persisted user-initiated pause. Distinct from the policy suspension
    /// (battery/network) so the pipeline doesn't auto-resume when the device
    /// is plugged in — only an explicit "Reprendre" tap lifts this.
    public var isPausedByUser: Bool {
        get { UserDefaults.standard.bool(forKey: "photoSync.pausedByUser") }
        set { UserDefaults.standard.set(newValue, forKey: "photoSync.pausedByUser") }
    }

    /// User-facing pause. Stops new work, cancels the current PhotoKit producer,
    /// and stops the direct rclone PhotoSync job. The indexed queue is retained
    /// so Resume can continue from the same scope.
    public func pausePhotoSync() async {
        guard !isPausedByUser else { return }
        isPausedByUser = true
        requestCurrentRunStop()
        await stopActiveRcloneJobIfNeeded()
        await waitForCurrentRunToStop()
        // E7 : Live Activity transition immédiate (force bypass throttle).
        #if os(iOS)
        if #available(iOS 16.2, *) {
            let counts = photoSyncCounts()
            let total = max(counts.completed + counts.pending + counts.active + counts.failed, counts.indexed)
            await PhotoSyncLiveActivity.shared.update(
                .init(
                    completed: counts.completed,
                    total: total,
                    currentFilename: nil,
                    speedBytesPerSec: 0,
                    etaSeconds: nil,
                    bytesTransferred: counts.transferredBytes,
                    bytesTotal: counts.totalBytes,
                    isPaused: true,
                    phase: .paused
                ),
                force: true
            )
        }
        #endif
        await LogService.shared.log(.info, category: "photos", message: "Synchro photos en pause (utilisateur).")
    }

    /// Lift the user pause. Restores TransferQueue bandwidth from the user
    /// preference and re-kicks the pipeline if there's still work to do.
    public func resumePhotoSync() async {
        guard isPausedByUser else { return }
        isPausedByUser = false
        isRunStopRequested = false
        // E7 : Live Activity transition immédiate (force bypass throttle).
        #if os(iOS)
        if #available(iOS 16.2, *) {
            let counts = photoSyncCounts()
            let total = max(counts.completed + counts.pending + counts.active + counts.failed, counts.indexed)
            await PhotoSyncLiveActivity.shared.update(
                .init(
                    completed: counts.completed,
                    total: total,
                    currentFilename: nil,
                    speedBytesPerSec: 0,
                    etaSeconds: nil,
                    bytesTransferred: counts.transferredBytes,
                    bytesTotal: counts.totalBytes,
                    isPaused: false,
                    phase: .uploading
                ),
                force: true
            )
        }
        #endif
        await LogService.shared.log(.info, category: "photos", message: "Synchro photos reprise.")
        if isEnabled, configuredRemote != nil {
            shouldContinueUntilEmpty = true
            scheduleContinuationIfNeeded()
        }
    }

    /// Stop PhotoSync completely and discard its local run state. Already
    /// uploaded remote files are deliberately untouched. The feature is
    /// disabled so the heartbeat/photo observer cannot immediately recreate
    /// the 13k-item queue before the user changes albums or destination.
    ///
    /// Returns the number of local PhotoSyncAsset rows removed.
    @discardableResult
    public func cancelPhotoSync() async -> Int {
        isEnabled = false
        isPausedByUser = false
        shouldContinueUntilEmpty = false
        observerSyncTask?.cancel()
        observerSyncTask = nil
        requestCurrentRunStop()

        await stopActiveRcloneJobIfNeeded()
        await waitForCurrentRunToStop()

        guard let modelContext else {
            resetRunPresentationState()
            isRunStopRequested = false
            return 0
        }

        // Stop any legacy per-file PhotoSync transfers that may still exist
        // from an older app version before deleting their local history.
        let transferDescriptor = FetchDescriptor<Transfer>(
            predicate: #Predicate { $0.sourceKindRaw == "photoLibrary" }
        )
        let photoTransfers = (try? modelContext.fetch(transferDescriptor)) ?? []
        for transfer in photoTransfers where transfer.status == .running
            || transfer.status == .pending
            || transfer.status == .enqueued
            || transfer.status == .paused {
            await TransferQueue.shared.cancel(transfer)
        }

        let assetDescriptor = FetchDescriptor<PhotoSyncAsset>()
        let assets = (try? modelContext.fetch(assetDescriptor)) ?? []
        for asset in assets {
            modelContext.delete(asset)
        }
        for transfer in photoTransfers {
            modelContext.delete(transfer)
        }
        try? modelContext.save()

        // Exported originals are disposable cache files. They must not survive
        // a cancelled scope and be mistaken for the next run's staging data.
        if let stagingRoot = try? Self.stagingDirectory() {
            try? FileManager.default.removeItem(at: stagingRoot)
        }

        resetRunPresentationState()
        invalidateIndexCache()
        invalidateCountsCache()
        isRunStopRequested = false

        await LogService.shared.log(
            .info,
            category: "photos",
            message: "Synchro photos annulée : \(assets.count) élément(s) retiré(s) de la file locale. Les fichiers distants sont conservés."
        )
        return assets.count
    }

    /// Apply an album picker change immediately. If a run is still using the
    /// old selection, stop that run before another batch can be uploaded. The
    /// next start prunes the persistent index to the new album scope.
    public func albumSelectionDidChange() {
        invalidateIndexCache()
        guard isSyncing else { return }
        requestCurrentRunStop()
        Task { @MainActor in
            await self.stopActiveRcloneJobIfNeeded()
        }
    }

    private func requestCurrentRunStop() {
        isRunStopRequested = true
        shouldContinueUntilEmpty = false
        continuationTask?.cancel()
        continuationTask = nil
        pipelineProducerTask?.cancel()
    }

    private func stopActiveRcloneJobIfNeeded() async {
        guard let jobID = activeRcloneJobID else { return }
        try? await TransferService.shared.stopJob(jobID: jobID)
    }

    private func waitForCurrentRunToStop() async {
        while isSyncing {
            try? await Task.sleep(for: .milliseconds(50))
        }
    }

    private func checkRunInterruption() throws {
        if isRunStopRequested || isPausedByUser || !isEnabled {
            throw CancellationError()
        }
        try Task.checkCancellation()
    }

    private func resetRunPresentationState() {
        uploadedThisSession = 0
        sessionInitialPending = 0
        sessionStartedAt = nil
        ratchetTotal = 0
        ratchetCompleted = 0
        throughputSamples = []
        liveBatchProgress = nil
        liveBatchPhase = .idle
        lastBatchEndedAt = nil
        pipelineBuffer = []
        pipelineProducerDone = false
    }

    /// Move every `.failed` asset back to `.pending` and reset attempt counters,
    /// then kick a full sync so they get re-tried right away. Returns the
    /// number of assets recycled.
    @discardableResult
    public func retryFailedAssets() async -> Int {
        guard let modelContext else { return 0 }
        let descriptor = FetchDescriptor<PhotoSyncAsset>(
            predicate: #Predicate { $0.statusRaw == "failed" }
        )
        let failed = (try? modelContext.fetch(descriptor)) ?? []
        guard !failed.isEmpty else { return 0 }
        for asset in failed {
            asset.status = .pending
            asset.retryCount = 0
            asset.lastError = nil
        }
        try? modelContext.save()
        await LogService.shared.log(.info, category: "photos", message: "Reprise de \(failed.count) asset(s) en échec.")
        if isEnabled, configuredRemote != nil, !isPausedByUser {
            shouldContinueUntilEmpty = true
            _ = await runSync(
                requestedLimit: limits.enqueueBatchSize,
                continueUntilEmpty: true,
                includeFailedRetries: true
            )
        }
        return failed.count
    }

    /// Recycle les assets `.skipped` (asset supprimé/déplacé, accès Photos perdu,
    /// illisible) en `.pending` puis relance une sync. Utile après avoir re-accordé
    /// « Toutes les photos » (les skips 3303 « accès refusé » redeviennent valides).
    /// Les skips définitifs (asset réellement disparu) repasseront en `.skipped`
    /// en une passe — pas de boucle. Renvoie le nombre d'assets recyclés.
    @discardableResult
    public func retrySkippedAssets() async -> Int {
        guard let modelContext else { return 0 }
        let descriptor = FetchDescriptor<PhotoSyncAsset>(
            predicate: #Predicate { $0.statusRaw == "skipped" }
        )
        let skipped = (try? modelContext.fetch(descriptor)) ?? []
        guard !skipped.isEmpty else { return 0 }
        for asset in skipped {
            asset.status = .pending
            asset.retryCount = 0
            asset.lastError = nil
        }
        try? modelContext.save()
        await LogService.shared.log(.info, category: "photos", message: "Reprise de \(skipped.count) asset(s) ignoré(s).")
        if isEnabled, configuredRemote != nil, !isPausedByUser {
            shouldContinueUntilEmpty = true
            _ = await runSync(
                requestedLimit: limits.enqueueBatchSize,
                continueUntilEmpty: true,
                includeFailedRetries: true
            )
        }
        return skipped.count
    }

    /// Permanently drop every `.failed` asset row so the historique stops
    /// reporting them. Does NOT re-enqueue them — use `retryFailedAssets` for
    /// that. Returns the number of rows deleted.
    @discardableResult
    public func clearFailedAssets() -> Int {
        guard let modelContext else { return 0 }
        let descriptor = FetchDescriptor<PhotoSyncAsset>(
            predicate: #Predicate { $0.statusRaw == "failed" }
        )
        let failed = (try? modelContext.fetch(descriptor)) ?? []
        for asset in failed {
            modelContext.delete(asset)
        }
        try? modelContext.save()
        return failed.count
    }

    public func configure(enabled: Bool, remote: String?, folder: String, requiresPower: Bool, allowsCellular: Bool) {
        let previousRemote = UserDefaults.standard.string(forKey: "photoSync.remote") ?? ""
        let previousFolder = UserDefaults.standard.string(forKey: "photoSync.folder") ?? ""
        let newRemote = remote ?? ""
        let newFolder = folder.isEmpty ? "Phototheque" : folder

        UserDefaults.standard.set(enabled, forKey: "photoSync.enabled")
        UserDefaults.standard.set(newRemote, forKey: "photoSync.remote")
        UserDefaults.standard.set(newFolder, forKey: "photoSync.folder")
        self.requiresExternalPower = requiresPower
        self.allowsCellular = allowsCellular

        // Quand l'utilisateur change le remote cible (ou le dossier), les
        // photos déjà marquées "completed" pointaient vers l'ANCIEN remote.
        // Sans reset, elles ne seraient jamais uploadées sur le nouveau et
        // l'utilisateur croirait sa photothèque sauvegardée alors qu'elle
        // est ailleurs. On bascule en .pending + reset des remotePaths
        // pour forcer une ré-indexation au prochain scan.
        let remoteChanged = !previousRemote.isEmpty && previousRemote != newRemote
        let folderChanged = !previousFolder.isEmpty && previousFolder != newFolder
        if remoteChanged || folderChanged {
            Task { @MainActor in
                resetUploadedAssetsForReindex(
                    previousRemote: previousRemote,
                    newRemote: newRemote,
                    previousFolder: previousFolder,
                    newFolder: newFolder
                )
            }
        }

        if !enabled {
            shouldContinueUntilEmpty = false
            continuationTask?.cancel()
            continuationTask = nil
        }
        if enabled {
            Task { await registerPhotoObserverIfNeeded() }
            scheduleBackgroundProcessing()
        }
    }

    /// Remet les photos `completed`/`failed` en `pending` quand le remote
    /// ou le dossier cible change, pour que la prochaine sync ré-uploade
    /// l'historique vers la nouvelle destination. Les paths distants
    /// stockés sont aussi vidés (ils pointaient vers l'ancien remote).
    @MainActor
    private func resetUploadedAssetsForReindex(
        previousRemote: String,
        newRemote: String,
        previousFolder: String,
        newFolder: String
    ) {
        guard let modelContext else { return }
        let descriptor = FetchDescriptor<PhotoSyncAsset>(
            predicate: #Predicate { $0.statusRaw == "completed" || $0.statusRaw == "failed" }
        )
        guard let assets = try? modelContext.fetch(descriptor), !assets.isEmpty else { return }
        for asset in assets {
            asset.status = .pending
            asset.remotePaths = []
            asset.remoteHash = nil
            asset.verificationStatus = nil
            asset.lastError = nil
            asset.lastAttemptAt = nil
            asset.completedAt = nil
            asset.retryCount = 0
        }
        try? modelContext.save()
        Task {
            await LogService.shared.log(
                .info,
                category: "photos",
                message: "Cible photos changée (\(previousRemote)/\(previousFolder) → \(newRemote)/\(newFolder)) : \(assets.count) photos repassées en pending pour ré-upload"
            )
        }
    }

    // MARK: - Sync

    @discardableResult
    public func syncNow(limit: Int = 10) async -> PhotoSyncRunSummary {
        let summary = await runSync(requestedLimit: limit, continueUntilEmpty: false, includeFailedRetries: true)
        #if os(iOS) || os(macOS)
        await postSyncCompleteNotification(uploaded: summary.completedCount, failed: summary.failedCount)
        #endif
        return summary
    }

    @discardableResult
    public func startFullSync() async -> PhotoSyncRunSummary {
        shouldContinueUntilEmpty = true
        let summary = await runSync(
            requestedLimit: limits.enqueueBatchSize,
            continueUntilEmpty: true,
            includeFailedRetries: true
        )
        #if os(iOS) || os(macOS)
        await postSyncCompleteNotification(uploaded: summary.completedCount, failed: summary.failedCount)
        #endif
        return summary
    }

    public func currentSummary() async -> PhotoSyncRunSummary {
        await statusSnapshot()
    }

    private func runSync(
        requestedLimit: Int,
        continueUntilEmpty: Bool,
        includeFailedRetries: Bool
    ) async -> PhotoSyncRunSummary {
        guard !isSyncing else { return await statusSnapshot() }
        guard isEnabled, let remote = configuredRemote else { return await statusSnapshot() }
        guard !isPausedByUser else {
            await LogService.shared.log(.info, category: "photos", message: "Synchro photos ignorée : mise en pause par l'utilisateur.")
            return await statusSnapshot()
        }
        guard canStartNewWork else {
            await LogService.shared.log(.info, category: "photos", message: "Synchro photos suspendue par la politique energie/reseau.")
            scheduleBackgroundProcessing()
            return await statusSnapshot()
        }

        // A previous pause/scope-change may have stopped the last run. This is
        // the first point at which a genuinely new run owns the pipeline.
        isRunStopRequested = false
        isSyncing = true
        // Bypass throttle 512KB/s tant qu'une sync photo tourne (couvre
        // toute la durée — export + sync/copy + verify), pas seulement
        // un batch isolé. Sans ça l'UserActivityMonitor remettait le
        // bwlimit entre deux batches dès qu'un tap était détecté.
        TransferQueue.shared.incrementActivityBypass()
        // E7 : démarre la Live Activity pour les vrais cycles complets
        // (continueUntilEmpty == true). Les `syncNow(limit:)` one-shot
        // sont trop courts pour mériter une activité dédiée.
        #if os(iOS)
        if continueUntilEmpty, #available(iOS 16.2, *) {
            await PhotoSyncLiveActivity.shared.start(
                remoteLabel: remote,
                backendKind: "rclone",
                initialState: .init(
                    completed: 0,
                    total: 0,
                    currentFilename: nil,
                    speedBytesPerSec: 0,
                    etaSeconds: nil,
                    bytesTransferred: 0,
                    bytesTotal: 0,
                    isPaused: false,
                    phase: .preparing
                )
            )
        }
        #endif
        defer {
            isSyncing = false
            TransferQueue.shared.decrementActivityBypass()
            scheduleBackgroundProcessing()
            // E7 : ferme la Live Activity. Auto-dismiss 30s sur succès,
            // immédiat sur cancel/erreur.
            #if os(iOS)
            if #available(iOS 16.2, *) {
                Task { @MainActor in
                    let counts = self.photoSyncCounts()
                    await PhotoSyncLiveActivity.shared.end(
                        terminalState: .init(
                            completed: counts.completed,
                            total: max(counts.completed + counts.pending + counts.active + counts.failed, counts.indexed),
                            currentFilename: nil,
                            speedBytesPerSec: 0,
                            etaSeconds: nil,
                            bytesTransferred: counts.transferredBytes,
                            bytesTotal: counts.totalBytes,
                            isPaused: self.isPausedByUser,
                            phase: counts.failed > 0 && counts.pending == 0 && counts.active == 0 ? .failed : .completed
                        ),
                        reason: .successAutoDismiss
                    )
                }
            }
            #endif
        }

        do {
            let authorizationStatus = try await ensurePhotoAuthorization()
            try checkRunInterruption()
            let prunedCount = try pruneIndexOutsideCurrentAlbumSelection()
            if prunedCount > 0 {
                await LogService.shared.log(
                    .info,
                    category: "photos",
                    message: "Sélection d'albums appliquée : \(prunedCount) élément(s) hors sélection retiré(s) de l'index local."
                )
            }
            let indexResult = try await indexLibrary()
            try checkRunInterruption()
            let enqueuedCount: Int
            if continueUntilEmpty {
                // Mode pipeline rclone-like : on prépare le batch N+1
                // pendant que sync/copy(N) tourne. Drainage complet,
                // re-loop intégré donc on n'a PAS besoin de
                // scheduleContinuationIfNeeded en sortie.
                enqueuedCount = await runPipeline(
                    remote: remote,
                    folder: configuredFolder,
                    requestedLimit: requestedLimit,
                    includeFailedRetries: includeFailedRetries
                )
            } else {
                // Mode 1-shot : 1 batch unique, sans pipeline.
                if let prepared = try await prepareBatch(
                    remote: remote,
                    folder: configuredFolder,
                    requestedLimit: requestedLimit,
                    includeFailedRetries: includeFailedRetries
                ) {
                    await uploadPreparedBatch(prepared, remote: remote, folder: configuredFolder)
                    enqueuedCount = prepared.enqueuedCount
                } else {
                    enqueuedCount = 0
                }
            }
            let summary = await statusSnapshot(
                authorizationStatus: authorizationStatus,
                visibleAssetCount: indexResult.visibleAssetCount,
                newlyIndexedCount: indexResult.newlyIndexedCount,
                enqueuedCount: enqueuedCount
            )
            if continueUntilEmpty {
                // Pipeline a déjà drainé toutes les pending (boucle while
                // interne). Plus besoin de scheduleContinuationIfNeeded
                // — c'était la source du bug 2-runSync-concurrents
                // (heartbeat tickait pendant le sleep 200ms et lançait
                // un 2e runSync en parallèle).
                finishFullSyncIfDrained(summary)
            }
            return summary
        } catch is CancellationError {
            // Pause, Cancel, album change, or parent-task cancellation. This is
            // expected control flow, never a red error in Logs.
            return await statusSnapshot()
        } catch {
            await LogService.shared.log(.error, category: "photos", message: "Synchro photos impossible : \(error.localizedDescription)")
            return await statusSnapshot()
        }
    }

    #if os(iOS)
    private func handleProcessingTask(_ task: BGProcessingTask) async {
        var expired = false
        task.expirationHandler = {
            expired = true
        }
        await runBackgroundPass()
        task.setTaskCompleted(success: !expired)
    }
    #endif

    private func ensurePhotoAuthorization() async throws -> PHAuthorizationStatus {
        let status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        switch status {
        case .authorized, .limited:
            return status
        case .notDetermined:
            let newStatus = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
            if newStatus == .authorized || newStatus == .limited { return newStatus }
            throw PhotoSyncError.authorizationDenied
        default:
            throw PhotoSyncError.authorizationDenied
        }
    }

    private func registerPhotoObserverIfNeeded() async {
        guard isEnabled, !observerRegistered else { return }
        let status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        guard status == .authorized || status == .limited else { return }
        PHPhotoLibrary.shared().register(self)
        observerRegistered = true
    }

    /// Quand `false`, l'observation Photos reste active (pour qu'on puisse
    /// quand même afficher des compteurs à jour) mais n'auto-déclenche pas
    /// `startFullSync`. Le user lance lui-même via le bouton ou la prochaine
    /// fenêtre BG.
    public var autoSyncOnImport: Bool {
        get {
            if UserDefaults.standard.object(forKey: "photoSync.autoSyncOnImport") == nil {
                return true
            }
            return UserDefaults.standard.bool(forKey: "photoSync.autoSyncOnImport")
        }
        set { UserDefaults.standard.set(newValue, forKey: "photoSync.autoSyncOnImport") }
    }

    nonisolated public func photoLibraryDidChange(_ changeInstance: PHChange) {
        Task { @MainActor in
            // Invalide le cache d'index — il y a vraiment du nouveau à
            // découvrir côté PhotoKit, le scan complet redevient utile.
            PhotoSyncService.shared.invalidateIndexCache()
            guard PhotoSyncService.shared.isEnabled else { return }
            guard PhotoSyncService.shared.autoSyncOnImport else { return }
            guard !PhotoSyncService.shared.isPausedByUser else { return }
            PhotoSyncService.shared.observerSyncTask?.cancel()
            PhotoSyncService.shared.observerSyncTask = Task { @MainActor in
                // Debounce so a Photos burst (10 photos imported at once)
                // doesn't kick off 10 separate full syncs racing each other.
                try? await Task.sleep(for: .seconds(3))
                // Use startFullSync() — not syncNow(limit:N) — so newly added
                // photos drain to the end without the user reopening Settings.
                // syncNow stops after one batch; startFullSync sets the
                // continueUntilEmpty flag and chains automatically.
                await PhotoSyncService.shared.startFullSync()
            }
        }
    }

    private func indexLibrary() async throws -> PhotoSyncIndexResult {
        guard let modelContext else {
            return PhotoSyncIndexResult(visibleAssetCount: 0, newlyIndexedCount: 0)
        }

        // Skip le scan PhotoKit si on l'a fait il y a < 60s. C'est le
        // chemin chaud entre deux batches de continuation : sans ça,
        // chaque batch démarre par un scan complet de 18k+ photos
        // (~1-2s) avant même de pouvoir exporter quoi que ce soit, ce
        // qui crée le "Préparation du prochain batch…" long visible.
        // photoLibraryDidChange invalide ce cache via lastFullIndexAt
        // = nil quand la photothèque change.
        if let last = lastFullIndexAt, Date().timeIntervalSince(last) < Self.indexCacheTTL {
            await LogService.shared.log(
                .debug,
                category: "batch-perf",
                message: "\(Self.perfTs()) indexLibrary cache=HIT (skip scan)"
            )
            return PhotoSyncIndexResult(visibleAssetCount: 0, newlyIndexedCount: 0)
        }

        let indexStarted = ContinuousClock.now
        await LogService.shared.log(
            .debug,
            category: "batch-perf",
            message: "\(Self.perfTs()) indexLibrary scan PhotoKit start"
        )
        let existingIDs = try await indexedIdentifiers()
        let scan = try await Task.detached(priority: .utility) {
            try Task.checkCancellation()
            return Self.scanPhotoLibrary(excluding: existingIDs)
        }.value
        lastFullIndexAt = Date()
        let indexMs = Self.elapsedMs(since: indexStarted)
        await LogService.shared.log(
            .debug,
            category: "batch-perf",
            message: "\(Self.perfTs()) indexLibrary cache=MISS, scan PhotoKit en \(indexMs)ms (\(scan.candidates.count) nouveaux candidats)"
        )
        guard !scan.candidates.isEmpty else {
            return PhotoSyncIndexResult(visibleAssetCount: scan.visibleAssetCount, newlyIndexedCount: 0)
        }

        for batch in Self.batches(scan.candidates, size: limits.indexSaveBatchSize) {
            for candidate in batch {
                let record = PhotoSyncAsset(
                    localIdentifier: candidate.localIdentifier,
                    mediaType: candidate.mediaType,
                    creationDate: candidate.creationDate
                )
                // B1 : persiste le fingerprint pré-export dans
                // `contentHash` (champ jusqu'ici inutilisé). Permet
                // la dédup Phase 2a avant le moindre download iCloud.
                record.contentHash = candidate.contentFingerprint
                modelContext.insert(record)
            }
            try modelContext.save()
            await Task.yield()
        }
        return PhotoSyncIndexResult(
            visibleAssetCount: scan.visibleAssetCount,
            newlyIndexedCount: scan.candidates.count
        )
    }

    private func indexedIdentifiers() async throws -> Set<String> {
        guard let modelContext else { return [] }
        var ids = Set<String>()
        var offset = 0
        let pageSize = 1_000

        while true {
            var descriptor = FetchDescriptor<PhotoSyncAsset>(
                sortBy: [SortDescriptor(\.localIdentifier, order: .forward)]
            )
            descriptor.fetchLimit = pageSize
            descriptor.fetchOffset = offset
            let records = try modelContext.fetch(descriptor)
            ids.formUnion(records.map(\.localIdentifier))
            guard records.count == pageSize else { break }
            offset += records.count
            await Task.yield()
        }

        return ids
    }

    /// Remove persisted rows that are outside the currently selected albums.
    /// This is essential when the user first indexed the whole library and
    /// later narrows the scope: filtering only newly discovered candidates
    /// would leave the old 13k-item pending queue eligible for upload.
    private func pruneIndexOutsideCurrentAlbumSelection() throws -> Int {
        #if os(iOS) || os(macOS)
        guard let modelContext,
              let eligibleIDs = Self.eligibleAssetIDs() else { return 0 }
        let assets = try modelContext.fetch(FetchDescriptor<PhotoSyncAsset>())
        let outsideIDs = Self.identifiersOutsideSelectedAlbums(
            indexedIdentifiers: Set(assets.map(\.localIdentifier)),
            eligibleIdentifiers: eligibleIDs
        )
        guard !outsideIDs.isEmpty else { return 0 }
        for asset in assets where outsideIDs.contains(asset.localIdentifier) {
            modelContext.delete(asset)
        }
        try modelContext.save()
        invalidateCountsCache()
        return outsideIDs.count
        #else
        return 0
        #endif
    }

    /// Pure scope helper kept internal for regression tests. A nil eligible set
    /// means no album is selected, so the entire library remains in scope.
    nonisolated static func identifiersOutsideSelectedAlbums(
        indexedIdentifiers: Set<String>,
        eligibleIdentifiers: Set<String>?
    ) -> Set<String> {
        guard let eligibleIdentifiers else { return [] }
        return indexedIdentifiers.subtracting(eligibleIdentifiers)
    }

    /// Prépare un batch (phase 1+2+3) sans lancer le sync/copy.
    /// Renvoie nil si rien à préparer. Le caller doit ensuite appeler
    /// `uploadPreparedBatch` pour lancer le sync/copy — ce découpage
    /// permet de PIPELINER (préparer le batch N+1 pendant que N upload).
    private func prepareBatch(
        remote: String,
        folder: String,
        requestedLimit: Int,
        includeFailedRetries: Bool
    ) async throws -> PreparedBatch? {
        guard let modelContext else { return nil }
        try checkRunInterruption()
        let prepStarted = ContinuousClock.now
        await LogService.shared.log(
            .info,
            category: "batch-perf",
            message: "\(Self.perfTs()) enqueuePending start (requestedLimit=\(requestedLimit))"
        )
        // Délai depuis la fin du sync/copy précédent. Couvre marquage
        // .completed, sleep 200ms, re-entry runSync, auth, indexLibrary.
        let interBatchMs: Int = lastBatchEndedAt.map { Self.elapsedMs(since: $0) } ?? 0
        lastBatchEndedAt = nil

        // Cap = enqueueBatchSize uniquement. L'ancien
        // `enqueueCapacity(activeCount:)` était pertinent quand on
        // poussait N copyfile concurrents via TransferQueue ; depuis
        // qu'on fait 1 seul sync/copy par batch via le pipeline, le
        // cap activeCount provoquait un bug critique : pendant qu'un
        // batch était en .enqueued (10 records), capacity tombait à 0
        // → producer voyait nil → croyait avoir fini → pipeline #1
        // se terminait → heartbeat relançait pipeline #2 → conflit
        // sur le batchDir résiduel + Swift.CancellationError sur
        // l'upload en cours.
        let limit = requestedLimit
        guard limit > 0 else { return nil }

        let fetchPendingStarted = ContinuousClock.now
        var pendingDescriptor = FetchDescriptor<PhotoSyncAsset>(
            predicate: #Predicate { $0.statusRaw == "pending" },
            sortBy: [SortDescriptor(\.creationDate, order: .forward)]
        )
        pendingDescriptor.fetchLimit = limit
        var records = try modelContext.fetch(pendingDescriptor)
        let fetchPendingMs = Self.elapsedMs(since: fetchPendingStarted)

        var fetchFailedMs = 0
        if includeFailedRetries && records.count < limit {
            let fetchFailedStarted = ContinuousClock.now
            var failedDescriptor = FetchDescriptor<PhotoSyncAsset>(
                predicate: #Predicate { $0.statusRaw == "failed" },
                sortBy: [SortDescriptor(\.creationDate, order: .forward)]
            )
            failedDescriptor.fetchLimit = 500
            let retryableFailures = try modelContext.fetch(failedDescriptor)
                .filter { $0.retryCount < limits.maxRetries }
                .prefix(limit - records.count)
            records.append(contentsOf: retryableFailures)
            fetchFailedMs = Self.elapsedMs(since: fetchFailedStarted)
        }

        var eligibleMs = 0
        #if os(iOS) || os(macOS)
        let eligibleStarted = ContinuousClock.now
        if let eligibleIDs = Self.eligibleAssetIDs() {
            records = records.filter { eligibleIDs.contains($0.localIdentifier) }
        }
        eligibleMs = Self.elapsedMs(since: eligibleStarted)
        #endif

        guard !records.isEmpty else { return nil }

        // Mode rclone copy batché : on prépare un dossier temporaire qui
        // reproduit l'arborescence remote cible (sans le préfixe
        // baseFolder), on y déplace les fichiers exportés de PhotoKit,
        // puis on lance UN seul `sync/copy /tmp/batchDir remote:baseFolder`
        // équivalent à `rclone copy /tmp/batchDir remote:baseFolder` en
        // CLI — rclone gère lui-même la parallélisation, le retry et le
        // skip-if-already-uploaded.
        let batchDir = FileManager.default.temporaryDirectory
            .appending(path: "rclonePhotoBatch-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: batchDir, withIntermediateDirectories: true)
        var preparationCompleted = false
        defer {
            if !preparationCompleted {
                // A stopped producer may have persisted `.exporting`/`.enqueued`
                // just before cancellation. Restore those rows so Pause can resume
                // and remove their now-invalid temporary paths.
                for record in records where record.status == .exporting || record.status == .enqueued {
                    record.status = .pending
                    record.remotePaths = []
                }
                try? modelContext.save()
                invalidateCountsCache()
                try? FileManager.default.removeItem(at: batchDir)
            }
        }
        // NB : pas de `defer { removeItem(batchDir) }` ici — c'est
        // uploadPreparedBatch qui supprime le batchDir une fois le
        // sync/copy terminé. Sans ce changement, le batch était
        // supprimé dès que prepareBatch retournait → erreur rclone
        // « directory not found » au moment du sync/copy.
        var batchedRecords: [(asset: PhotoSyncAsset, remotePaths: [String], bytes: Int64)] = []

        var enqueuedCount = 0
        // Compteurs de perf pour le log de synthèse `[batch-perf]`.
        var exportTotalMs = 0
        var exportCount = 0
        var hashTotalMs = 0
        var hashCount = 0
        var moveTotalMs = 0
        var saveTotalMs = 0
        var dedupSkips = 0

        // Phase 1 : marque tous les records .exporting d'un coup + 1 seul
        // save SwiftData (vs 1 par record auparavant).
        await LogService.shared.log(
            .info,
            category: "batch-perf",
            message: "\(Self.perfTs()) phase1 mark .exporting (\(records.count) records)"
        )
        for record in records {
            try checkRunInterruption()
            record.status = .exporting
            record.lastAttemptAt = .now
            record.lastError = nil
        }
        let phase1Save = ContinuousClock.now
        try? modelContext.save()
        saveTotalMs += Self.elapsedMs(since: phase1Save)
        await LogService.shared.log(
            .info,
            category: "batch-perf",
            message: "\(Self.perfTs()) phase1 done (save=\(Self.elapsedMs(since: phase1Save))ms)"
        )

        // Phase 2a (B1) : dédup PRÉ-export par fingerprint. Avant de
        // lancer le moindre PHAssetResourceManager.writeData (qui
        // déclencherait un téléchargement iCloud), on cherche si un
        // asset déjà `.completed` partage le même `contentHash`. Si
        // oui, on copie ses `remotePaths` et on bascule directement
        // en `.skipped` — économise potentiellement plusieurs Go de
        // bande passante iCloud sur les bibliothèques avec doublons
        // (asset partagé entre albums, photo cloud + photo locale, etc.).
        let phase2aStarted = ContinuousClock.now
        var phase2aSkipped = 0
        var recordsToExport: [PhotoSyncAsset] = []
        recordsToExport.reserveCapacity(records.count)
        for record in records {
            try checkRunInterruption()
            guard let fingerprint = record.contentHash, !fingerprint.isEmpty else {
                // Pas de fingerprint (asset indexé avant B1, ou KVC
                // fileSize indisponible) → fallback Phase 3 MD5.
                recordsToExport.append(record)
                continue
            }
            if let duplicate = findCompletedDuplicate(
                contentFingerprint: fingerprint,
                excluding: record.localIdentifier
            ) {
                record.status = .skipped
                record.remotePaths = duplicate.remotePaths
                record.byteCount = duplicate.byteCount
                record.completedAt = .now
                record.lastError = nil
                phase2aSkipped += 1
                dedupSkips += 1
                continue
            }
            recordsToExport.append(record)
        }
        if phase2aSkipped > 0 {
            // Save batché pour les transitions `.skipped` (sinon Phase 3
            // ne voit pas les changements en cas d'interruption).
            let phase2aSave = ContinuousClock.now
            try? modelContext.save()
            saveTotalMs += Self.elapsedMs(since: phase2aSave)
        }
        let phase2aMs = Self.elapsedMs(since: phase2aStarted)
        await LogService.shared.log(
            .info,
            category: "batch-perf",
            message: "\(Self.perfTs()) phase2a pre-dedup skipped=\(phase2aSkipped)/\(records.count) in \(phase2aMs)ms"
        )
        // À partir d'ici, `records` n'est utilisé que pour l'itération
        // Phase 3 (qui filtre via exportResults). On ne touche pas à
        // `records` pour préserver l'ordre/itération existante : la
        // boucle Phase 3 sautera les .skipped puisqu'ils n'ont pas
        // d'entrée dans `exportResults`.
        let identifiersForExport = recordsToExport.map { $0.localIdentifier }
        guard !identifiersForExport.isEmpty else {
            // Tous les records étaient des doublons : on a déjà
            // appliqué `.skipped`. Aucun batch à uploader (rien à
            // mettre dans `batchDir`).
            let totalPrepMs = Self.elapsedMs(since: prepStarted)
            await LogService.shared.log(
                .info,
                category: "batch-perf",
                message: "\(Self.perfTs()) T_prep=\(totalPrepMs)ms (full-dedup batch, \(phase2aSkipped) skipped) → 0 photos à uploader"
            )
            try? FileManager.default.removeItem(at: batchDir)
            preparationCompleted = true
            return nil
        }

        // Phase 2 : exports PhotoKit en PARALLÈLE (concurrence adaptative).
        // 4 si idle, 2 si un upload sync/copy tourne en concurrence
        // (sinon les exports se mettent à throttler à 1-17s/photo à cause
        // de la saturation CPU+réseau SFTP).
        // B1 : on n'exporte QUE `identifiersForExport` (records qui ont
        // survécu à la dédup Phase 2a — pas les doublons déjà .skipped).
        let concurrencyLimit = exportConcurrencyForCurrentLoad
        let identifiers = identifiersForExport
        let exportsStarted = ContinuousClock.now
        await LogService.shared.log(
            .info,
            category: "batch-perf",
            message: "\(Self.perfTs()) phase2 exports start (limit=\(concurrencyLimit), n=\(identifiers.count))"
        )
        let exportResults: [String: Result<[ExportedResource], Error>] = await withTaskGroup(
            of: (String, Result<[ExportedResource], Error>, Int).self
        ) { group in
            var result: [String: Result<[ExportedResource], Error>] = [:]
            var nextIndex = 0
            let totalCount = identifiers.count
            // Amorce les `concurrencyLimit` premières tâches.
            while nextIndex < min(concurrencyLimit, totalCount) {
                let id = identifiers[nextIndex]
                let idx = nextIndex
                await LogService.shared.log(
                    .debug,
                    category: "batch-perf",
                    message: "\(Self.perfTs()) export #\(idx + 1)/\(totalCount) start id=\(id.suffix(10))"
                )
                group.addTask {
                    let started = ContinuousClock.now
                    do {
                        let exports = try await Self.exportResourcesDetached(forLocalIdentifier: id)
                        return (id, .success(exports), Self.elapsedMs(since: started))
                    } catch {
                        return (id, .failure(error), Self.elapsedMs(since: started))
                    }
                }
                nextIndex += 1
            }
            // À chaque task qui termine, démarre la suivante (sliding window).
            while let (id, res, ms) = await group.next() {
                result[id] = res
                let doneIdx = result.count
                await LogService.shared.log(
                    .debug,
                    category: "batch-perf",
                    message: "\(Self.perfTs()) export done \(doneIdx)/\(totalCount) in \(ms)ms id=\(id.suffix(10))"
                )
                if nextIndex < totalCount {
                    let nextID = identifiers[nextIndex]
                    let idx = nextIndex
                    await LogService.shared.log(
                        .debug,
                        category: "batch-perf",
                        message: "\(Self.perfTs()) export #\(idx + 1)/\(totalCount) start id=\(nextID.suffix(10))"
                    )
                    group.addTask {
                        let started = ContinuousClock.now
                        do {
                            let exports = try await Self.exportResourcesDetached(forLocalIdentifier: nextID)
                            return (nextID, .success(exports), Self.elapsedMs(since: started))
                        } catch {
                            return (nextID, .failure(error), Self.elapsedMs(since: started))
                        }
                    }
                    nextIndex += 1
                }
            }
            return result
        }
        exportTotalMs = Self.elapsedMs(since: exportsStarted)
        exportCount = identifiers.count
        await LogService.shared.log(
            .info,
            category: "batch-perf",
            message: "\(Self.perfTs()) phase2 done in \(exportTotalMs)ms (wall clock, parallèle ×\(concurrencyLimit))"
        )

        // Phase 3 : pour chaque record (séquentiel, MainActor), récupère
        // son export, hash si besoin, dedup, move dans batchDir, marque
        // .enqueued. SwiftData ne supporte pas la concurrence ; cette
        // phase reste séquentielle. Pas besoin de save par record — on
        // sauvegarde une seule fois à la fin.
        let phase3Started = ContinuousClock.now
        await LogService.shared.log(
            .info,
            category: "batch-perf",
            message: "\(Self.perfTs()) phase3 hash+dedup+move start"
        )
        for record in records {
            try checkRunInterruption()
            let localIdentifier = record.localIdentifier
            let creationDate = record.creationDate

            // B1 : records déjà `.skipped` par Phase 2a (dédup pré-export)
            // n'ont pas d'entrée dans `exportResults`. On les ignore
            // silencieusement (leur transition est déjà persistée).
            if record.status == .skipped {
                continue
            }

            guard let exportResult = exportResults[localIdentifier] else {
                record.status = .failed
                record.retryCount += 1
                record.lastError = "Export PhotoKit manquant (batch)"
                continue
            }

            let exports: [ExportedResource]
            switch exportResult {
            case .success(let e):
                exports = e
            case .failure(let error):
                // B3 : sélectif sur les codes connus, plutôt que `.failed`
                // aveugle. PHPhotos 3169 (asset supprimé) → .skipped,
                // CloudPhotoLibrary 1005 / NSURL transient → .pending
                // (retry softs, n'incrémente pas retryCount).
                let disposition = Self.classifyExportError(error)
                switch disposition {
                case .skip(let reason):
                    record.status = .skipped
                    record.lastError = reason
                    await LogService.shared.log(
                        .info,
                        category: "photos",
                        message: "Asset \(localIdentifier) ignoré (skip) : \(reason)"
                    )
                case .retry(let reason):
                    record.status = .pending
                    record.lastError = "Soft retry : \(reason)"
                    await LogService.shared.log(
                        .info,
                        category: "photos",
                        message: "Asset \(localIdentifier) repassé en pending (soft retry) : \(reason)"
                    )
                case .fail(let reason):
                    record.status = .failed
                    record.retryCount += 1
                    record.lastError = reason
                    await LogService.shared.log(
                        .error,
                        category: "photos",
                        message: "Asset \(localIdentifier) non enqueue : \(reason)"
                    )
                }
                continue
            }

            do {
                var remotePaths: [String] = []
                var bytes: Int64 = 0
                if let primary = exports.first, record.localHash == nil {
                    let hashStarted = ContinuousClock.now
                    if let hash = try? await Self.computeMD5(url: primary.url) {
                        record.localHash = hash
                    }
                    hashTotalMs += Self.elapsedMs(since: hashStarted)
                    hashCount += 1
                }
                if let hash = record.localHash, !hash.isEmpty,
                   let duplicate = findUploadedDuplicate(hash: hash, excluding: localIdentifier) {
                    record.status = .skipped
                    record.remotePaths = duplicate.remotePaths
                    record.byteCount = duplicate.byteCount
                    record.completedAt = .now
                    record.lastError = nil
                    dedupSkips += 1
                    await LogService.shared.log(.info, category: "photos", message: "Doublon ignoré (\(hash.prefix(8))) : \(localIdentifier)")
                    continue
                }
                for exported in exports {
                    let remotePath = Self.remotePathForAsset(
                        baseFolder: folder,
                        localIdentifier: localIdentifier,
                        creationDate: creationDate,
                        filename: exported.url.lastPathComponent
                    )
                    let relPath: String
                    if remotePath.hasPrefix(folder + "/") {
                        relPath = String(remotePath.dropFirst(folder.count + 1))
                    } else {
                        relPath = remotePath
                    }
                    let localDest = batchDir.appending(path: relPath)
                    try FileManager.default.createDirectory(
                        at: localDest.deletingLastPathComponent(),
                        withIntermediateDirectories: true
                    )
                    if FileManager.default.fileExists(atPath: localDest.path) {
                        try? FileManager.default.removeItem(at: localDest)
                    }
                    let moveStarted = ContinuousClock.now
                    try FileManager.default.moveItem(at: exported.url, to: localDest)
                    moveTotalMs += Self.elapsedMs(since: moveStarted)
                    remotePaths.append(remotePath)
                    bytes += exported.bytes
                }
                record.remotePaths = remotePaths
                record.byteCount = bytes
                record.status = .enqueued
                record.lastError = nil
                batchedRecords.append((record, remotePaths, bytes))
                enqueuedCount += 1
            } catch {
                // Move/IO error : généralement un vrai problème système
                // (disque plein, permission), non-recouvrable au prochain
                // batch — .failed est la bonne disposition ici.
                record.status = .failed
                record.retryCount += 1
                record.lastError = error.localizedDescription
                await LogService.shared.log(
                    .error,
                    category: "photos",
                    message: "Asset \(localIdentifier) non enqueue (move/IO) : \(error.localizedDescription)"
                )
            }
        }

        // 1 save final pour toutes les transitions .enqueued / .skipped /
        // .failed faites en phase 3 (vs 3 saves × 50 records = 150 saves).
        let phase3Save = ContinuousClock.now
        try? modelContext.save()
        saveTotalMs += Self.elapsedMs(since: phase3Save)
        let phase3Ms = Self.elapsedMs(since: phase3Started)
        await LogService.shared.log(
            .info,
            category: "batch-perf",
            message: "\(Self.perfTs()) phase3 done in \(phase3Ms)ms (hash=\(hashTotalMs) [n=\(hashCount)], moves=\(moveTotalMs), final_save=\(Self.elapsedMs(since: phase3Save))ms)"
        )

        // Log de synthèse : où est passé le temps de préparation ?
        let totalPrepMs = Self.elapsedMs(since: prepStarted)
        let exportAvg = exportCount > 0 ? exportTotalMs / exportCount : 0
        let hashAvg = hashCount > 0 ? hashTotalMs / hashCount : 0
        await LogService.shared.log(
            .info,
            category: "batch-perf",
            message: "\(Self.perfTs()) T_prep=\(totalPrepMs)ms (inter_batch=\(interBatchMs), fetch_pending=\(fetchPendingMs), fetch_failed=\(fetchFailedMs), eligible=\(eligibleMs), exports=\(exportTotalMs) [avg=\(exportAvg)/n=\(exportCount)], hashes=\(hashTotalMs) [n=\(hashCount), avg=\(hashAvg)], moves=\(moveTotalMs), saves=\(saveTotalMs), dedup_skips=\(dedupSkips)) → \(batchedRecords.count) photos prêtes"
        )

        guard !batchedRecords.isEmpty else {
            try? FileManager.default.removeItem(at: batchDir)
            preparationCompleted = true
            return nil
        }

        preparationCompleted = true
        return PreparedBatch(
            batchDir: batchDir,
            records: batchedRecords,
            totalBytes: batchedRecords.reduce(Int64(0)) { $0 + $1.bytes },
            enqueuedCount: enqueuedCount
        )
    }

    /// Représente un batch prêt à uploader : tous les fichiers sont déjà
    /// exportés depuis PhotoKit, hashés, dédupliqués et placés dans
    /// `batchDir`. Le sync/copy reste à lancer.
    struct PreparedBatch {
        let batchDir: URL
        let records: [(asset: PhotoSyncAsset, remotePaths: [String], bytes: Int64)]
        let totalBytes: Int64
        let enqueuedCount: Int
    }

    /// Lance le sync/copy d'un batch déjà préparé puis marque les records
    /// completed (ou failed en cas d'erreur) et nettoie le batchDir.
    /// Set isUploadingBatch=true pendant toute la durée pour que la prep
    /// concurrente (pipeline) réduise sa concurrence d'exports PhotoKit
    /// et n'étouffe pas le SFTP.
    private func uploadPreparedBatch(
        _ batch: PreparedBatch,
        remote: String,
        folder: String
    ) async {
        defer {
            try? FileManager.default.removeItem(at: batch.batchDir)
            isUploadingBatch = false
        }
        isUploadingBatch = true

        await LogService.shared.log(
            .info,
            category: "photos",
            message: "rclone copy → \(remote):\(folder) (\(batch.records.count) photos, \(ByteCountFormatter.string(fromByteCount: batch.totalBytes, countStyle: .file)))"
        )

        do {
            let jobID = try await TransferService.shared.copyDirAsync(
                srcFs: batch.batchDir.path,
                dstFs: "\(remote):\(folder)",
                createEmptySrcDirs: false
            )
            activeRcloneJobID = jobID
            if isRunStopRequested || isPausedByUser || !isEnabled {
                try? await TransferService.shared.stopJob(jobID: jobID)
                throw CancellationError()
            }
            try await waitForRcloneJob(jobID: jobID)
            try checkRunInterruption()
            for entry in batch.records {
                entry.asset.status = .completed
                entry.asset.completedAt = .now
                entry.asset.lastError = nil
            }
            try? modelContext?.save()
            uploadedThisSession += batch.records.count
            let progressStr = sessionInitialPending > 0
                ? " (session: \(uploadedThisSession)/\(sessionInitialPending))"
                : ""
            await LogService.shared.log(
                .info,
                category: "photos",
                message: "rclone copy ok : \(batch.records.count) photos uploadées\(progressStr)"
            )
        } catch {
            activeRcloneJobID = nil
            if isRunStopRequested || isPausedByUser || !isEnabled || error is CancellationError {
                for entry in batch.records {
                    entry.asset.status = .pending
                    entry.asset.remotePaths = []
                    entry.asset.lastError = nil
                }
                try? modelContext?.save()
                invalidateCountsCache()
                await LogService.shared.log(
                    .info,
                    category: "photos",
                    message: "Lot PhotoSync interrompu ; les éléments restent disponibles pour une future synchronisation."
                )
                return
            }
            for entry in batch.records {
                entry.asset.status = .failed
                entry.asset.retryCount += 1
                entry.asset.lastError = error.localizedDescription
            }
            try? modelContext?.save()
            await LogService.shared.log(
                .error,
                category: "photos",
                message: "rclone copy échoué : \(error.localizedDescription) (\(batch.records.count) photos repassent en failed)"
            )
        }
        activeRcloneJobID = nil
    }

    /// Buffer de batchs préparés en attente d'upload. Backpressure : le
    /// producer s'arrête tant que `pipelineBuffer.count >= maxPipelineBuffer`.
    /// 6 batchs en avance = ~60 photos pré-exportées. Pendant un upload
    /// de ~30s, le producer prépare jusqu'à 5 batchs (~30s × 6s/batch),
    /// ce qui élimine la starvation pipeline sans dépasser le seuil
    /// PhotoKit (seuls 10 records .exporting max à la fois côté PhotoKit).
    private var pipelineBuffer: [PreparedBatch] = []
    private var pipelineProducerDone = false
    /// 6 batchs × 10 photos = 60 photos en réserve. Le throttle PhotoKit
    /// ne dépend que du nombre de records .exporting simultanés (cap=10),
    /// pas du nombre de batchs déjà exportés et en attente dans le buffer.
    private static let maxPipelineBuffer = 6

    /// Orchestrateur pipeline rclone-like streaming. Producer prépare en
    /// continu jusqu'à `maxPipelineBuffer` batchs en avance. Consumer
    /// pop dès qu'un batch est dispo et le donne au sync/copy. Aucun
    /// gap entre 2 batchs : dès que l'upload N finit, le batch N+1
    /// est déjà prêt dans le buffer.
    ///
    /// Concurrence d'exports adaptative côté prepareBatch (cf.
    /// exportConcurrencyForCurrentLoad) : 2 simultanés quand un upload
    /// tourne, 4 quand idle.
    private func runPipeline(
        remote: String,
        folder: String,
        requestedLimit: Int,
        includeFailedRetries: Bool
    ) async -> Int {
        // Reset compteurs de session pour la bannière X/Y.
        let pendingAtStart = (try? pendingWorkCount(includeFailedRetries: includeFailedRetries)) ?? 0
        resetSessionCounters(pendingNow: pendingAtStart)
        // Cap dynamique selon l'espace tmp dispo. Si l'iPhone manque
        // d'espace on rétrograde de 500 vers une valeur sûre — un
        // gros batch consomme jusqu'à ~4 GB de tmp avant l'upload.
        let effectiveLimit = Self.adaptiveBatchSize(requestedLimit)
        await LogService.shared.log(
            .info,
            category: "photos",
            message: "PhotoSync session start : \(pendingAtStart) photos en attente · batch=\(effectiveLimit) (demandé=\(requestedLimit))"
        )

        pipelineBuffer = []
        pipelineProducerDone = false
        var totalEnqueued = 0

        // Heartbeat stats toutes les 10s pour rassurer l'utilisateur
        // que la sync progresse même si l'UI semble figée (la nav
        // app peut être ailleurs). Cancel à la fin du runPipeline
        // via le defer.
        let statsHeartbeat = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(10))
                if Task.isCancelled { return }
                guard let self else { return }
                let counts = self.photoSyncCounts()
                let total = counts.completed + counts.active + counts.pending + counts.failed
                let pct = total > 0
                    ? Int((Double(counts.completed) / Double(total) * 100).rounded())
                    : 0
                let speedStr: String
                if let live = self.liveBatchProgress, live.speedBytesPerSec > 1 {
                    speedStr = ByteCountFormatter.string(fromByteCount: Int64(live.speedBytesPerSec), countStyle: .file) + "/s"
                } else {
                    speedStr = "—"
                }
                let eta: String
                if let live = self.liveBatchProgress, let etaSec = live.etaSeconds, etaSec > 0 {
                    eta = " · ETA batch ~\(etaSec)s"
                } else {
                    eta = ""
                }
                await LogService.shared.log(
                    .info,
                    category: "photos",
                    message: "PROGRESS : \(counts.completed)/\(total) (\(pct)%) · pending=\(counts.pending) · active=\(counts.active) · failed=\(counts.failed) · \(speedStr)\(eta)"
                )
            }
        }
        defer { statsHeartbeat.cancel() }

        // Producer : prepare en continu jusqu'au buffer plein, puis se
        // met en pause via backpressure.
        let producer = Task { @MainActor [weak self] in
            guard let self else { return }
            while !Task.isCancelled {
                // Backpressure : si buffer plein, attendre qu'une slot
                // se libère.
                while self.pipelineBuffer.count >= Self.maxPipelineBuffer {
                    try? await Task.sleep(for: .milliseconds(150))
                    if Task.isCancelled { return }
                }
                do {
                    try self.checkRunInterruption()
                    guard let batch = try await self.prepareBatch(
                        remote: remote,
                        folder: folder,
                        requestedLimit: effectiveLimit,
                        includeFailedRetries: includeFailedRetries
                    ) else {
                        self.pipelineProducerDone = true
                        return
                    }
                    self.pipelineBuffer.append(batch)
                } catch is CancellationError {
                    self.pipelineProducerDone = true
                    return
                } catch {
                    await LogService.shared.log(
                        .error,
                        category: "photos",
                        message: "prepareBatch (producer) échoué : \(error.localizedDescription)"
                    )
                    self.pipelineProducerDone = true
                    return
                }
            }
        }
        pipelineProducerTask = producer

        // Consumer : pop du buffer et upload séquentiellement (on n'a
        // qu'1 sync/copy à la fois — rclone parallélise déjà ses
        // transferts internes).
        defer {
            producer.cancel()
            pipelineProducerTask = nil
            discardBufferedBatches()
            // C2 : pipeline drainé, on revient en idle. La UI peut
            // animer le fade-out des dernières lignes.
            liveBatchPhase = .idle
        }
        while true {
            if isRunStopRequested || isPausedByUser || !isEnabled || Task.isCancelled {
                producer.cancel()
                await producer.value
                return totalEnqueued
            }
            while pipelineBuffer.isEmpty {
                if isRunStopRequested || isPausedByUser || !isEnabled || Task.isCancelled {
                    producer.cancel()
                    await producer.value
                    return totalEnqueued
                }
                if pipelineProducerDone {
                    await producer.value
                    return totalEnqueued
                }
                try? await Task.sleep(for: .milliseconds(150))
            }
            let batch = pipelineBuffer.removeFirst()
            totalEnqueued += batch.enqueuedCount
            await uploadPreparedBatch(batch, remote: remote, folder: folder)
        }
    }

    /// Release staged batches that the consumer will no longer upload. Their
    /// rows return to pending for Pause/scope changes; Cancel deletes them after
    /// the run has fully stopped.
    private func discardBufferedBatches() {
        guard !pipelineBuffer.isEmpty else { return }
        for batch in pipelineBuffer {
            for entry in batch.records where entry.asset.status == .enqueued
                || entry.asset.status == .exporting {
                entry.asset.status = .pending
                entry.asset.remotePaths = []
                entry.asset.lastError = nil
            }
            try? FileManager.default.removeItem(at: batch.batchDir)
        }
        pipelineBuffer = []
        try? modelContext?.save()
        invalidateCountsCache()
    }

    /// Boucle d'attente sur un job rclone asynchrone (`sync/copy`,
    /// `sync/move`…). Throw si le job échoue ou si la Task est annulée.
    /// À chaque tick, met à jour `liveBatchProgress` à partir de
    /// `core/stats` pour que la UI affiche un compteur live.
    private func waitForRcloneJob(jobID: Int) async throws {
        defer {
            // C2 : capture les 5 derniers transferringFiles avant de
            // basculer en `.preparing`. La UI les affichera en opacity
            // dégradée pendant les ~200ms de préparation du batch suivant,
            // au lieu de tout faire disparaître brutalement.
            let snapshot = liveBatchProgress?.transferringFiles ?? []
            liveBatchProgress = nil
            liveBatchPhase = .preparing(
                lastTransferringFiles: Array(snapshot.prefix(5)),
                startedAt: Date()
            )
        }
        while true {
            try checkRunInterruption()
            try await Task.sleep(nanoseconds: 500_000_000)
            try checkRunInterruption()
            // Met à jour la progression LIVE avant de vérifier le statut
            // — si le job vient juste de finir, on garde une dernière
            // valeur cohérente jusqu'au prochain snapshot.
            if let stats = try? await TransferService.shared.coreStats() {
                let primary = stats.transferring.first
                let files = stats.transferring.map {
                    PhotoBatchLiveProgress.TransferringFile(
                        name: $0.name,
                        bytesTransferred: $0.bytesTransferred,
                        bytesTotal: $0.bytesTotal,
                        speedBytesPerSec: $0.speed,
                        etaSeconds: $0.eta
                    )
                }
                let progress = PhotoBatchLiveProgress(
                    bytesTransferred: stats.transferredBytes,
                    bytesTotal: stats.totalBytes,
                    speedBytesPerSec: stats.globalSpeed,
                    etaSeconds: primary?.eta,
                    currentFilename: primary?.name,
                    transferringFiles: files
                )
                liveBatchProgress = progress
                liveBatchPhase = .uploading(progress)
                // E7 : push de la progression vers la Live Activity.
                // Throttle 2s appliqué côté bridge — les ticks 500ms
                // d'ici sont coalesced.
                #if os(iOS)
                if #available(iOS 16.2, *) {
                    let counts = photoSyncCounts()
                    let total = max(counts.completed + counts.pending + counts.active + counts.failed, counts.indexed)
                    let safeFilename = PhotoSyncActivityAttributes.ContentState.sanitize(filename: primary?.name)
                    let etaSec: Double? = primary?.eta.map(Double.init)
                    let state = PhotoSyncActivityAttributes.ContentState(
                        completed: counts.completed,
                        total: total,
                        currentFilename: safeFilename,
                        speedBytesPerSec: stats.globalSpeed,
                        etaSeconds: etaSec,
                        bytesTransferred: stats.transferredBytes,
                        bytesTotal: stats.totalBytes,
                        isPaused: isPausedByUser,
                        phase: .uploading
                    )
                    await PhotoSyncLiveActivity.shared.update(state)
                }
                #endif
            }
            let status = try await TransferService.shared.jobStatus(jobID: jobID)
            if status.finished {
                if status.success {
                    // Marque la fin du batch pour mesurer le délai inter-batch
                    // côté enqueuePending suivant.
                    lastBatchEndedAt = ContinuousClock.now
                    await LogService.shared.log(
                        .info,
                        category: "batch-perf",
                        message: "\(Self.perfTs()) batch fini, début préparation du suivant"
                    )
                    return
                }
                throw NSError(
                    domain: "rclone.job",
                    code: jobID,
                    userInfo: [NSLocalizedDescriptionKey: status.error ?? String(localized: "Job rclone échoué")]
                )
            }
        }
    }

    public func transferDidFinish(destinationPath: String, success: Bool, error: String?) {
        guard let modelContext else { return }

        var descriptor = FetchDescriptor<PhotoSyncAsset>(
            predicate: #Predicate {
                $0.statusRaw == "enqueued" || $0.statusRaw == "exporting" || $0.statusRaw == "failed"
            },
            sortBy: [SortDescriptor(\.lastAttemptAt, order: .reverse)]
        )
        descriptor.fetchLimit = 200
        guard let records = try? modelContext.fetch(descriptor),
              let record = records.first(where: { $0.remotePaths.contains(destinationPath) }) else {
            return
        }

        if !success {
            record.status = .failed
            record.retryCount += 1
            record.lastError = error ?? String(localized: "Upload PhotoSync échoué")
            try? modelContext.save()
            scheduleContinuationIfNeeded()
            return
        }

        if areAllRemotePathsUploaded(for: record, in: modelContext) {
            record.status = .completed
            record.completedAt = .now
            record.lastError = nil
            try? modelContext.save()
            scheduleContinuationIfNeeded()
            // Best-effort post-upload verification : on interroge rclone pour
            // le hash MD5 du fichier distant et on compare au localHash. Non
            // bloquant — si rclone ne supporte pas le hash MD5 sur ce backend
            // (cas: certains S3 sans MD5 sur multipart), on marque "unsupported"
            // mais le fichier reste considéré comme uploadé avec succès.
            scheduleVerification(for: record.localIdentifier, paths: record.remotePaths)
        }
    }

    /// Kicks the best-effort verification of every remote path of the asset.
    /// B6 : Le stat distant tourne en `Task.detached` (hors MainActor)
    /// pour libérer le poll loop ; on revient sur MainActor uniquement
    /// pour la mutation SwiftData. Tous les call-sites partagent désormais
    /// le helper `compareRemote` (plus de duplication).
    private func scheduleVerification(for localIdentifier: String, paths: [String]) {
        guard let remote = configuredRemote, !paths.isEmpty else { return }
        Task.detached(priority: .utility) { [weak self] in
            guard let self else { return }
            // Copie locale immuable : évite que les closures @Sendable de
            // MainActor.run capturent la liaison `self` (vue comme mutable en
            // Swift 6, ce qui déclenche un warning de capture concurrente).
            let service = self
            // 1) Snapshot du localHash sur MainActor (lecture SwiftData)
            let localHash: String? = await MainActor.run {
                guard let modelContext = service.modelContext else { return nil }
                let descriptor = FetchDescriptor<PhotoSyncAsset>(
                    predicate: #Predicate { $0.localIdentifier == localIdentifier }
                )
                return try? modelContext.fetch(descriptor).first?.localHash
            }
            // 2) Stat distant + comparaison hash (HORS MainActor)
            let result = await Self.compareRemote(
                paths: paths,
                localHash: localHash ?? nil,
                remote: remote
            )
            // 3) Write SwiftData (MainActor)
            await MainActor.run {
                guard let modelContext = service.modelContext else { return }
                let descriptor = FetchDescriptor<PhotoSyncAsset>(
                    predicate: #Predicate { $0.localIdentifier == localIdentifier }
                )
                guard let record = try? modelContext.fetch(descriptor).first else { return }
                record.verificationStatus = result.status
                if let foundHash = result.foundHash {
                    record.remoteHash = foundHash
                }
                try? modelContext.save()
            }
            if result.status == "mismatch" {
                await LogService.shared.log(
                    .error,
                    category: "photos",
                    message: "Hash distant ne correspond pas pour \(localIdentifier)."
                )
            }
        }
    }

    /// Helper pur : stat chaque chemin remote et compare le hash MD5
    /// au localHash fourni. Pas d'accès SwiftData, peut être appelé en
    /// boucle. Réutilisé par `verifyAsset` (post-upload best-effort)
    /// et `verifyAllUploadedAssets` (audit manuel).
    /// Status agrégé : « verified » (tous matchent), « mismatch » (au
    /// moins un hash diffère), « missing » (stat échoué), « unsupported »
    /// (backend sans hash MD5).
    private static func compareRemote(
        paths: [String],
        localHash: String?,
        remote: String
    ) async -> (status: String, foundHash: String?) {
        guard !paths.isEmpty else { return ("missing", nil) }
        var aggregated = "verified"
        var lastHash: String?
        for path in paths {
            let remoteHash: String?
            do {
                let entry = try await RemoteService.shared.stat(remote: remote, path: path)
                remoteHash = entry?.hashMD5
                if entry == nil {
                    aggregated = "missing"
                    continue
                }
            } catch {
                aggregated = "missing"
                continue
            }
            guard let remoteHash, !remoteHash.isEmpty else {
                if aggregated == "verified" { aggregated = "unsupported" }
                continue
            }
            lastHash = remoteHash
            if let local = localHash, !local.isEmpty {
                if local.lowercased() != remoteHash.lowercased() {
                    aggregated = "mismatch"
                    break
                }
            } else {
                if aggregated == "verified" { aggregated = "unsupported" }
            }
        }
        return (aggregated, lastHash)
    }

    /// Audit manuel déclenché par le bouton « Vérifier l'intégrité ».
    /// Re-stat tous les assets `.completed` / `.skipped` sur le remote.
    /// - `.missing` → repassés en `.pending` pour re-upload au prochain cycle
    /// - `.mismatch` → conservés mais marqués (alerte UI possible plus tard)
    /// - `.verified` / `.unsupported` → status mis à jour, asset inchangé
    public func verifyAllUploadedAssets() async {
        guard let modelContext else { return }
        guard let remote = configuredRemote, !remote.isEmpty else {
            await LogService.shared.log(.error, category: "photos", message: "Vérification impossible : aucun remote configuré.")
            return
        }
        if verifyProgress?.isRunning == true {
            await LogService.shared.log(.info, category: "photos", message: "Vérification déjà en cours, ignoré.")
            return
        }

        let descriptor = FetchDescriptor<PhotoSyncAsset>(
            predicate: #Predicate { $0.statusRaw == "completed" || $0.statusRaw == "skipped" }
        )
        guard let assets = try? modelContext.fetch(descriptor) else {
            await LogService.shared.log(.error, category: "photos", message: "Vérification : fetch SwiftData échoué.")
            return
        }
        guard !assets.isEmpty else {
            await LogService.shared.log(.info, category: "photos", message: "Vérification : aucune photo uploadée à auditer.")
            return
        }

        await LogService.shared.log(
            .info,
            category: "photos",
            message: "Vérification d'intégrité démarrée : \(assets.count) photos à auditer sur \(remote)"
        )

        verifyProgress = PhotoSyncVerifyProgress(
            totalToCheck: assets.count, checked: 0,
            verified: 0, missing: 0, mismatch: 0, unsupported: 0,
            isRunning: true
        )

        var verified = 0, missing = 0, mismatch = 0, unsupported = 0
        var checked = 0
        let saveEvery = 50
        let concurrency = 5

        // Capture localIdentifier + paths + localHash hors de la closure
        // Sendable (PhotoSyncAsset n'est pas Sendable).
        let snapshots: [(id: String, paths: [String], hash: String?)] = assets.map {
            ($0.localIdentifier, $0.remotePaths, $0.localHash)
        }

        var nextIndex = 0
        await withTaskGroup(of: (String, String, String?).self) { group in
            // Amorce concurrency tâches
            while nextIndex < min(concurrency, snapshots.count) {
                let snap = snapshots[nextIndex]
                group.addTask {
                    let result = await Self.compareRemote(paths: snap.paths, localHash: snap.hash, remote: remote)
                    return (snap.id, result.status, result.foundHash)
                }
                nextIndex += 1
            }
            // Slide
            while let (assetId, status, foundHash) = await group.next() {
                // Localise l'asset SwiftData et applique le résultat
                let assetDescriptor = FetchDescriptor<PhotoSyncAsset>(
                    predicate: #Predicate { $0.localIdentifier == assetId }
                )
                if let asset = try? modelContext.fetch(assetDescriptor).first {
                    asset.verificationStatus = status
                    if let foundHash { asset.remoteHash = foundHash }
                    if status == "missing" {
                        asset.status = .pending
                        asset.remotePaths = []
                        asset.remoteHash = nil
                        asset.completedAt = nil
                        asset.retryCount = 0
                        asset.lastError = String(localized: "Fichier manquant sur le remote — re-upload programmé")
                    }
                }

                switch status {
                case "verified": verified += 1
                case "missing": missing += 1
                case "mismatch": mismatch += 1
                case "unsupported": unsupported += 1
                default: break
                }
                checked += 1

                // Save batché pour ne pas hammer SwiftData
                if checked % saveEvery == 0 {
                    try? modelContext.save()
                }

                // Push progress
                verifyProgress = PhotoSyncVerifyProgress(
                    totalToCheck: assets.count, checked: checked,
                    verified: verified, missing: missing,
                    mismatch: mismatch, unsupported: unsupported,
                    isRunning: true
                )

                // Démarre la tâche suivante si reste à faire
                if nextIndex < snapshots.count {
                    let snap = snapshots[nextIndex]
                    group.addTask {
                        let result = await Self.compareRemote(paths: snap.paths, localHash: snap.hash, remote: remote)
                        return (snap.id, result.status, result.foundHash)
                    }
                    nextIndex += 1
                }
            }
        }

        // Save final + état terminal
        try? modelContext.save()
        verifyProgress = PhotoSyncVerifyProgress(
            totalToCheck: assets.count, checked: checked,
            verified: verified, missing: missing,
            mismatch: mismatch, unsupported: unsupported,
            isRunning: false
        )
        await LogService.shared.log(
            .info,
            category: "photos",
            message: "Vérification terminée : \(verified) OK, \(missing) manquantes (repassées en pending), \(mismatch) hash différents, \(unsupported) non vérifiables"
        )
    }

    /// Cherche un asset déjà uploadé qui partage exactement le même MD5.
    /// Inclut `.completed` ET `.skipped` (un doublon de doublon réutilise la
    /// même destination). Filtre `excluding` évite le faux-positif sur soi-
    /// même. Retourne `nil` si aucun match ou si modelContext non attaché.
    private func findUploadedDuplicate(hash: String, excluding localIdentifier: String) -> PhotoSyncAsset? {
        guard let modelContext else { return nil }
        // Predicate gardé minimal (hash + statut) pour ne pas surcharger le
        // type-checker SwiftData ; on filtre `localIdentifier` à la main.
        let descriptor = FetchDescriptor<PhotoSyncAsset>(
            predicate: #Predicate { asset in
                asset.localHash == hash && asset.statusRaw == "completed"
            }
        )
        let matches = (try? modelContext.fetch(descriptor)) ?? []
        return matches.first(where: { $0.localIdentifier != localIdentifier })
    }

    /// B1 : Cherche un asset déjà `.completed` qui partage le même
    /// fingerprint pré-export (localId#modMs#bytes). Utilisé Phase 2a
    /// pour skipper la dédup AVANT export iCloud. Aucun calcul MD5,
    /// uniquement une requête SwiftData indexée par `contentHash`.
    private func findCompletedDuplicate(
        contentFingerprint: String,
        excluding localIdentifier: String
    ) -> PhotoSyncAsset? {
        guard let modelContext else { return nil }
        let descriptor = FetchDescriptor<PhotoSyncAsset>(
            predicate: #Predicate { asset in
                asset.contentHash == contentFingerprint
                    && asset.statusRaw == "completed"
            }
        )
        let matches = (try? modelContext.fetch(descriptor)) ?? []
        return matches.first(where: {
            $0.localIdentifier != localIdentifier && !$0.remotePaths.isEmpty
        })
    }

    /// Snapshot du buffer de débit pour le graphique stats. Renvoie une liste
    /// de points `(date, bytesPerSecond)` calculés par différence entre samples
    /// consécutifs. Liste vide tant que < 2 samples accumulés.
    public func throughputHistory() -> [(date: Date, bytesPerSecond: Double)] {
        guard throughputSamples.count >= 2 else { return [] }
        var points: [(Date, Double)] = []
        for i in 1..<throughputSamples.count {
            let prev = throughputSamples[i - 1]
            let cur = throughputSamples[i]
            let dt = cur.date.timeIntervalSince(prev.date)
            guard dt > 0 else { continue }
            let bps = Double(max(0, cur.bytes - prev.bytes)) / dt
            points.append((cur.date, bps))
        }
        return points
    }

    /// Disposition à appliquer à un export PhotoKit qui a renvoyé `.failure`.
    /// Sépare les vraies pannes (`.fail`) des erreurs transitoires recouvrables
    /// (`.retry`) et des assets définitivement disparus (`.skip`).
    /// Évite de marquer `.failed` (et donc d'incrémenter retryCount qui consomme
    /// le budget de retries) des erreurs qui sont soit normales (asset supprimé
    /// dans Photos) soit temporaires (panne iCloud).
    nonisolated enum ExportRetryDisposition: Sendable {
        case skip(reason: String)
        case retry(reason: String)
        case fail(reason: String)
    }

    /// Classifie une erreur d'export PhotoKit en disposition (`.skip` /
    /// `.retry` / `.fail`). Source : observations log « Asset … non
    /// enqueue : … » sur les codes CloudPhotoLibrary 1005 et PHPhotos
    /// 3169.
    nonisolated static func classifyExportError(_ error: Error) -> ExportRetryDisposition {
        let nsError = error as NSError
        let domain = nsError.domain
        let code = nsError.code
        let desc = nsError.localizedDescription

        // PHPhotosErrorDomain :
        //   3164 = "The operation was cancelled" (annulation système, retry safe)
        //   3169 = "The requested resource is unavailable" (asset supprimé/déplacé)
        //   3303 = "Access denied" (autorisation perdue mi-cycle)
        if domain == "PHPhotosErrorDomain" {
            switch code {
            case 3164:
                return .retry(reason: "Annulation PhotoKit transitoire")
            case 3169:
                return .skip(reason: "Asset supprimé ou déplacé dans Photos")
            case 3303:
                return .skip(reason: "Accès Photos refusé")
            default:
                break
            }
        }

        // CloudPhotoLibraryErrorDomain : panne iCloud transitoire.
        // Le `code 1005` (« Connection error ») est observé en prod
        // pendant un changement de réseau ou un timeout iCloud.
        if domain == "CloudPhotoLibraryErrorDomain" {
            return .retry(reason: "Erreur iCloud transitoire (\(code))")
        }

        // NSURLErrorDomain transients :
        //   -1001 = timeout, -1005 = connection lost, -1009 = no internet.
        if domain == NSURLErrorDomain {
            switch code {
            case NSURLErrorTimedOut,
                 NSURLErrorCannotConnectToHost,
                 NSURLErrorNetworkConnectionLost,
                 NSURLErrorNotConnectedToInternet:
                return .retry(reason: "Réseau indisponible (NSURLError \(code))")
            default:
                break
            }
        }

        // NSCocoaErrorDomain 257 = file permission, asset gone.
        if domain == NSCocoaErrorDomain, code == 257 {
            return .skip(reason: "Asset PhotoKit illisible")
        }

        return .fail(reason: desc)
    }

    /// Construit un fingerprint pré-export pour un PHAsset sans télécharger
    /// le binaire depuis iCloud. Utilise `PHAssetResource.fileSize` (KVC
    /// hidden) + `modificationDate` du PHAsset. Format compact
    /// `<localId>#<modMs>#<size>`. Deux assets identiques (même asset
    /// re-importé sur deux devices, ou même fichier dupliqué dans Photos)
    /// produisent le même fingerprint sans aucun téléchargement.
    ///
    /// Sécurité : en cas de collision, la Phase 3 MD5 reste un filet de
    /// sécurité (la dedup MD5 post-export reste active comme fallback).
    nonisolated static func resourceFingerprint(_ asset: PHAsset) -> String {
        let modMs: Int64
        if let mod = asset.modificationDate ?? asset.creationDate {
            modMs = Int64((mod.timeIntervalSince1970 * 1000).rounded())
        } else {
            modMs = 0
        }
        // PHAssetResource exposes file size via KVC (`fileSize` clé privée).
        // `assetResources(for:)` est synchrone et purement local (lecture
        // d'une SQLite côté Photos), aucun téléchargement déclenché.
        var totalBytes: Int64 = 0
        for resource in PHAssetResource.assetResources(for: asset) {
            // `fileSize` est un NSNumber (KVC private), retourne nil sur
            // certains assets cloud-only — fallback à 0 et fingerprint
            // dégradé (seul modMs+localId comptent dans ce cas).
            if let n = resource.value(forKey: "fileSize") as? NSNumber {
                totalBytes &+= n.int64Value
            }
        }
        return "\(asset.localIdentifier)#\(modMs)#\(totalBytes)"
    }

    /// MD5 streaming via `CryptoKit`. Lit le fichier par chunks de 1 MB pour
    /// ne pas charger un MOV 4 Go en RAM (`Data(contentsOf:)` mappe le fichier
    /// mais la digestion non chunked peut quand même peser sur la mémoire). Le
    /// calcul s'effectue sur une `Task.detached` pour libérer le MainActor.
    nonisolated static func computeMD5(url: URL) async throws -> String {
        try await Task.detached(priority: .utility) {
            let handle = try FileHandle(forReadingFrom: url)
            defer { try? handle.close() }
            var hasher = Insecure.MD5()
            let chunkSize = 1 << 20 // 1 MiB
            while autoreleasepool(invoking: { () -> Bool in
                let chunk = handle.readData(ofLength: chunkSize)
                if chunk.isEmpty { return false }
                hasher.update(data: chunk)
                return true
            }) {}
            let digest = hasher.finalize()
            return digest.map { String(format: "%02hhx", $0) }.joined()
        }.value
    }

    private func scheduleContinuationIfNeeded() {
        guard shouldContinueUntilEmpty else { return }
        continuationTask?.cancel()
        continuationTask = Task { @MainActor in
            // Délai court (200ms) entre deux batches : on enchaîne vite
            // pour drainer le backlog rapidement. Suffisant pour que
            // SwiftUI place un cycle de rendu et traite un éventuel tap.
            try? await Task.sleep(for: .milliseconds(200))
            await PhotoSyncService.shared.continueFullSyncIfNeeded()
        }
    }

    private func continueFullSyncIfNeeded() async {
        guard shouldContinueUntilEmpty else { return }
        guard isEnabled, configuredRemote != nil else {
            shouldContinueUntilEmpty = false
            return
        }
        guard canStartNewWork else {
            scheduleBackgroundProcessing()
            return
        }

        let pendingCount = (try? pendingWorkCount(includeFailedRetries: false)) ?? 0
        let activeCount = (try? activePhotoAssetCount()) ?? 0
        guard Self.shouldContinueSync(
            continueUntilEmpty: shouldContinueUntilEmpty,
            pendingCount: pendingCount,
            activeCount: activeCount,
            limits: limits
        ) else {
            if pendingCount == 0 && activeCount == 0 {
                shouldContinueUntilEmpty = false
            }
            return
        }

        _ = await runSync(
            requestedLimit: limits.enqueueBatchSize,
            continueUntilEmpty: true,
            includeFailedRetries: false
        )
    }

    private func finishFullSyncIfDrained(_ summary: PhotoSyncRunSummary) {
        if summary.pendingCount == 0 && summary.activeCount == 0 {
            shouldContinueUntilEmpty = false
        }
    }

    private func areAllRemotePathsUploaded(for record: PhotoSyncAsset, in modelContext: ModelContext) -> Bool {
        let remotePaths = record.remotePaths
        guard !remotePaths.isEmpty else { return false }

        let descriptor = FetchDescriptor<Transfer>(
            predicate: #Predicate {
                $0.sourceKindRaw == "photoLibrary" && $0.statusRaw == "completed"
            }
        )
        guard let completedTransfers = try? modelContext.fetch(descriptor) else { return false }
        let completedPaths = Set(completedTransfers.map(\.destinationPath))
        return remotePaths.allSatisfy { completedPaths.contains($0) }
    }

    private func pendingWorkCount(includeFailedRetries: Bool) throws -> Int {
        guard let modelContext else { return 0 }
        let descriptor = FetchDescriptor<PhotoSyncAsset>(
            predicate: #Predicate { $0.statusRaw == "pending" || $0.statusRaw == "failed" }
        )
        let records = try modelContext.fetch(descriptor)
        return records.filter { record in
            record.status == .pending || (includeFailedRetries && record.retryCount < limits.maxRetries)
        }.count
    }

    private func activePhotoAssetCount() throws -> Int {
        guard let modelContext else { return 0 }
        let descriptor = FetchDescriptor<PhotoSyncAsset>(
            predicate: #Predicate { $0.statusRaw == "exporting" || $0.statusRaw == "enqueued" }
        )
        return try modelContext.fetchCount(descriptor)
    }

    private func statusSnapshot(
        authorizationStatus: PHAuthorizationStatus? = nil,
        visibleAssetCount: Int? = nil,
        newlyIndexedCount: Int = 0,
        enqueuedCount: Int = 0
    ) async -> PhotoSyncRunSummary {
        let rawStatus = authorizationStatus ?? PHPhotoLibrary.authorizationStatus(for: .readWrite)
        let authorization = Self.authorizationState(from: rawStatus)
        let visibleCount: Int
        if let visibleAssetCount {
            visibleCount = visibleAssetCount
        } else if authorization.isUsable {
            visibleCount = await Self.visiblePhotoAssetCount()
        } else {
            visibleCount = 0
        }
        let counts = photoSyncCounts()
        recordThroughputSample(transferred: counts.transferredBytes, at: Date())
        let (rollingBps, rollingEta) = throughputMetrics(
            totalBytes: counts.totalBytes,
            transferredBytes: counts.transferredBytes
        )
        // Quand un batch rclone copy est en vol, on remplace les compteurs
        // basés sur l'état persisté (qui ne bougent qu'à la fin du batch
        // entier) par la progression LIVE issue de core/stats.
        let live = liveBatchProgress
        let transferred = live.map { counts.transferredBytes + $0.bytesTransferred } ?? counts.transferredBytes
        let total = live.map { max(counts.totalBytes, counts.transferredBytes + $0.bytesTotal) } ?? counts.totalBytes
        let bps = live.map { $0.speedBytesPerSec } ?? rollingBps
        let eta: TimeInterval?
        if let etaSeconds = live?.etaSeconds, etaSeconds > 0 {
            eta = TimeInterval(etaSeconds)
        } else {
            eta = rollingEta
        }
        let sessionETA: TimeInterval?
        if let startedAt = sessionStartedAt,
           uploadedThisSession > 0,
           sessionInitialPending > uploadedThisSession {
            let elapsed = Date().timeIntervalSince(startedAt)
            let rate = Double(uploadedThisSession) / elapsed
            let remaining = sessionInitialPending - uploadedThisSession
            sessionETA = Double(remaining) / rate
        } else {
            sessionETA = nil
        }

        // Applique le ratchet : ni le total visible, ni le compteur
        // de photos uploadées ne peuvent descendre pendant une session.
        // Reset (à 0) déjà fait par resetSessionCounters au début du
        // pipeline runPipeline.
        let candidateTotal = max(counts.completed + counts.active + counts.pending + counts.failed + counts.skipped, counts.indexed)
        ratchetTotal = max(ratchetTotal, candidateTotal)
        ratchetCompleted = max(ratchetCompleted, counts.completed)
        // Calcul des valeurs "affichables" qui respectent le ratchet,
        // en gardant les compteurs bruts (pending/active/failed) intacts
        // pour les pastilles "attente/actifs/échecs".
        let displayCompleted = ratchetCompleted
        let displayTotal = ratchetTotal
        // Recalcule pending pour que `effectiveTotal` du summary corresponde
        // à `displayTotal` (sans changer les compteurs réels affichés sur
        // les pastilles individuelles).
        // Les ignorées (.skipped) sont terminales : on les retire du « pending »
        // affiché, sinon elles apparaissaient comme des restantes qui ne
        // drainent jamais (cause du « bloqué à N photos »).
        let displayPending = max(0, displayTotal - displayCompleted - counts.active - counts.failed - counts.skipped)

        let summary = PhotoSyncRunSummary(
            authorization: authorization,
            visibleAssetCount: visibleCount,
            indexedCount: max(counts.indexed, displayTotal),
            newlyIndexedCount: newlyIndexedCount,
            enqueuedCount: enqueuedCount,
            pendingCount: displayPending,
            activeCount: counts.active,
            completedCount: displayCompleted,
            failedCount: counts.failed,
            skippedCount: counts.skipped,
            totalBytes: total,
            transferredBytes: transferred,
            averageBytesPerSecond: bps,
            estimatedTimeRemaining: eta,
            pausedByUser: isPausedByUser,
            sessionUploaded: uploadedThisSession,
            sessionInitialPending: sessionInitialPending,
            sessionEstimatedRemaining: sessionETA
        )
        // E6 : publie un snapshot léger dans App Group UserDefaults
        // pour le Lock Screen / Home Screen widget. Best-effort —
        // n'échoue jamais le statusSnapshot principal.
        #if os(iOS)
        publishWidgetSnapshot(summary: summary)
        #endif
        return summary
    }

    #if os(iOS)
    /// E6 : encode `PhotoSyncWidgetSnapshot` dans le App Group sous la
    /// clé `photosync.widgetSnapshot`. Lu par `PhotoSyncStatusWidget`
    /// (widget extension). Throttle implicite via la cadence du
    /// statusSnapshot caller (~4s UI, 10s heartbeat).
    private func publishWidgetSnapshot(summary: PhotoSyncRunSummary) {
        struct WidgetSnapshot: Codable {
            let completed: Int
            let pending: Int
            let isSyncing: Bool
            let lastSyncAt: Date?
            let remoteLabel: String
            let updatedAt: Date
        }
        guard let defaults = UserDefaults(suiteName: AppGroup.identifier) else { return }
        let snap = WidgetSnapshot(
            completed: summary.completedCount,
            pending: summary.pendingCount,
            isSyncing: isSyncing,
            lastSyncAt: nil,  // TODO : persister `lastSuccessfulSyncAt` quand on aura un completed > 0
            remoteLabel: configuredRemote ?? "—",
            updatedAt: Date()
        )
        if let data = try? JSONEncoder().encode(snap) {
            defaults.set(data, forKey: "photosync.widgetSnapshot")
        }
        // Note : `WidgetCenter.shared.reloadTimelines(ofKind: "PhotoSyncStatus")`
        // sera appelé ici quand le widget extension sera créé. Sans
        // l'extension, WidgetCenter ignore les kinds inconnus.
    }
    #endif

    /// Append a sample to the rolling throughput buffer and prune anything
    /// older than `throughputWindow`. Called every time `statusSnapshot` runs
    /// (≈4 s cadence from the View), so the buffer stays bounded around 8
    /// entries — cheap to scan.
    private func recordThroughputSample(transferred: Int64, at date: Date) {
        if let last = throughputSamples.last, last.bytes == transferred, date.timeIntervalSince(last.date) < 1 {
            return
        }
        throughputSamples.append((date, transferred))
        let cutoff = date.addingTimeInterval(-throughputWindow)
        if let firstFreshIndex = throughputSamples.firstIndex(where: { $0.date >= cutoff }), firstFreshIndex > 0 {
            throughputSamples.removeFirst(firstFreshIndex)
        }
    }

    /// Compute the instantaneous bytes/sec (linear slope across the rolling
    /// window) and the resulting ETA. Returns `(0, nil)` when the window holds
    /// fewer than two samples or progress is flat — avoids reporting bogus
    /// "0 s remaining" before any work has happened.
    private func throughputMetrics(totalBytes: Int64, transferredBytes: Int64) -> (Double, TimeInterval?) {
        guard throughputSamples.count >= 2,
              let oldest = throughputSamples.first,
              let newest = throughputSamples.last else {
            return (0, nil)
        }
        let elapsed = newest.date.timeIntervalSince(oldest.date)
        guard elapsed > 0.5 else { return (0, nil) }
        let delta = Double(max(0, newest.bytes - oldest.bytes))
        let bps = delta / elapsed
        guard bps > 1 else { return (bps, nil) }
        let remaining = Double(max(0, totalBytes - transferredBytes))
        let eta = remaining > 0 ? remaining / bps : 0
        return (bps, eta)
    }

    private func photoSyncCounts() -> PhotoSyncCounts {
        // Cache hit court (TTL 1s) : statusSnapshot est appelé toutes les
        // ~4 s par les Views et 10 s par le stats heartbeat ; sur les
        // chemins chauds (live polling pendant un sync/copy actif) ça
        // passe à 1 s. Une majorité d'appels frappe désormais le cache.
        if let cached = countsCache,
           Date().timeIntervalSince(cached.computedAt) < Self.countsCacheTTL {
            return cached.counts
        }
        let byteTotals = photoSyncByteTotals()
        let counts = PhotoSyncCounts(
            indexed: fetchPhotoSyncCount(),
            pending: fetchPhotoSyncCount(.pending),
            active: fetchPhotoSyncCount(.exporting) + fetchPhotoSyncCount(.enqueued),
            completed: fetchPhotoSyncCount(.completed),
            failed: fetchPhotoSyncCount(.failed),
            skipped: fetchPhotoSyncCount(.skipped),
            totalBytes: byteTotals.total,
            transferredBytes: byteTotals.transferred
        )
        countsCache = (counts, Date())
        return counts
    }

    /// Aggregates byte-level progress across the photo sync pipeline.
    ///
    /// - `total` = sum of `byteCount` over `PhotoSyncAsset` rows that count toward
    ///   the active backlog (pending, exporting, enqueued, completed). Failed and
    ///   skipped assets are intentionally excluded so the ratio stays meaningful.
    /// - `transferred` = sum of `bytesTransferred` over `Transfer` rows tagged with
    ///   `sourceKindRaw == "photoLibrary"`, clamped to `total` so the live RPC
    ///   updates can't push the bar past 100%.
    private func photoSyncByteTotals() -> (total: Int64, transferred: Int64) {
        guard let modelContext else { return (0, 0) }
        let assetDescriptor = FetchDescriptor<PhotoSyncAsset>(
            predicate: #Predicate {
                $0.statusRaw == "pending"
                    || $0.statusRaw == "exporting"
                    || $0.statusRaw == "enqueued"
                    || $0.statusRaw == "completed"
            }
        )
        let assets = (try? modelContext.fetch(assetDescriptor)) ?? []
        let totalBytes = assets.reduce(Int64(0)) { $0 + max(0, $1.byteCount) }

        let transferDescriptor = FetchDescriptor<Transfer>(
            predicate: #Predicate { $0.sourceKindRaw == "photoLibrary" }
        )
        let transfers = (try? modelContext.fetch(transferDescriptor)) ?? []
        let rawTransferred = transfers.reduce(Int64(0)) { $0 + max(0, $1.bytesTransferred) }
        let transferred = totalBytes > 0 ? min(rawTransferred, totalBytes) : rawTransferred
        return (totalBytes, transferred)
    }

    private func fetchPhotoSyncCount(_ status: PhotoSyncStatus? = nil) -> Int {
        guard let modelContext else { return 0 }
        if let status {
            let raw = status.rawValue
            let descriptor = FetchDescriptor<PhotoSyncAsset>(
                predicate: #Predicate { $0.statusRaw == raw }
            )
            return (try? modelContext.fetchCount(descriptor)) ?? 0
        }
        return (try? modelContext.fetchCount(FetchDescriptor<PhotoSyncAsset>())) ?? 0
    }

    private struct ExportedResource: Sendable {
        let url: URL
        let bytes: Int64
    }

    private func exportResources(forLocalIdentifier localIdentifier: String) async throws -> [ExportedResource] {
        try await Task.detached(priority: .utility) {
            try await Self.exportResourcesDetached(forLocalIdentifier: localIdentifier)
        }.value
    }

    nonisolated static func scanCandidates(
        _ candidates: [PhotoSyncCandidate],
        excluding existingIDs: Set<String>
    ) -> [PhotoSyncCandidate] {
        candidates.filter { !existingIDs.contains($0.localIdentifier) }
    }

    nonisolated static func batches<T>(_ elements: [T], size: Int) -> [[T]] {
        guard size > 0, !elements.isEmpty else { return [] }
        return stride(from: 0, to: elements.count, by: size).map { start in
            Array(elements[start..<min(start + size, elements.count)])
        }
    }

    nonisolated static func enqueueCapacity(
        activeCount: Int,
        requestedLimit: Int,
        limits: PhotoSyncLimits
    ) -> Int {
        max(0, min(requestedLimit, limits.maxActiveUploads - activeCount))
    }

    nonisolated static func shouldContinueSync(
        continueUntilEmpty: Bool,
        pendingCount: Int,
        activeCount: Int,
        limits: PhotoSyncLimits
    ) -> Bool {
        continueUntilEmpty && pendingCount > 0 && activeCount < limits.maxActiveUploads
    }

    /// Resolve the set of asset localIdentifiers eligible for sync given the
    /// user's current album selection. Returns `nil` when no album is
    /// selected (= scope is the whole library, no filter). Synchronous so
    /// it can be called from both MainActor (enqueuePending) and nonisolated
    /// (scanPhotoLibrary) contexts. Photos fetches are fast in-memory ops.
    #if os(iOS) || os(macOS)
    nonisolated static func eligibleAssetIDs() -> Set<String>? {
        let selectedAlbumIDs = PhotoSyncAlbumStore.load()
        guard !selectedAlbumIDs.isEmpty else { return nil }
        let collections = PHAssetCollection.fetchAssetCollections(
            withLocalIdentifiers: Array(selectedAlbumIDs),
            options: nil
        )
        var ids = Set<String>()
        collections.enumerateObjects { collection, _, _ in
            let assets = PHAsset.fetchAssets(in: collection, options: nil)
            assets.enumerateObjects { asset, _, _ in
                ids.insert(asset.localIdentifier)
            }
        }
        return ids
    }
    #endif

    nonisolated private static func scanPhotoLibrary(
        excluding existingIDs: Set<String>
    ) -> PhotoSyncScanResult {
        // Read the user's album filter from UserDefaults. An empty set means
        // "scan everything" (legacy default behavior).
        #if os(iOS) || os(macOS)
        let selectedAlbumIDs = PhotoSyncAlbumStore.load()
        #else
        let selectedAlbumIDs = Set<String>()
        #endif

        let filters = loadFilters()

        let options = PHFetchOptions()
        options.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: true)]

        // Choose between full library scan and per-album scan. For per-album
        // we union the assets across collections, deduplicated by localIdentifier
        // — a photo can appear in multiple albums and we don't want it staged twice.
        let visibleCount: Int
        var candidates: [PhotoSyncCandidate] = []
        var seenLocalIDs = Set<String>()

        let append: (PHAsset) -> Void = { asset in
            guard matchesFilters(asset, filters: filters) else { return }
            let id = asset.localIdentifier
            guard seenLocalIDs.insert(id).inserted else { return }
            // B1 : calcul du fingerprint pré-export pendant le scan.
            // Pas de download iCloud — uniquement KVC fileSize +
            // modificationDate. Coût ~négligeable vs un scan déjà en
            // cours sur 18k+ photos.
            let fingerprint = resourceFingerprint(asset)
            candidates.append(
                PhotoSyncCandidate(
                    localIdentifier: id,
                    mediaType: mediaTypeName(asset.mediaType),
                    creationDate: asset.creationDate,
                    contentFingerprint: fingerprint
                )
            )
        }

        if selectedAlbumIDs.isEmpty {
            let assets = PHAsset.fetchAssets(with: options)
            visibleCount = assets.count
            candidates.reserveCapacity(min(visibleCount, 512))
            assets.enumerateObjects { asset, _, stop in
                if Task.isCancelled { stop.pointee = true; return }
                append(asset)
            }
        } else {
            let collections = PHAssetCollection.fetchAssetCollections(
                withLocalIdentifiers: Array(selectedAlbumIDs),
                options: nil
            )
            collections.enumerateObjects { collection, _, _ in
                let assets = PHAsset.fetchAssets(in: collection, options: options)
                assets.enumerateObjects { asset, _, stop in
                    if Task.isCancelled { stop.pointee = true; return }
                    append(asset)
                }
            }
            // visibleAssetCount = unique assets in the selected albums, not
            // the raw sum that double-counts photos in overlapping albums.
            // Otherwise the UI progress bar shows nonsense like "340/200".
            visibleCount = seenLocalIDs.count
        }

        return PhotoSyncScanResult(
            visibleAssetCount: visibleCount,
            candidates: scanCandidates(candidates, excluding: existingIDs)
        )
    }

    /// Returns `true` when the asset passes every active filter — type, sous-
    /// type (live/screenshot/slow-mo/panorama), date range et durée vidéo.
    /// On garde la logique inline (pas d'optimisation NSPredicate) car
    /// `enumerateObjects` ne supporte pas le filtrage de toute façon.
    nonisolated static func matchesFilters(_ asset: PHAsset, filters: PhotoSyncFilters) -> Bool {
        // Type principal.
        switch asset.mediaType {
        case .image:
            if !filters.includePhotos { return false }
        case .video:
            if !filters.includeVideos { return false }
        default:
            // audio, unknown — toujours ignorés (pas exposés dans l'UI).
            return false
        }

        // Sous-types qui se cumulent (un Live Photo est aussi une image, etc.).
        let sub = asset.mediaSubtypes
        if sub.contains(.photoLive) && !filters.includeLivePhotos { return false }
        if sub.contains(.photoScreenshot) && !filters.includeScreenshots { return false }
        if sub.contains(.photoPanorama) && !filters.includePanoramas { return false }
        if (sub.contains(.videoHighFrameRate) || sub.contains(.videoTimelapse)) && !filters.includeSlowMo {
            return false
        }

        // Date range.
        if let start = filters.dateRangeStart {
            guard let created = asset.creationDate, created >= start else { return false }
        }
        if let end = filters.dateRangeEnd {
            guard let created = asset.creationDate, created <= end else { return false }
        }

        // Durée vidéo (proxy taille).
        if asset.mediaType == .video, let max = filters.maxVideoDurationSeconds, max > 0 {
            if asset.duration > max { return false }
        }

        return true
    }

    nonisolated private static func visiblePhotoAssetCount() async -> Int {
        await Task.detached(priority: .utility) {
            #if os(iOS) || os(macOS)
            if let eligibleIDs = eligibleAssetIDs() {
                return eligibleIDs.count
            }
            #endif
            return PHAsset.fetchAssets(with: PHFetchOptions()).count
        }.value
    }

    nonisolated private static func exportResourcesDetached(
        forLocalIdentifier localIdentifier: String
    ) async throws -> [ExportedResource] {
        let result = PHAsset.fetchAssets(withLocalIdentifiers: [localIdentifier], options: nil)
        guard let asset = result.firstObject else { throw PhotoSyncError.assetMissing }

        let allResources = PHAssetResource.assetResources(for: asset)
        let resources = preferredResources(from: allResources)
        guard !resources.isEmpty else { throw PhotoSyncError.noExportableResource }

        let stagingRoot = try stagingDirectory()
        var exported: [ExportedResource] = []
        for resource in resources {
            try Task.checkCancellation()
            let filename = safeFilename(resource.originalFilename, fallbackExtension: fallbackExtension(for: resource))
            let target = stagingRoot
                .appending(path: safeIdentifier(localIdentifier), directoryHint: .isDirectory)
                .appending(path: filename)
            try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            if FileManager.default.fileExists(atPath: target.path) {
                try FileManager.default.removeItem(at: target)
            }

            let options = PHAssetResourceRequestOptions()
            options.isNetworkAccessAllowed = true
            let requestState = PhotoAssetWriteRequestState()
            let writer = try PhotoAssetDataWriter(target: target)
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                    let requestID = PHAssetResourceManager.default().requestData(
                        for: resource,
                        options: options
                    ) { data in
                        writer.append(data)
                    } completionHandler: { error in
                        if let error = writer.finish(requestError: error) {
                            continuation.resume(throwing: error)
                        } else {
                            continuation.resume()
                        }
                    }
                    requestState.setRequestID(requestID)
                }
            } onCancel: {
                requestState.cancel()
            }
            let size = Int64((try? target.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
            exported.append(ExportedResource(url: target, bytes: size))
        }
        return exported
    }

    nonisolated private static func preferredResources(from resources: [PHAssetResource]) -> [PHAssetResource] {
        let primary = resources.filter { resource in
            switch resource.type {
            case .photo, .video, .pairedVideo, .fullSizePhoto, .fullSizeVideo:
                return true
            default:
                return false
            }
        }
        return primary.isEmpty ? resources.prefix(1).map { $0 } : primary
    }

    nonisolated private static func remotePathForAsset(
        baseFolder: String,
        localIdentifier: String,
        creationDate: Date?,
        filename: String
    ) -> String {
        let date = creationDate ?? .now
        let calendar = Calendar(identifier: .gregorian)
        let year = calendar.component(.year, from: date)
        let month = calendar.component(.month, from: date)
        let stampFormatter = DateFormatter()
        stampFormatter.calendar = calendar
        stampFormatter.dateFormat = "yyyy-MM-dd_HH-mm-ss"
        let stamp = stampFormatter.string(from: date)
        let cleanID = safeIdentifier(localIdentifier)
        let cleanFilename = safeFilename(filename, fallbackExtension: nil)
        let prefix = baseFolder.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        return "\(prefix)/\(year)/\(String(format: "%02d", month))/\(stamp)_\(cleanID)_\(cleanFilename)"
    }

    private var canStartNewWork: Bool {
        suspensionReason == nil
    }

    /// Why the sync is currently paused, or nil if it can run. Exposed so the
    /// PhotoSyncSettingsView can render a clear banner instead of letting the
    /// user wonder why nothing is happening after they tapped "Synchroniser".
    public var suspensionReason: String? {
        if ProcessInfo.processInfo.isLowPowerModeEnabled {
            return String(localized: "Mode économie d'énergie actif — la synchro reprendra automatiquement.")
        }
        guard requiresExternalPower else { return nil }
        #if os(iOS)
        UIDevice.current.isBatteryMonitoringEnabled = true
        let state = UIDevice.current.batteryState
        if state == .charging || state == .full {
            return nil
        }
        return String(localized: "En attente du branchement secteur (option « Exiger la charge » activée).")
        #else
        // macOS : pas d'API UIDevice. NSBackgroundActivityScheduler respecte déjà
        // les conditions d'énergie au niveau système ; on ne bloque pas ici.
        return nil
        #endif
    }

    nonisolated private static func stagingDirectory() throws -> URL {
        let caches = try FileManager.default.url(
            for: .cachesDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: true
        )
        let root = caches.appending(path: "PhotoSyncStaging", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    nonisolated private static func safeIdentifier(_ id: String) -> String {
        id.replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: ":", with: "_")
    }

    nonisolated private static func safeFilename(_ name: String, fallbackExtension: String?) -> String {
        let fallback = fallbackExtension.map { "asset.\($0)" } ?? "asset"
        let base = name.isEmpty ? fallback : name
        let forbidden = CharacterSet(charactersIn: "/:")
        return base.components(separatedBy: forbidden).joined(separator: "_")
    }

    nonisolated private static func fallbackExtension(for resource: PHAssetResource) -> String {
        switch resource.type {
        case .photo, .fullSizePhoto:
            return "heic"
        case .video, .fullSizeVideo, .pairedVideo:
            return "mov"
        default:
            return "dat"
        }
    }

    nonisolated private static func mediaTypeName(_ mediaType: PHAssetMediaType) -> String {
        switch mediaType {
        case .image: return "image"
        case .video: return "video"
        case .audio: return "audio"
        default: return "unknown"
        }
    }

    nonisolated private static func authorizationState(from status: PHAuthorizationStatus) -> PhotoSyncAuthorizationState {
        switch status {
        case .authorized:
            return .authorized
        case .limited:
            return .limited
        case .denied:
            return .denied
        case .restricted:
            return .restricted
        case .notDetermined:
            return .notDetermined
        @unknown default:
            return .unknown
        }
    }
}

public enum PhotoSyncError: LocalizedError {
    case authorizationDenied
    case assetMissing
    case noExportableResource

    public var errorDescription: String? {
        switch self {
        case .authorizationDenied:
            return String(localized: "Acces a la phototheque refuse ou limite sans selection exploitable.")
        case .assetMissing:
            return String(localized: "Asset PhotoKit introuvable.")
        case .noExportableResource:
            return String(localized: "Aucune ressource originale exportable.")
        }
    }
}

//
//  Transfer.swift
//  Rclone GUI — Models
//
//  Persistent record of an in-flight or finished transfer.
//  Used by `TransferQueue` (Phase C) and the future Live Activities
//  + background URLSession resume manifest.
//

import Foundation
import SwiftData

public enum TransferKind: String, Codable, Sendable, CaseIterable {
    case download
    case upload
    case move
    case copy
    case sync
    case delete
}

public enum TransferStatus: String, Codable, Sendable, CaseIterable {
    case pending
    case running
    case paused
    case enqueued
    case completed
    case failed
}

public enum TransferSourceKind: String, Codable, Sendable, CaseIterable {
    case remote
    case localFile
    case localFolder
    case photoLibrary
    case fileProvider
    case webURL
}

@Model
public final class TransferBatch {
    @Attribute(.unique) public var id: String
    public var title: String
    public var kindRaw: String
    public var statusRaw: String
    public var createdAt: Date
    public var finishedAt: Date?
    public var totalItems: Int
    public var completedItems: Int
    public var failedItems: Int
    public var bytesTotal: Int64
    public var bytesTransferred: Int64
    public var lastError: String?

    public var kind: TransferKind {
        get { TransferKind(rawValue: kindRaw) ?? .download }
        set { kindRaw = newValue.rawValue }
    }

    public var status: TransferStatus {
        get { TransferStatus(rawValue: statusRaw) ?? .pending }
        set { statusRaw = newValue.rawValue }
    }

    public init(
        id: String = UUID().uuidString,
        title: String,
        kind: TransferKind,
        totalItems: Int
    ) {
        self.id = id
        self.title = title
        self.kindRaw = kind.rawValue
        self.statusRaw = TransferStatus.pending.rawValue
        self.createdAt = .now
        self.totalItems = totalItems
        self.completedItems = 0
        self.failedItems = 0
        self.bytesTotal = 0
        self.bytesTransferred = 0
    }
}

@Model
public final class Transfer {
    // Index SwiftData : sans eux, chaque predicate sur statusRaw/sourceKindRaw/
    // batchID = full table scan qui grossit avec l'historique (polling 500/800 ms,
    // scheduleNext, updateRunningBatches, photo-sync…). Le plus gros gain perf
    // pour le moins de code.
    #Index<Transfer>([\.statusRaw], [\.sourceKindRaw], [\.batchID], [\.startedAt])

    @Attribute(.unique) public var id: String

    /// Stored as raw String to keep SwiftData migration simple.
    public var kindRaw: String
    public var statusRaw: String

    public var sourceRemote: String?
    public var sourcePath: String
    /// The link may contain a signed query. Keep it out of display paths and logs.
    public var sealedSourceURL: Data?

    public var destinationRemote: String?
    public var destinationPath: String

    public var batchID: String?
    public var relativePath: String?
    public var displayName: String?
    public var retryCount: Int
    public var sourceKindRaw: String

    /// True when the transfer source is a directory tree (recursive copy/move/sync).
    /// Used by retry() to dispatch to the correct rclone RPC. Optional with default
    /// nil → treated as false for backward compat with pre-Sprint-3 records.
    public var isDirectoryTransfer: Bool? = false

    /// File d'attente (Transferts Pro) : ordre manuel stable parmi les
    /// transferts `.enqueued`. Plus petit = démarre plus tôt. L'action
    /// « Prioriser » descend cette valeur sous le minimum courant pour passer
    /// devant. 0 par défaut → ordre FIFO par `startedAt`.
    public var queueOrder: Int = 0

    /// Pause AUTOMATIQUE (réseau : hors-ligne ou cellulaire avec
    /// « pause en cellulaire ») par opposition à une pause manuelle. Seuls les
    /// transferts auto-pausés sont repris automatiquement au retour d'une
    /// connexion adéquate ; une pause manuelle n'est jamais levée toute seule.
    public var autoPaused: Bool = false

    public var bytesTotal: Int64
    public var bytesTransferred: Int64

    /// Nombre de fichiers dans le transfert (dossiers BridgeFolderDownloader).
    /// 0 pour les transferts fichier simple. Mis à jour à l'enqueue pour les
    /// dossiers, sert à afficher « 247/412 fichiers » dans la carte UI.
    public var fileCount: Int = 0

    /// Nom du fichier en cours de téléchargement dans un transfert dossier
    /// (BridgeFolderDownloader). Mis à jour par le callback `onProgress`.
    /// Nil pour les transferts fichier simple ou sync/copy.
    public var currentFilename: String?

    public var startedAt: Date
    public var finishedAt: Date?
    public var lastError: String?

    /// rclone job id (returned by async RPC). nil for sync ops.
    public var jobID: Int?

    /// Security-scoped bookmark data pour la destination locale (iCloud Drive,
    /// On My iPhone, etc.). Recréé à chaque pick utilisateur via
    /// `URL.bookmarkData()` dans `TransferQueue.enqueueDownload`. Sur iOS, un
    /// bookmark créé depuis une URL UIDocumentPicker est implicitement
    /// security-scoped — résolu dans `relaunch` via
    /// `URL(resolvingBookmarkData:)` + `startAccessingSecurityScopedResource()`
    /// pour que la goroutine librclone puisse écrire hors-sandbox pendant toute
    /// la durée du transfert — sans ça, l'URL est désallouée dès la fin de la
    /// Task d'enqueue et l'écriture échoue silencieusement (download de dossier
    /// iCloud Drive bloqué à 0 octet, jamais de "terminé"/"échoué").
    /// Optionnel : nil pour les chemins non-security-scoped (sandbox app,
    /// Documents/, Caches/) où la permission est implicite.
    @Attribute(.externalStorage) public var destinationSecurityBookmark: Data?

    public var kind: TransferKind {
        get { TransferKind(rawValue: kindRaw) ?? .download }
        set { kindRaw = newValue.rawValue }
    }

    public var status: TransferStatus {
        get { TransferStatus(rawValue: statusRaw) ?? .pending }
        set { statusRaw = newValue.rawValue }
    }

    public var sourceKind: TransferSourceKind {
        get { TransferSourceKind(rawValue: sourceKindRaw) ?? .remote }
        set { sourceKindRaw = newValue.rawValue }
    }

    public init(
        id: String = UUID().uuidString,
        kind: TransferKind,
        sourceRemote: String? = nil,
        sourcePath: String,
        destinationRemote: String? = nil,
        destinationPath: String,
        batchID: String? = nil,
        relativePath: String? = nil,
        displayName: String? = nil,
        sourceKind: TransferSourceKind = .remote,
        bytesTotal: Int64 = 0,
        status: TransferStatus = .pending
    ) {
        self.id = id
        self.kindRaw = kind.rawValue
        self.statusRaw = status.rawValue
        self.sourceRemote = sourceRemote
        self.sourcePath = sourcePath
        self.destinationRemote = destinationRemote
        self.destinationPath = destinationPath
        self.batchID = batchID
        self.relativePath = relativePath
        self.displayName = displayName
        self.retryCount = 0
        self.sourceKindRaw = sourceKind.rawValue
        self.bytesTotal = bytesTotal
        self.bytesTransferred = 0
        self.startedAt = .now
    }
}

import Foundation

nonisolated struct URLImport: Sendable {
    let source: URL
    let filename: String

    static func parse(_ input: String) -> URL? {
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.contains("\\"),
              text.rangeOfCharacter(from: .controlCharacters) == nil,
              var parts = URLComponents(string: text),
              let scheme = parts.scheme?.lowercased(), ["https", "http"].contains(scheme),
              let host = parts.host, !host.isEmpty,
              parts.user == nil, parts.password == nil,
              parts.port.map({ (1...65535).contains($0) }) ?? true else { return nil }
        parts.fragment = nil
        return parts.url
    }

    static func validName(_ name: String) -> Bool {
        !name.isEmpty && name != "." && name != ".."
            && !name.contains("/") && !name.contains("\\")
            && name.rangeOfCharacter(from: .controlCharacters) == nil
            && name.trimmingCharacters(in: .whitespacesAndNewlines) == name
    }

    static func suggestedName(for text: String) -> String {
        guard let url = parse(text),
              let last = url.path(percentEncoded: true).components(separatedBy: "/").last,
              let name = last.removingPercentEncoding, validName(name) else { return "" }
        return name
    }

    init?(link: String, filename: String) {
        guard let source = Self.parse(link), Self.validName(filename) else { return nil }
        self.source = source
        self.filename = filename
    }

    static func failureMessage(_ reason: String?) -> String {
        switch reason {
        case "copyurl: file exists":
            String(localized: "Ce nom existe déjà dans le dossier. Choisis un autre nom.")
        case "copyurl: destination unavailable":
            String(localized: "Impossible de vérifier le dossier de destination.")
        default:
            String(localized: "Copie impossible. Vérifie le lien direct et les droits d’écriture du dossier.")
        }
    }
}

extension Notification.Name {
    static let urlImportCompleted = Notification.Name("urlImportCompleted")
}

nonisolated enum URLImportError: LocalizedError {
    case duplicate, missingLink

    var errorDescription: String? {
        switch self {
        case .duplicate: String(localized: "Un transfert vers ce fichier est déjà en attente ou en cours.")
        case .missingLink: String(localized: "Lien indisponible. Relance la copie depuis le dossier.")
        }
    }
}

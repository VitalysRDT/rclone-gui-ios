import SwiftUI

struct URLImportSheet: View {
    let remote: String
    let folder: String
    let existingNames: Set<String>
    let onQueued: () -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var link = ""
    @State private var customName: String?
    @State private var saving = false
    @State private var error: String?

    // Derive the suggestion from the complete URL on each render. Incremental
    // input can skip intermediate onChange values when the keyboard is busy.
    private var filename: String { customName ?? URLImport.suggestedName(for: link) }

    private var request: URLImport? { URLImport(link: link, filename: filename) }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("https://…", text: $link)
                        #if os(iOS)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        #endif
                        .autocorrectionDisabled()
                        .onChange(of: link) {
                            if customName?.isEmpty == true { customName = nil }
                            error = nil
                        }
                    if !link.isEmpty && URLImport.parse(link) == nil {
                        Text("Saisis une URL HTTP ou HTTPS sans identifiants.").foregroundStyle(.red)
                    }
                } header: {
                    Text("Lien direct")
                } footer: {
                    Text("Utilise un lien qui renvoie le fichier sans connexion. Les données passent par cet appareil. Garde l’app ouverte pendant le transfert.")
                }
                Section {
                    Label { Text(verbatim: "\(remote):\(folder)") } icon: { Image(systemName: "folder") }
                    TextField("Nom du fichier", text: Binding(
                        get: { filename },
                        set: { customName = $0 }
                    ))
                        .rgNoAutocap()
                        .autocorrectionDisabled()
                        .onChange(of: filename) { error = nil }
                    if !filename.isEmpty && !URLImport.validName(filename) {
                        Text("Saisis un nom de fichier simple, sans chemin.").foregroundStyle(.red)
                    } else if existingNames.contains(filename) {
                        Text(URLImport.failureMessage("copyurl: file exists")).foregroundStyle(.red)
                    }
                } header: {
                    Text("Destination")
                } footer: {
                    Text("La copie s’arrête si un fichier du même nom existe déjà.")
                }
                if let error { Text(error).foregroundStyle(.red) }
            }
            .formStyle(.grouped)
            .disabled(saving)
            .navigationTitle("Importer depuis une URL")
            .rgInlineNavTitle()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Annuler") { dismiss() }.disabled(saving)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Importer") {
                        guard let request, !saving else { return }
                        saving = true
                        Task {
                            do {
                                try await TransferQueue.shared.enqueueURL(request, remote: remote, folder: folder)
                                dismiss()
                                onQueued()
                            } catch {
                                self.error = error.localizedDescription
                                saving = false
                            }
                        }
                    }
                    .disabled(saving || request == nil || existingNames.contains(filename))
                }
            }
        }
        .interactiveDismissDisabled(saving)
        #if os(macOS)
        .frame(minWidth: 450, minHeight: 360)
        #endif
    }
}

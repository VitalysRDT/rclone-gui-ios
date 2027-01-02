import SwiftUI

nonisolated enum PCloudRegion: String, Sendable {
    case us = "api.pcloud.com"
    case europe = "eapi.pcloud.com"

    /// Accept a full rclone token as an alternative to a one-time pCloud code.
    func token(for input: String, exchange: (String, String) async throws -> String) async throws -> String {
        let value = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { throw ValidationError.invalid }
        let json = value.hasPrefix("{") ? value : try await exchange(value, rawValue)
        struct Token: Decodable { let access_token: String }
        let token = try JSONDecoder().decode(Token.self, from: Data(json.utf8))
        guard !token.access_token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw ValidationError.invalid
        }
        return json
    }

    private enum ValidationError: Error { case invalid }
}

struct PCloudAuthorization: View {
    @Bindable var state: WizardState
    let config: OAuthProviderConfig

    @State private var code = ""
    @State private var exchanging = false
    @State private var failed = false
    @State private var task: Task<Void, Never>?

    private var region: PCloudRegion {
        PCloudRegion(rawValue: state.fieldValues["hostname"] ?? "") ?? .us
    }

    var body: some View {
        Section {
            Picker("Région du compte", selection: Binding(get: { region }, set: { newRegion in
                state.fieldValues["hostname"] = newRegion.rawValue
                reset()
            })) {
                Text("États-Unis").tag(PCloudRegion.us)
                Text("Europe").tag(PCloudRegion.europe)
            }
            if let url = config.setupURL {
                Link("Autoriser rclone sur pCloud", destination: url)
            }
            SecureField("Code d’autorisation pCloud", text: $code)
                .rgNoAutocap()
                .autocorrectionDisabled()
                .onChange(of: code) { if !code.isEmpty || failed { reset() } }
            Button {
                let selected = region
                let value = code
                exchanging = true
                failed = false
                task = Task {
                    defer { exchanging = false }
                    do {
                        let token = try await selected.token(for: value) { code, hostname in
                            let data = try JSONEncoder().encode(["code": code, "hostname": hostname])
                            return try await RcloneCore.shared.rpcRaw(
                                "bridge/pcloud-exchange", String(decoding: data, as: UTF8.self)
                            )
                        }
                        try Task.checkCancellation()
                        state.fieldValues["hostname"] = selected.rawValue
                        state.fieldValues["token"] = token
                        state.oauthCompleted = true
                        code = ""
                    } catch {
                        if !Task.isCancelled { failed = true }
                    }
                }
            } label: {
                if exchanging { ProgressView() }
                else if state.oauthCompleted { Label("Token validé", systemImage: "checkmark.seal.fill") }
                else { Text("Valider le code") }
            }
            .disabled(code.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            if failed {
                Text("Vérifie la région du compte et demande un nouveau code pCloud.").foregroundStyle(.red)
            }
        } header: {
            Text("pCloud")
        } footer: {
            Text("Choisis la région où pCloud stocke tes données. Autorise rclone dans le navigateur puis colle ici le code affiché. Tu peux aussi coller le JSON obtenu avec rclone authorize pcloud.")
        }
        .disabled(exchanging)
        .onDisappear { task?.cancel() }
    }

    private func reset() {
        failed = false
        state.oauthCompleted = false
        state.fieldValues.removeValue(forKey: "token")
    }
}

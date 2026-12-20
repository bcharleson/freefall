import FreefallClient
import FreefallCore
import SwiftUI

/// Settings > Models: model servers the user adds, on this Mac or in the cloud.
struct EndpointsSection: View {
    @ObservedObject var state: AppState
    /// The endpoint being added or changed.
    @Binding var draft: ModelEndpoint?

    var body: some View {
        Section(header: FormHeader("Custom endpoints")) {
            ForEach(state.endpoints) { e in
                if draft?.id == e.id { editor } else { row(e) }
            }
            if let draft, !state.endpoints.contains(where: { $0.id == draft.id }) { editor }
            Menu("Add an endpoint") {
                ForEach(ModelEndpoint.presets) { preset in
                    Button(preset.name) { draft = .new(from: preset) }
                }
            }
            .fixedSize()
            .disabled(draft != nil)
            Text("A model server on this Mac, or a cloud one with your own address. Freefall acts on what it sees, so pick a model that reads images.")
                .font(T.callout).foregroundStyle(P.ink2)
        }
    }

    @ViewBuilder var editor: some View {
        if let draft {
            EndpointEditor(state: state, endpoint: draft) { self.draft = nil }.id(draft.id)
        }
    }

    func row(_ e: ModelEndpoint) -> some View {
        let inUse = state.endpointInUse?.id == e.id
        return HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                Text(e.name)
                Text("\(e.model) · \(e.onThisMac ? "this Mac" : e.host)")
                    .font(T.callout).foregroundStyle(P.ink2).lineLimit(1).truncationMode(.middle)
            }
            Spacer()
            if inUse {
                Text("In use").font(T.callout).foregroundStyle(P.landed)
            } else {
                Button("Use") { state.useEndpoint(e) }
            }
            Button("Edit") { draft = e }.disabled(draft != nil)
            Button("Remove") { state.removeEndpoint(e) }
                .disabled(inUse || draft != nil)
                .help(inUse ? "Choose another model first" : "Removes it and its saved key")
        }
    }
}

struct EndpointEditor: View {
    @ObservedObject var state: AppState
    @ViewState var endpoint: ModelEndpoint
    var done: () -> Void
    @ViewState var key = ""
    @ViewState var replacingKey = false
    @ViewState var check: ModelEndpoint.Check?
    @ViewState var saveFailed = false

    init(state: AppState, endpoint: ModelEndpoint, done: @escaping () -> Void) {
        self.state = state
        _endpoint = ViewState(wrappedValue: endpoint)
        self.done = done
    }

    /// The saved key belongs to the address it was saved for (AppState.saveEndpoint).
    var keySaved: Bool {
        guard let saved = state.endpoints.first(where: { $0.id == endpoint.id }), saved.origin == endpoint.origin else { return false }
        return state.keyIsSaved(endpoint.keyAccount)
    }

    /// What Save does to the Keychain: nil leaves it, "" deletes the key.
    var newKey: String? {
        let typed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        return typed.isEmpty ? (replacingKey ? "" : nil) : typed
    }

    var body: some View {
        TextField("Name", text: $endpoint.name)
        Picker("It speaks", selection: $endpoint.format) {
            ForEach(ModelEndpoint.Format.allCases, id: \.self) { Text($0.title).tag($0) }
        }
        TextField(text: $endpoint.address, prompt: Text("https://models.example.com/v1")) { Text("Address").font(T.body) }
            .font(T.mono).autocorrectionDisabled()
        if keySaved && !replacingKey {
            LabeledContent("Key") {
                HStack {
                    Text("Saved in Keychain").foregroundStyle(P.ink2)
                    Button("Replace") { replacingKey = true }
                }
            }
        } else {
            SecureField("Key", text: $key, prompt: Text("Only if the server needs one"))
        }
        HStack {
            TextField(text: $endpoint.model) { Text("Model").font(T.body) }.font(T.mono).autocorrectionDisabled()
            if case .answered(let models) = check, !models.isEmpty {
                Menu("Choose") { ForEach(models, id: \.self) { m in Button(m) { endpoint.model = m } } }.fixedSize()
            }
        }
        if endpoint.format == .chat {
            Picker("Reasoning effort", selection: $endpoint.effort) {
                Text("Server's default").tag("")
                ForEach(ModelEndpoint.efforts, id: \.self) { Text($0.capitalized).tag($0) }
            }
        }
        Picker("Longest reply", selection: $endpoint.maxTokens) {
            Text("Default").tag(Int?.none)
            ForEach([300, 1000, 2000, 4000], id: \.self) { Text("\($0.formatted()) tokens").tag(Int?.some($0)) }
        }
        HStack {
            Button("Check") { runCheck() }.disabled(check == .checking || endpoint.modelsRequest(key: nil) == nil)
            if let check { Text(check.message).font(T.callout).foregroundStyle(P.ink2) }
            Spacer()
            Button("Cancel", action: done)
            Button("Save") {
                if state.saveEndpoint(cleaned, key: newKey) { done() } else { saveFailed = true }
            }
            .keyboardShortcut(.defaultAction)
            .disabled(endpoint.problem != nil)
        }
        if saveFailed {
            Text("Could not save the key to the Keychain. Try again.").font(T.callout).foregroundStyle(P.cutaway)
        } else if let problem = endpoint.problem {
            Text(problem).font(T.callout).foregroundStyle(P.ink2)
        }
    }

    var cleaned: ModelEndpoint {
        var e = endpoint
        e.name = e.name.trimmingCharacters(in: .whitespaces)
        e.address = e.cleanAddress
        e.model = e.model.trimmingCharacters(in: .whitespaces)
        return e
    }

    func runCheck() {
        let key = newKey ?? (keySaved ? KeychainStore.read(account: endpoint.keyAccount) : nil)
        check = .checking
        Task { @MainActor in check = await EndpointCheck.run(endpoint, key: key) }
    }
}

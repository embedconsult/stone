import SwiftUI

/// Sheet for editing a repository's remote URL, username, and password after
/// it already exists — the counterpart to `AddRepoView`'s clone-time fields,
/// since `RepoStore.updateRemote` previously had no UI calling it at all.
struct EditRemoteView: View {
    @EnvironmentObject private var store: RepoStore
    @Environment(\.dismiss) private var dismiss

    let repo: Repo

    @State private var remoteURL: String
    @State private var username: String
    @State private var password = ""
    @State private var extraRemotes: [RepoStore.ExtraRemote] = []
    @State private var extraName = ""
    @State private var extraURL = ""
    @State private var remoteError: String?
    @State private var changingRemotes = false

    init(repo: Repo) {
        self.repo = repo
        let split = RepoStore.splitRemoteURL(repo.remoteURL ?? "")
        _remoteURL = State(initialValue: split.host)
        _username = State(initialValue: split.username)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("Remote") {
                    TextField("https://example.com/repo", text: $remoteURL)
                        .textInputAutocapitalization(.never)
                        .keyboardType(.URL)
                        .autocorrectionDisabled()
                    TextField("Username (optional)", text: $username)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    SecureField("Password (leave blank to keep current)", text: $password)
                }
                if !password.isEmpty && username.trimmingCharacters(in: .whitespaces).isEmpty {
                    Section {
                        Text("A password needs a username to authenticate as.")
                            .font(.caption)
                            .foregroundStyle(.red)
                    }
                }
                Section {
                    ForEach(extraRemotes) { remote in
                        VStack(alignment: .leading) {
                            Text(remote.name)
                            Text(verbatim: remote.url)
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                            if let status = store.syncRecords[repo.id]?.remotes.dropFirst()
                                .first(where: { $0.name == remote.name })?.status {
                                let reason = status.failureReason
                                Text(verbatim: reason ?? "Synced")
                                    .font(.footnote)
                                    .foregroundStyle(reason == nil ? Color.green : Color.red)
                            }
                        }
                        .deleteDisabled(changingRemotes)
                    }
                    .onDelete { offsets in
                        let names = offsets.map { extraRemotes[$0].name }
                        Task { await deleteRemotes(names) }
                    }
                    VStack(alignment: .leading) {
                        TextField("Name", text: $extraName)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                        TextField("URL", text: $extraURL)
                            .textInputAutocapitalization(.never)
                            .keyboardType(.URL)
                            .autocorrectionDisabled()
                        Button("Add") { Task { await addRemote() } }
                            .buttonStyle(.borderless)
                            .disabled(extraName.isEmpty || extraURL.isEmpty)
                    }
                    .disabled(changingRemotes)
                    if let remoteError {
                        Text(verbatim: remoteError)
                            .font(.caption)
                            .foregroundStyle(.red)
                    }
                } header: {
                    Text("Remotes")
                } footer: {
                    Text("Adding or deleting an extra remote takes effect immediately.")
                }
            }
            .task { await changeRemotes {} }
            .navigationTitle("Edit Remote")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        store.updateRemote(repo, remoteURL: combinedURL, password: password.isEmpty ? nil : password)
                        dismiss()
                    }
                    .disabled(!isValid)
                }
            }
        }
    }

    private func addRemote() async {
        await changeRemotes {
            try await store.addExtraRemote(name: extraName, url: extraURL, at: store.fileURL(for: repo).path)
            extraName = ""
            extraURL = ""
        }
    }

    private func deleteRemotes(_ names: [String]) async {
        await changeRemotes {
            for name in names {
                try await store.deleteExtraRemote(name: name, at: store.fileURL(for: repo).path)
                extraRemotes.removeAll { $0.name == name }
            }
        }
    }

    private func changeRemotes(_ change: () async throws -> Void) async {
        guard !changingRemotes else { return }
        changingRemotes = true
        defer { changingRemotes = false }
        remoteError = nil
        do {
            try await change()
            extraRemotes = try await store.extraRemotes(at: store.fileURL(for: repo).path)
        } catch {
            remoteError = error.localizedDescription
        }
    }

    private var isValid: Bool {
        if !password.isEmpty && username.trimmingCharacters(in: .whitespaces).isEmpty {
            return false
        }
        return true
    }

    private var combinedURL: String? {
        let trimmed = remoteURL.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return nil }
        return RepoStore.combinedRemoteURL(host: trimmed, username: username)
    }
}

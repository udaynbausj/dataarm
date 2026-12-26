import Foundation
import Observation
import DataArmCore

/// State behind the connection form. Only the SwiftUI view and `ConnectionFormController` touch it.
@Observable
@MainActor
final class ConnectionFormModel {
    enum Field: Hashable { case name, host, port, user, sshHost, sshPort, sshUser }

    enum TestState: Equatable {
        case idle
        case running
        case success(String)
        case failure(String)
    }

    let id: UUID
    let isNew: Bool
    let existingGroups: [String]

    var name = ""
    var group = ""
    private(set) var environment: ConnectionEnvironment = .local
    private(set) var color: ColorTag = .green
    var host = "127.0.0.1"
    var port = "3306"
    var user = "root"
    var password = ""
    var database = ""
    var tls: TLSMode = .preferred
    var readOnly = false
    var useSSH = false
    var sshHost = ""
    var sshPort = "22"
    var sshUser = ""
    var sshKeyPath = ""

    private(set) var test = TestState.idle
    private(set) var testSpinnerVisible = false
    private(set) var showErrors = false
    private(set) var saving = false
    private(set) var saveError: String?

    private var colorChosenByUser = false
    private var testTask: Task<Void, Never>?
    private var spinnerTask: Task<Void, Never>?
    private var passwordTouched = false
    /// Kept so saving the form does not drop it.
    private let importedPassword: KeychainItem?
    /// True when DataArm has no password for this connection but the program it came from has one.
    private(set) var importedAvailable = false
    private var imported: (reader: ImportedPasswordReader, secrets: SecretStore)?

    var onSave: ((ConnectionProfile, String) async throws -> Void)?
    var onClose: (() -> Void)?

    init(profile: ConnectionProfile?, groups: [String]) {
        existingGroups = groups
        isNew = profile == nil
        id = profile?.id ?? UUID()
        importedPassword = profile?.importedPassword
        guard let p = profile else { return }
        name = p.name
        group = p.group ?? ""
        environment = p.environment
        color = p.color
        colorChosenByUser = true
        host = p.host
        port = String(p.port)
        user = p.user
        database = p.database ?? ""
        tls = p.tls
        readOnly = p.readOnly
        if let ssh = p.ssh {
            useSSH = true
            sshHost = ssh.host
            sshPort = String(ssh.port)
            sshUser = ssh.user
            sshKeyPath = ssh.keyPath ?? ""
        }
    }

    // MARK: Choices that affect other fields

    func setEnvironment(_ e: ConnectionEnvironment) {
        guard e != environment else { return }
        // Production starts read-only. The user can untick it afterwards.
        if e == .production { readOnly = true }
        environment = e
        if !colorChosenByUser {
            switch e {
            case .local: color = .green
            case .development: color = .blue
            case .staging: color = .orange
            case .production: color = .red
            }
        }
        invalidateTest()
    }

    func setColor(_ c: ColorTag) {
        color = c
        colorChosenByUser = true
    }

    func setLoadedPassword(_ p: String) {
        if !passwordTouched { password = p }
    }

    func passwordEdited() { passwordTouched = true; invalidateTest() }

    /// Looks (silently) whether the program this connection came from has a password, when DataArm has none.
    /// Never reads the password itself.
    func offerImportedPassword(for profile: ConnectionProfile, reader: ImportedPasswordReader?, secrets: SecretStore) async {
        guard let reader, !passwordTouched, password.isEmpty else { return }
        let found = await Task.detached { reader.exists(ImportedPasswords.item(for: profile)) }.value
        guard found, !passwordTouched, password.isEmpty else { return }
        importedAvailable = true
        imported = (reader, secrets)
    }

    // MARK: Validation

    var errors: [Field: String] {
        var e: [Field: String] = [:]
        if name.trimmed.isEmpty { e[.name] = "Give the connection a name." }
        if host.trimmed.isEmpty { e[.host] = "Enter a host name or address." }
        else if host.contains(" ") || host.contains("/") { e[.host] = "A host name has no spaces or slashes." }
        if Self.portValue(port) == nil { e[.port] = "Port must be a number from 1 to 65535." }
        if user.trimmed.isEmpty { e[.user] = "Enter a user name." }
        if useSSH {
            if sshHost.trimmed.isEmpty { e[.sshHost] = "Enter the SSH host." }
            if Self.portValue(sshPort) == nil { e[.sshPort] = "Port must be a number from 1 to 65535." }
            if sshUser.trimmed.isEmpty { e[.sshUser] = "Enter the SSH user." }
        }
        return e
    }

    func error(_ f: Field) -> String? { showErrors ? errors[f] : nil }

    private static func portValue(_ s: String) -> Int? {
        guard let n = Int(s.trimmed), (1...65535).contains(n) else { return nil }
        return n
    }

    /// `nil` when something is wrong; the form then shows the messages.
    func makeProfile() -> ConnectionProfile? {
        showErrors = true
        guard errors.isEmpty, let port = Self.portValue(port) else { return nil }
        var ssh: SSHTunnelConfig?
        if useSSH, let sp = Self.portValue(sshPort) {
            ssh = SSHTunnelConfig(host: sshHost.trimmed, port: sp, user: sshUser.trimmed,
                                  keyPath: sshKeyPath.trimmed.isEmpty ? nil : sshKeyPath.trimmed)
        }
        return ConnectionProfile(
            id: id, name: name.trimmed, group: group.trimmed.isEmpty ? nil : group.trimmed,
            environment: environment, color: color, host: host.trimmed, port: port, user: user.trimmed,
            database: database.trimmed.isEmpty ? nil : database.trimmed, tls: tls, ssh: ssh, readOnly: readOnly,
            importedPassword: importedPassword)
    }

    // MARK: Test

    func runTest() {
        guard let profile = makeProfile() else { return }
        testTask?.cancel()
        test = .running
        testSpinnerVisible = false
        spinnerTask?.cancel()
        spinnerTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(150))
            guard !Task.isCancelled, let self, self.test == .running else { return }
            self.testSpinnerVisible = true
        }
        var pw = password.isEmpty ? nil : password
        // Nothing typed on an imported connection: look the same way a real connect does.
        let lookup = pw == nil && importedAvailable ? imported : nil
        testTask = Task { [weak self] in
            var result: TestState
            if let lookup {
                let fetched = await Task.detached { ImportedPasswords.fetch(for: profile, secrets: lookup.secrets, reader: lookup.reader) }.value
                switch fetched {
                case .found(let found):
                    pw = found
                    // DataArm keeps its own copy now, so the form shows it like any saved password.
                    if let self, !self.passwordTouched { self.password = found; self.importedAvailable = false }
                case .refused:
                    guard !Task.isCancelled, let self else { return }
                    self.test = .failure(LiveConnection.refusedMessage)
                    self.testSpinnerVisible = false
                    return
                case .none:
                    break
                }
            }
            let session = Session(profile: profile, password: pw)
            do {
                try await session.open()
                result = .success("Connected. MySQL \(await session.serverVersion)")
            } catch {
                result = .failure(error.dataArmMessage)
            }
            await session.close()
            guard !Task.isCancelled, let self else { return }
            self.test = result
            self.testSpinnerVisible = false
        }
    }

    func cancelTest() {
        testTask?.cancel()
        spinnerTask?.cancel()
        test = .idle
        testSpinnerVisible = false
    }

    private func invalidateTest() {
        if case .running = test { return }
        test = .idle
    }

    // MARK: Save

    func save() {
        guard let profile = makeProfile(), !saving else { return }
        saving = true
        saveError = nil
        let pw = password
        Task {
            do {
                try await onSave?(profile, pw)
                saving = false
                onClose?()
            } catch {
                saving = false
                saveError = error.dataArmMessage
            }
        }
    }

    func cancel() {
        cancelTest()
        onClose?()
    }
}

extension String {
    var trimmed: String { trimmingCharacters(in: .whitespacesAndNewlines) }
}

import AppKit
import DataArmCore
import SwiftUI

struct ConnectionFormView: View {
    @Bindable var model: ConnectionFormModel

    var body: some View {
        VStack(spacing: 0) {
            Form {
                generalSection
                serverSection
                safetySection
                sshSection
            }
            .formStyle(.grouped)
            .scrollContentBackground(.hidden)
            Divider()
            footer
        }
        .frame(width: 540, height: 700)
        .background(Color(nsColor: .windowBackgroundColor))
    }

    // MARK: Sections

    private var generalSection: some View {
        Section {
            field("Name", text: $model.name, prompt: "Production replica", error: model.error(.name))
            HStack {
                TextField("Group", text: $model.group, prompt: Text("None"))
                if !model.existingGroups.isEmpty {
                    Menu {
                        ForEach(model.existingGroups, id: \.self) { g in
                            Button(g) { model.group = g }
                        }
                    } label: {
                        Image(systemName: "chevron.up.chevron.down").imageScale(.small)
                    }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .fixedSize()
                    .help("Pick an existing group")
                    .accessibilityLabel("Existing groups")
                }
            }
            Picker("Environment", selection: Binding(get: { model.environment }, set: { model.setEnvironment($0) })) {
                ForEach(ConnectionEnvironment.allCases, id: \.self) { e in
                    Text(e.rawValue.capitalized).tag(e)
                }
            }
            .pickerStyle(.segmented)
            LabeledContent("Colour") {
                HStack(spacing: 8) {
                    ForEach(ColorTag.allCases, id: \.self) { tag in
                        swatch(tag)
                    }
                }
            }
        }
    }

    private var serverSection: some View {
        Section {
            field("Host", text: $model.host, prompt: "127.0.0.1", error: model.error(.host))
            field("Port", text: $model.port, prompt: "3306", error: model.error(.port))
            field("User", text: $model.user, prompt: "root", error: model.error(.user))
            SecureField("Password", text: Binding(get: { model.password }, set: { model.password = $0; model.passwordEdited() }),
                        prompt: Text(model.importedAvailable ? "Read from the Keychain on first connect" : "Stored in the Keychain"))
            TextField("Database", text: $model.database, prompt: Text("Optional"))
            Picker("TLS", selection: $model.tls) {
                Text("Off").tag(TLSMode.disabled)
                Text("If available").tag(TLSMode.preferred)
                Text("Required").tag(TLSMode.required)
                Text("Required and verified").tag(TLSMode.verifyFull)
            }
        } header: {
            Text("Server")
        }
    }

    private var safetySection: some View {
        Section {
            Toggle("Read-only", isOn: $model.readOnly)
            Text("DataArm refuses to send anything that changes data or tables on this connection.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private var sshSection: some View {
        Section {
            Toggle("Connect through an SSH tunnel", isOn: $model.useSSH.animation())
            if model.useSSH {
                field("SSH host", text: $model.sshHost, prompt: "bastion.example.com", error: model.error(.sshHost))
                field("SSH port", text: $model.sshPort, prompt: "22", error: model.error(.sshPort))
                field("SSH user", text: $model.sshUser, prompt: "ubuntu", error: model.error(.sshUser))
                HStack {
                    TextField("Key file", text: $model.sshKeyPath, prompt: Text("Default (agent or ssh config)"))
                    Button("Choose…") { chooseKey() }
                }
            }
        } header: {
            Text("SSH")
        } footer: {
            if model.useSSH {
                Text("Uses the ssh command on this Mac, so ~/.ssh/config and your agent work as in a terminal.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    // MARK: Pieces

    private func field(_ title: String, text: Binding<String>, prompt: String, error: String?) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            TextField(title, text: text, prompt: Text(prompt))
            if let error {
                Text(error).font(.caption).foregroundStyle(.red)
                    .accessibilityLabel("\(title): \(error)")
            }
        }
    }

    private func swatch(_ tag: ColorTag) -> some View {
        let selected = model.color == tag
        let c = Color(nsColor: Theme.Colors.connection(tag))
        return Button { model.setColor(tag) } label: {
            Circle()
                .fill(c)
                .frame(width: 16, height: 16)
                .overlay(Circle().strokeBorder(Color.primary.opacity(selected ? 0.9 : 0), lineWidth: 2).padding(-3))
        }
        .buttonStyle(.plain)
        .padding(3)
        .accessibilityLabel(tag.rawValue.capitalized)
        .accessibilityAddTraits(selected ? [.isSelected, .isButton] : .isButton)
    }

    private var footer: some View {
        HStack(spacing: 10) {
            testArea
            Spacer(minLength: 8)
            Button("Cancel") { model.cancel() }
                .keyboardShortcut(.cancelAction)
            Button("Save") { model.save() }
                .keyboardShortcut(.defaultAction)
                .disabled(model.saving)
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
    }

    @ViewBuilder
    private var testArea: some View {
        switch model.test {
        case .idle:
            Button("Test") { model.runTest() }
            if let e = model.saveError { status(icon: "xmark.octagon.fill", color: .red, text: e) }
        case .running:
            if model.testSpinnerVisible { ProgressView().controlSize(.small) }
            Text("Testing…").foregroundStyle(.secondary).font(.callout)
            Button("Cancel Test") { model.cancelTest() }
        case .success(let text):
            Button("Test") { model.runTest() }
            status(icon: "checkmark.circle.fill", color: .green, text: text)
        case .failure(let text):
            Button("Test") { model.runTest() }
            status(icon: "xmark.octagon.fill", color: .red, text: text)
        }
    }

    private func status(icon: String, color: Color, text: String) -> some View {
        HStack(alignment: .top, spacing: 5) {
            Image(systemName: icon).foregroundStyle(color)
            Text(text).font(.callout).foregroundStyle(.primary).lineLimit(3).fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: 260, alignment: .leading)
        .accessibilityElement(children: .combine)
    }

    private func chooseKey() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.showsHiddenFiles = true
        panel.directoryURL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".ssh")
        panel.message = "Choose a private key file"
        if panel.runModal() == .OK, let url = panel.url { model.sshKeyPath = url.path }
    }
}

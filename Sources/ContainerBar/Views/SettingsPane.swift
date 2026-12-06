import AppKit
import SwiftUI

struct SettingsPane: View {
    @EnvironmentObject private var service: ContainerService
    let onBack: () -> Void

    @State private var cliPathDraft = ""

    @State private var pathError: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Button(action: onBack) {
                    HStack(spacing: 3) {
                        Image(systemName: "chevron.left")
                        Text("Back")
                    }
                    .font(.callout)
                }
                .buttonStyle(.borderless)
                Spacer()
                Text("Settings")
                    .font(.headline)
                Spacer()
                Color.clear
                    .frame(width: 56, height: 1)
            }
            .padding(.horizontal, 12)
            .padding(.top, 10)

            Form {
                Section("General") {
                    Picker("Refresh interval", selection: $service.refreshInterval) {
                        Text("1 second").tag(1.0)
                        Text("3 seconds").tag(3.0)
                        Text("5 seconds").tag(5.0)
                        Text("10 seconds").tag(10.0)
                        Text("30 seconds").tag(30.0)
                    }
                    Toggle("Launch at login", isOn: $service.launchAtLogin)
                    Toggle("Notify when a container exits", isOn: $service.notificationsEnabled)
                    if service.notificationsEnabled {
                        Toggle("Include recent logs in notifications", isOn: $service.notificationLogPreviews)
                    }
                }

                Section("Runners") {
                    Stepper("Badge runners idle for \(service.idleThresholdMinutes)+ min", value: $service.idleThresholdMinutes, in: 5...180, step: 5)
                    Toggle("Auto-stop idle runners", isOn: $service.autoStopIdleEnabled)
                    if service.autoStopIdleEnabled {
                        Stepper("Stop after \(service.autoStopIdleMinutes) min idle", value: $service.autoStopIdleMinutes, in: 15...720, step: 15)
                    }
                }

                Section("Pinned images") {
                    if service.pinnedImageRefs.isEmpty {
                        Text("None. Pin an image from the Images list to exclude it from unused/reclaimable accounting.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(service.pinnedImageRefs, id: \.self) { ref in
                            HStack {
                                Text(ref)
                                    .font(.caption.monospaced())
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                Spacer()
                                Button {
                                    service.pinnedImageRefs.removeAll { $0 == ref }
                                } label: {
                                    Image(systemName: "xmark.circle")
                                        .font(.caption)
                                }
                                .buttonStyle(.borderless)
                                .help("Unpin \(ref)")
                            }
                        }
                    }
                }

                Section("Container storage") {
                    if service.system?.isRunning == true, let root = service.system?.paths?.appRoot {
                        LabeledContent("In use", value: root)
                            .textSelection(.enabled)
                    }
                    LabeledContent("Next start", value: service.storageFolder.isEmpty ? "Runtime default" : service.storageFolder)
                        .textSelection(.enabled)
                    HStack {
                        Button("Choose folder…") { chooseFolders(forStartup: true) }
                        if !service.storageFolder.isEmpty {
                            Button("Use default") { service.storageFolder = "" }
                        }
                    }
                    Text("Applies when ContainerBar starts services. Existing containers and images stay in their current folder.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Section("Folders to display") {
                    ForEach(service.viewedFolders, id: \.self) { folder in
                        HStack {
                            Text(folder).font(.caption).textSelection(.enabled)
                            Spacer()
                            Button("Remove") { service.viewedFolders.removeAll { $0 == folder } }
                        }
                    }
                    Button("Add folders…") { chooseFolders(forStartup: false) }
                }

                Section("container CLI") {
                    if let path = service.cliPath {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Detected")
                                .foregroundStyle(.secondary)
                            Text(path)
                                .font(.caption.monospaced())
                                .textSelection(.enabled)
                        }
                    } else {
                        Text("Not found. Install with: brew install container")
                            .font(.caption)
                            .foregroundStyle(.orange)
                    }
                    HStack {
                        TextField("Path to container executable", text: $cliPathDraft)
                            .textFieldStyle(.roundedBorder)
                            .font(.caption)
                            .onSubmit(applyPath)
                        Button("Apply") { applyPath() }
                    }
                    if let pathError {
                        Text(pathError)
                            .font(.caption)
                            .foregroundStyle(.red)
                    }
                }
            }
            .formStyle(.grouped)

            VStack(alignment: .leading, spacing: 2) {
                Text("ContainerBar \(appVersion)")
                Text("container CLI \(service.system?.client?.version ?? "—")")
            }
            .font(.caption2)
            .foregroundStyle(.tertiary)
            .padding(.horizontal, 16)
            .padding(.bottom, 10)
        }
        .onAppear { cliPathDraft = service.cliPathSetting }
        .frame(width: 380)
        .frame(minHeight: 340)
    }

    private func chooseFolders(forStartup: Bool) {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = !forStartup
        panel.prompt = "Choose"
        guard panel.runModal() == .OK else { return }
        if forStartup, let url = panel.url {
            service.storageFolder = url.path
        } else {
            for url in panel.urls where !service.viewedFolders.contains(url.path) {
                service.viewedFolders.append(url.path)
            }
        }
    }

    private func applyPath() {
        let path = cliPathDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        let expanded = (path as NSString).expandingTildeInPath
        if !path.isEmpty {
            var directory: ObjCBool = false
            let files = FileManager.default
            guard expanded.hasPrefix("/"),
                  files.fileExists(atPath: expanded, isDirectory: &directory),
                  !directory.boolValue, files.isExecutableFile(atPath: expanded) else {
                pathError = "Enter the full path to an executable file, or clear the field for automatic detection."
                return
            }
        }
        pathError = nil
        cliPathDraft = path
        service.cliPathSetting = path
        service.reconfigureCLI()
    }

    private var appVersion: String {
        (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "dev"
    }
}

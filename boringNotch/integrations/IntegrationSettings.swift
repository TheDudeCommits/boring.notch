//
//  IntegrationSettings.swift
//  boringNotch
//
//  Settings panes for the Jot tab and the Google Drive drop square.
//

import AppKit
import Defaults
import SwiftUI

struct JotSettings: View {
    @ObservedObject private var jot = JotManager.shared
    @Default(.jotEnabled) private var enabled
    @Default(.jotServer) private var server
    @Default(.jotKey) private var key

    var body: some View {
        Form {
            Section {
                Toggle("Show the Jot tab in the notch", isOn: $enabled)
            }
            Section {
                TextField("Server", text: $server, prompt: Text("https://…"))
                SecureField("Device key", text: $key)
                HStack(spacing: 8) {
                    Circle()
                        .fill(statusColor)
                        .frame(width: 8, height: 8)
                    Text(statusText)
                        .foregroundStyle(.secondary)
                }
            } header: {
                Text("Connection")
            } footer: {
                Text("The same list as Jot on your other devices and your AI assistants. Changes made offline sync when the server is reachable.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Section {
                LabeledContent("Add a task", value: "Click New task, type, press Return")
                LabeledContent("Cross off", value: "Click the circle")
                LabeledContent("Edit", value: "Double-click a task")
                LabeledContent("Delete", value: "Hover, click ×, then Undo")
            } header: {
                Text("Using it")
            }
        }
        .navigationTitle("Jot")
    }

    private var statusColor: Color {
        if !jot.isConfigured { return .gray }
        if jot.authFailed { return .red }
        return jot.isLive ? .green : .orange
    }

    private var statusText: String {
        if !jot.isConfigured { return enabled ? "Add the server and key" : "Off" }
        if jot.authFailed { return "The server rejected this key" }
        if jot.isLive { return jot.hasPending ? "Live, sending changes" : "Live" }
        return "Connecting…"
    }
}

struct DevicesSettings: View {
    @ObservedObject private var manager = DevicesManager.shared
    @Default(.devicesEnabled) private var enabled
    @Default(.devicesAttentionDot) private var dot
    @Default(.devicesDotForWarnings) private var dotForWarnings

    var body: some View {
        Form {
            Section {
                Toggle("Show the Devices tab in the notch", isOn: $enabled)
                Toggle("Show a dot beside the notch when a machine needs attention", isOn: $dot)
                Toggle("Also for warnings (not just urgent problems)", isOn: $dotForWarnings)
                    .disabled(!dot)
            } footer: {
                Text("Urgent: offline for 2 minutes, under 20 GB free, critical memory pressure or battery. Warnings: under 50 GB free, high memory pressure, CPU above 90% for 2 minutes, a hot GPU, or leftover dev servers and headless browsers.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Section {
                if manager.devices.isEmpty {
                    Text(Defaults[.jotServer].isEmpty ? "Connect Jot first; devices report to the same server." : "No reports yet.")
                        .foregroundStyle(.secondary)
                }
                ForEach(manager.devices) { device in
                    HStack {
                        Text(device.name)
                        Spacer()
                        if let seen = device.seenDate {
                            Text(DevicesManager.isOffline(device) ? "offline" : "reported \(Int(Date().timeIntervalSince(seen)))s ago")
                                .foregroundStyle(.secondary)
                                .font(.caption)
                        }
                    }
                }
            } header: {
                Text("Machines")
            } footer: {
                Text("Each machine runs a small reporter (jot/agents) that posts its load to the Jot server every 15 seconds.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .navigationTitle("Devices")
    }
}

struct DriveSettings: View {
    @ObservedObject private var drive = GoogleDriveService.shared
    @Default(.driveEnabled) private var enabled
    @Default(.driveFolderName) private var folderName
    @Default(.driveLinkRole) private var role
    @Default(.driveRecentUploads) private var recent
    @Default(.driveClientID) private var clientID
    @Default(.driveClientSecret) private var clientSecret

    var body: some View {
        Form {
            Section {
                Toggle("Show the Drive square in the shelf", isOn: $enabled)
            } footer: {
                Text("Drag files onto the notch, then drop them on the Drive square. Each file uploads, is shared, and its link is copied. Folders upload as a zip.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section {
                if drive.isSignedIn {
                    HStack {
                        Text(drive.accountEmail.isEmpty ? "Signed in" : drive.accountEmail)
                        Spacer()
                        Button("Sign Out") { drive.signOut() }
                    }
                } else {
                    HStack {
                        Text(drive.isConfigured ? "Not signed in" : "Needs a Google client (below)")
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button("Sign In with Google…") { drive.signIn() }
                            .disabled(!drive.isConfigured)
                    }
                }
            } header: {
                Text("Google account")
            } footer: {
                Text("Boring Notch can only see the files it uploads, not the rest of your Drive.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section {
                TextField("Folder in My Drive", text: $folderName, prompt: Text("My Drive"))
                Picker("Anyone with the link can", selection: $role) {
                    ForEach(DriveLinkRole.allCases) { role in
                        Text(role.verb).tag(role)
                    }
                }
            } header: {
                Text("Uploads")
            }

            if !recent.isEmpty {
                Section {
                    ForEach(recent.prefix(6)) { upload in
                        HStack {
                            Text(upload.name)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Spacer()
                            Text(upload.date, style: .relative)
                                .foregroundStyle(.secondary)
                                .font(.caption)
                            Button("Copy Link") { drive.copyLink(upload) }
                        }
                    }
                } header: {
                    Text("Recent uploads")
                }
            }

            if !drive.hasBundledClient {
                Section {
                    TextField("Client ID", text: $clientID)
                    SecureField("Client secret", text: $clientSecret)
                } header: {
                    Text("Google client")
                } footer: {
                    Text("A Desktop app OAuth client from Google Cloud Console, with the Drive API enabled.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .navigationTitle("Google Drive")
    }
}

//
//  DriveDropView.swift
//  boringNotch
//
//  The Google Drive square beside AirDrop in the shelf. Drop files on it to upload them,
//  share them as "anyone with the link", and copy the link. Click it to copy the last link
//  again; right-click for recent uploads.
//

import AppKit
import Defaults
import SwiftUI
import UniformTypeIdentifiers

struct DriveDropView: View {
    @EnvironmentObject private var vm: BoringViewModel
    @ObservedObject private var drive = GoogleDriveService.shared
    @Default(.driveRecentUploads) private var recent
    @State private var targeted = false

    var body: some View {
        square
            .onDrop(of: [.fileURL, .item], isTargeted: $targeted) { providers in
                vm.dropEvent = true
                Task {
                    let urls = await Self.fileURLs(from: providers)
                    drive.upload(urls)
                }
                return true
            }
            .onChange(of: targeted) { _, isTargeted in
                vm.driveDropTargeting = isTargeted
            }
            .onTapGesture(perform: tap)
            .contextMenu { menu }
            .help(helpText)
    }

    // MARK: - Look

    private var square: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 12)
                .fill(
                    LinearGradient(colors: [Color.black.opacity(0.35), Color.black.opacity(0.20)],
                                   startPoint: .topLeading, endPoint: .bottomTrailing)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 12)
                        .stroke(
                            targeted ? Color.accentColor.opacity(0.9) : Color.white.opacity(0.1),
                            style: StrokeStyle(lineWidth: 3, lineCap: .round, dash: [10])
                        )
                )
                .shadow(color: Color.black.opacity(0.6), radius: 6, x: 0, y: 2)

            VStack(spacing: 5) {
                ZStack {
                    Circle()
                        .fill(Color.white.opacity(targeted ? 0.11 : 0.09))
                        .frame(width: 55, height: 55)
                    badge
                        .scaleEffect(targeted ? 1.06 : 1.0)
                        .animation(.spring(response: 0.36, dampingFraction: 0.7), value: targeted)
                }
                Text(title)
                    .font(.system(.headline, design: .rounded))
                    .foregroundColor(.white.opacity(0.8))
                    .lineLimit(1)
                    .truncationMode(.middle)
                if let subtitle {
                    Text(subtitle)
                        .font(.system(size: 10, weight: .medium, design: .rounded))
                        .foregroundStyle(.white.opacity(0.45))
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }
            .padding(12)
            .animation(.smooth(duration: 0.25), value: drive.phase)
        }
        .contentShape(RoundedRectangle(cornerRadius: 12))
    }

    @ViewBuilder
    private var badge: some View {
        switch drive.phase {
        case .signingIn:
            ProgressView()
                .progressViewStyle(.circular)
                .controlSize(.small)
                .tint(.white)
        case let .uploading(_, _, _, progress):
            ZStack {
                Circle().stroke(.white.opacity(0.15), lineWidth: 3)
                Circle()
                    .trim(from: 0, to: max(0.02, progress))
                    .stroke(.white.opacity(0.9), style: StrokeStyle(lineWidth: 3, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                    .animation(.linear(duration: 0.2), value: progress)
                Text("\(Int(progress * 100))")
                    .font(.system(size: 11, weight: .semibold, design: .rounded).monospacedDigit())
                    .foregroundStyle(.white.opacity(0.9))
            }
            .frame(width: 34, height: 34)
        case .done:
            Image(systemName: "link")
                .font(.system(size: 20, weight: .semibold))
                .foregroundStyle(.white)
                .transition(.scale.combined(with: .opacity))
        case .failed:
            Image(systemName: "exclamationmark")
                .font(.system(size: 20, weight: .bold))
                .foregroundStyle(.white.opacity(0.8))
        case .idle:
            DriveGlyph()
                .frame(width: 30, height: 30)
                .opacity(drive.isSignedIn ? 1 : 0.5)
                .saturation(drive.isSignedIn ? 1 : 0.3)
        }
    }

    private var title: String {
        switch drive.phase {
        case let .uploading(name, _, _, _): return name
        case let .done(count): return count == 1 ? "Link copied" : "\(count) links copied"
        case .failed: return "Not uploaded"
        case .signingIn, .idle: return "Drive"
        }
    }

    private var subtitle: String? {
        switch drive.phase {
        case .signingIn: return "Finish in your browser"
        case let .uploading(_, index, count, _): return count > 1 ? "\(index) of \(count)" : "Uploading"
        case .done: return "Anyone with the link can \(Defaults[.driveLinkRole].verb.lowercased())"
        case let .failed(message): return message
        case .idle:
            if !drive.isConfigured { return "Not set up" }
            if !drive.isSignedIn { return "Click to sign in" }
            return "Drop to share"
        }
    }

    private var helpText: String {
        if !drive.isSignedIn { return "Sign in to Google, then drop files here to upload and share them" }
        return recent.isEmpty ? "Drop files to upload and copy a share link"
                              : "Drop files to upload and share. Click to copy the last link again."
    }

    // MARK: - Actions

    private func tap() {
        switch drive.phase {
        case .uploading, .signingIn:
            return
        case .failed:
            drive.dismissStatus()
        case .done, .idle:
            if !drive.isSignedIn {
                drive.signIn()
            } else {
                drive.copyLastLink()
            }
        }
    }

    @ViewBuilder
    private var menu: some View {
        if !recent.isEmpty {
            Section("Copy link") {
                ForEach(recent.prefix(8)) { upload in
                    Button(upload.name) { drive.copyLink(upload) }
                }
            }
        }
        if drive.isSignedIn, let folder = drive.folderURL {
            Button("Open Upload Folder in Drive") { NSWorkspace.shared.open(folder) }
        }
        Divider()
        if drive.isSignedIn {
            Button(drive.accountEmail.isEmpty ? "Sign Out of Google" : "Sign Out (\(drive.accountEmail))") {
                drive.signOut()
            }
        } else {
            Button("Sign In to Google…") { drive.signIn() }
        }
        Button("Drive Settings…") {
            DispatchQueue.main.async { SettingsWindowController.shared.showWindow() }
        }
    }

    private static func fileURLs(from providers: [NSItemProvider]) async -> [URL] {
        var urls: [URL] = []
        for provider in providers {
            if let url = await provider.extractFileURL() {
                urls.append(url)
            } else if let url = await provider.extractItem(), url.isFileURL {
                urls.append(url)
            }
        }
        return urls
    }
}

/// A small three-colour triangle, in the spirit of Drive's mark.
struct DriveGlyph: View {
    var body: some View {
        Canvas { context, size in
            let side = min(size.width, size.height)
            let line = side * 0.2
            let height = side * 0.866
            let originX = (size.width - side) / 2
            let originY = (size.height - height) / 2
            let top = CGPoint(x: originX + side / 2, y: originY + line * 0.55)
            let left = CGPoint(x: originX + line * 0.6, y: originY + height - line * 0.45)
            let right = CGPoint(x: originX + side - line * 0.6, y: originY + height - line * 0.45)
            func stroke(_ a: CGPoint, _ b: CGPoint, _ color: Color) {
                var path = Path()
                path.move(to: a)
                path.addLine(to: b)
                context.stroke(path, with: .color(color), style: StrokeStyle(lineWidth: line, lineCap: .round))
            }
            stroke(top, left, Color(red: 0.0, green: 0.67, blue: 0.28))
            stroke(top, right, Color(red: 1.0, green: 0.73, blue: 0.0))
            stroke(left, right, Color(red: 0.15, green: 0.52, blue: 0.99))
        }
    }
}

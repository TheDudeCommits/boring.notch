//
//  NotchSnapshot.swift
//  boringNotch
//
//  Off by default. With `defaults write theboringteam.boringnotch debugSnapshots -bool true`,
//  posting the distributed notification "theboringteam.boringnotch.snapshot" opens the notch
//  on the tab named by `debugSnapshotTab` (home, jot, devices, shelf), renders the notch window
//  to <container>/tmp/notch-snapshot.png, and closes it again. It draws only this app's own
//  window, so it needs no screen-recording permission. Used to check the UI over SSH.
//

import AppKit
import SwiftUI

extension Notification.Name {
    static let notchSnapshotOpen = Notification.Name("boringNotch.snapshot.open")
    static let notchSnapshotClose = Notification.Name("boringNotch.snapshot.close")
}

@MainActor
enum NotchSnapshot {
    private static var installed = false

    static func installIfEnabled() {
        guard !installed, UserDefaults.standard.bool(forKey: "debugSnapshots") else { return }
        installed = true
        DistributedNotificationCenter.default().addObserver(
            forName: Notification.Name("theboringteam.boringnotch.snapshot"), object: nil, queue: .main
        ) { _ in
            Task { @MainActor in await take() }
        }
    }

    private static func take() async {
        let tab: NotchViews
        switch UserDefaults.standard.string(forKey: "debugSnapshotTab") ?? "home" {
        case "jot": tab = .jot
        case "devices": tab = .devices
        case "shelf": tab = .shelf
        default: tab = .home
        }
        NotificationCenter.default.post(name: .notchSnapshotOpen, object: nil)
        try? await Task.sleep(for: .milliseconds(150))
        BoringViewCoordinator.shared.currentView = tab
        try? await Task.sleep(for: .milliseconds(1500))

        if let window = NSApp.windows.first(where: { $0 is BoringNotchSkyLightWindow && $0.isVisible }),
           let view = window.contentView,
           let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) {
            view.cacheDisplay(in: view.bounds, to: rep)
            let out = FileManager.default.temporaryDirectory.appendingPathComponent("notch-snapshot.png")
            try? rep.representation(using: .png, properties: [:])?.write(to: out)
            let screen = window.screen?.frame ?? .zero
            let info = "window \(window.frame) screen \(screen) movable \(window.isMovable)\n"
            try? info.write(to: out.deletingPathExtension().appendingPathExtension("txt"), atomically: true, encoding: .utf8)
        }
        NotificationCenter.default.post(name: .notchSnapshotClose, object: nil)
    }
}

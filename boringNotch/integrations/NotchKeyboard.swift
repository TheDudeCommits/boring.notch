//
//  NotchKeyboard.swift
//  boringNotch
//
//  Typing inside the notch (Jot's composer) without activating the app.
//

import AppKit
import SwiftUI

@MainActor
enum NotchKeyboard {
    fileprivate static weak var activeHost: NotchKeyboardEnabler.Host?

    /// Makes the notch window key so a text field in it receives typing.
    static func focusNotch() {
        activeHost?.notchWindow?.makeKey()
    }

    /// Hands the keyboard back to the app the person was using.
    static func returnFocus() {
        if let app = NSWorkspace.shared.frontmostApplication, app != NSRunningApplication.current {
            app.activate()
        }
    }
}

/// While this view is on screen, the notch window may take typing; when it leaves, typing goes back.
struct NotchKeyboardEnabler: NSViewRepresentable {
    final class Host: NSView {
        weak var notchWindow: BoringNotchSkyLightWindow?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let window = window as? BoringNotchSkyLightWindow {
                notchWindow = window
                window.acceptsKeyboard = true
                NotchKeyboard.activeHost = self
            } else {
                release()
            }
        }

        func release() {
            notchWindow?.acceptsKeyboard = false
            notchWindow = nil
            if NotchKeyboard.activeHost === self { NotchKeyboard.activeHost = nil }
        }
    }

    func makeNSView(context: Context) -> Host { Host(frame: .zero) }
    func updateNSView(_ nsView: Host, context: Context) {}
    static func dismantleNSView(_ nsView: Host, coordinator: ()) { nsView.release() }
}

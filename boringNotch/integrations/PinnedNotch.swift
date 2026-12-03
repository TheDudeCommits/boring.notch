//
//  PinnedNotch.swift
//  boringNotch
//
//  Pin the open notch. While pinned and on an ordinary desktop it stays open, and it can be
//  dragged by its top bar and resized from its corner. Dragging it back near the notch snaps
//  it home. In a full-screen app it closes and keeps out of sight (with "Hide for all apps")
//  until hovered. Unpinning returns it to the notch at its usual size.
//

import AppKit
import Combine
import Defaults
import SwiftUI

extension Defaults.Keys {
    static let notchPinned = Key<Bool>("notchPinned", default: false)
    static let pinnedNotchFrame = Key<PinnedNotch.SavedFrame?>("pinnedNotchFrame", default: nil)
}

@MainActor
enum PinnedNotch {
    /// Where the pinned notch sits, relative to its screen: distance from the screen's left and
    /// top edges, and the open notch's content size.
    struct SavedFrame: Codable, Equatable, Defaults.Serializable {
        var left: Double
        var top: Double
        var width: Double
        var height: Double
    }

    static let minSize = CGSize(width: 560, height: 180)

    private static var moveObservers: [ObjectIdentifier: NSObjectProtocol] = [:]
    private static var settleTasks: [ObjectIdentifier: Task<Void, Never>] = [:]
    private static var applying = false

    /// True when the notch should refuse to close: pinned, and not in a full-screen space.
    static func holdsOpen(_ vm: BoringViewModel) -> Bool {
        Defaults[.notchPinned] && !vm.hideOnClosed
    }

    static func togglePin(_ vm: BoringViewModel) {
        Defaults[.notchPinned].toggle()
        apply(vm)
    }

    /// Puts the window where it belongs for the current pin and full-screen state.
    static func apply(_ vm: BoringViewModel, enteringFullScreen: Bool = false) {
        guard let window = vm.window, let screen = screen(for: vm, window: window) else { return }
        observeMoves(of: window, vm: vm)
        applying = true
        defer { applying = false }

        if holdsOpen(vm) {
            let saved = Defaults[.pinnedNotchFrame]
            let size = clampedSize(CGSize(width: saved?.width ?? openNotchSize.width,
                                          height: saved?.height ?? openNotchSize.height), on: screen)
            vm.openSize = size
            let frame = clampedFrame(windowFrame(for: saved, size: size, on: screen), on: screen)
            window.isMovable = true
            if window.frame != frame { window.setFrame(frame, display: true, animate: false) }
            vm.isDetached = isDetached(frame, on: screen)
            if vm.notchState == .closed {
                withAnimation(.spring(response: 0.42, dampingFraction: 0.8)) { vm.open() }
            } else {
                vm.notchSize = size
            }
        } else {
            window.isMovable = false
            vm.isDetached = false
            vm.openSize = openNotchSize
            let home = NSRect(x: screen.frame.midX - windowSize.width / 2,
                              y: screen.frame.maxY - windowSize.height,
                              width: windowSize.width, height: windowSize.height)
            if window.frame != home { window.setFrame(home, display: true, animate: false) }
            if vm.notchState == .open { vm.notchSize = openNotchSize }
            if enteringFullScreen && vm.notchState == .open { vm.close() }
        }
    }

    /// Live resize from the corner grip. Keeps the top edge fixed; when the notch is at home
    /// (top centre) it grows from the middle so it stays centred under the notch.
    static func resize(_ vm: BoringViewModel, to requested: CGSize, startFrame: NSRect) {
        guard holdsOpen(vm), let window = vm.window, let screen = screen(for: vm, window: window) else { return }
        let size = clampedSize(requested, on: screen)
        vm.openSize = size
        vm.notchSize = size
        let x = vm.isDetached ? startFrame.minX : screen.frame.midX - size.width / 2
        let frame = NSRect(x: x, y: startFrame.maxY - (size.height + shadowPadding),
                           width: size.width, height: size.height + shadowPadding)
        window.setFrame(frame, display: true, animate: false)
    }

    static func save(_ vm: BoringViewModel) {
        guard holdsOpen(vm), let window = vm.window, let screen = screen(for: vm, window: window) else { return }
        let frame = window.frame
        Defaults[.pinnedNotchFrame] = SavedFrame(
            left: frame.minX - screen.frame.minX,
            top: screen.frame.maxY - frame.maxY,
            width: vm.openSize.width,
            height: vm.openSize.height
        )
    }

    // MARK: - Moving

    private static func observeMoves(of window: NSWindow, vm: BoringViewModel) {
        let id = ObjectIdentifier(window)
        guard moveObservers[id] == nil else { return }
        moveObservers[id] = NotificationCenter.default.addObserver(
            forName: NSWindow.didMoveNotification, object: window, queue: .main
        ) { [weak vm] _ in
            Task { @MainActor in
                guard let vm, !applying, holdsOpen(vm) else { return }
                windowMoved(vm)
            }
        }
    }

    private static func windowMoved(_ vm: BoringViewModel) {
        guard let window = vm.window, let screen = screen(for: vm, window: window) else { return }
        let detached = isDetached(window.frame, on: screen)
        if detached != vm.isDetached {
            withAnimation(.smooth(duration: 0.25)) { vm.isDetached = detached }
        }
        // When the drag settles: snap home if it was dropped near the notch, then remember it.
        let id = ObjectIdentifier(window)
        settleTasks[id]?.cancel()
        settleTasks[id] = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(350))
            guard !Task.isCancelled, NSEvent.pressedMouseButtons == 0 else { return }
            let frame = window.frame
            if frame.maxY > screen.frame.maxY - 70, abs(frame.midX - screen.frame.midX) < 90 {
                let home = NSRect(x: screen.frame.midX - frame.width / 2, y: screen.frame.maxY - frame.height,
                                  width: frame.width, height: frame.height)
                applying = true
                window.setFrame(home, display: true, animate: true)
                applying = false
                withAnimation(.smooth(duration: 0.25)) { vm.isDetached = false }
            }
            save(vm)
        }
    }

    // MARK: - Geometry

    private static func screen(for vm: BoringViewModel, window: NSWindow) -> NSScreen? {
        if let uuid = vm.screenUUID, let screen = NSScreen.screen(withUUID: uuid) { return screen }
        return window.screen ?? NSScreen.main
    }

    private static func isDetached(_ frame: NSRect, on screen: NSScreen) -> Bool {
        frame.maxY < screen.frame.maxY - 1.5 || abs(frame.midX - screen.frame.midX) > 1.5
    }

    private static func clampedSize(_ size: CGSize, on screen: NSScreen) -> CGSize {
        CGSize(
            width: min(max(size.width, minSize.width), screen.frame.width - 40),
            height: min(max(size.height, minSize.height), screen.frame.height * 0.85)
        )
    }

    private static func windowFrame(for saved: SavedFrame?, size: CGSize, on screen: NSScreen) -> NSRect {
        let height = size.height + shadowPadding
        guard let saved else {
            return NSRect(x: screen.frame.midX - size.width / 2, y: screen.frame.maxY - height,
                          width: size.width, height: height)
        }
        return NSRect(x: screen.frame.minX + saved.left, y: screen.frame.maxY - saved.top - height,
                      width: size.width, height: height)
    }

    private static func clampedFrame(_ frame: NSRect, on screen: NSScreen) -> NSRect {
        var f = frame
        f.origin.x = min(max(f.minX, screen.frame.minX), screen.frame.maxX - f.width)
        f.origin.y = min(max(f.minY, screen.frame.minY), screen.frame.maxY - f.height)
        return f
    }
}

// MARK: - Views

/// The empty part of the pinned notch's top bar: drag it to move the notch.
struct NotchDragArea: NSViewRepresentable {
    final class DragView: NSView {
        override func mouseDown(with event: NSEvent) {
            window?.performDrag(with: event)
        }
        override var mouseDownCanMoveWindow: Bool { true }
    }

    func makeNSView(context: Context) -> DragView { DragView() }
    func updateNSView(_ nsView: DragView, context: Context) {}
}

/// The corner grip that resizes the pinned notch.
struct NotchResizeGrip: View {
    @ObservedObject var vm: BoringViewModel
    @State private var hovering = false

    var body: some View {
        ZStack {
            GripTracker(vm: vm)
            Canvas { context, size in
                for i in 0..<3 {
                    let inset = CGFloat(i) * 4 + 3
                    var path = Path()
                    path.move(to: CGPoint(x: size.width - 3, y: inset))
                    path.addLine(to: CGPoint(x: inset, y: size.height - 3))
                    context.stroke(path, with: .color(.white.opacity(hovering ? 0.55 : 0.22)),
                                   style: StrokeStyle(lineWidth: 1.2, lineCap: .round))
                }
            }
            .allowsHitTesting(false)
        }
        .frame(width: 16, height: 16)
        .onHover { hovering = $0 }
        .help("Drag to resize")
    }

    /// Tracks the drag in screen coordinates, so the window can resize under the pointer.
    private struct GripTracker: NSViewRepresentable {
        let vm: BoringViewModel

        final class TrackerView: NSView {
            weak var vm: BoringViewModel?
            private var startMouse: NSPoint = .zero
            private var startSize: CGSize = .zero
            private var startFrame: NSRect = .zero

            override func mouseDown(with event: NSEvent) {
                guard let vm, let window else { return }
                startMouse = NSEvent.mouseLocation
                startSize = vm.openSize
                startFrame = window.frame
            }

            override func mouseDragged(with event: NSEvent) {
                guard let vm else { return }
                let now = NSEvent.mouseLocation
                let dx = now.x - startMouse.x
                let dy = startMouse.y - now.y
                let widthGain = vm.isDetached ? dx : dx * 2  // centred notch grows on both sides
                PinnedNotch.resize(vm, to: CGSize(width: startSize.width + widthGain, height: startSize.height + dy),
                                   startFrame: startFrame)
            }

            override func mouseUp(with event: NSEvent) {
                if let vm { PinnedNotch.save(vm) }
            }
        }

        func makeNSView(context: Context) -> TrackerView {
            let view = TrackerView()
            view.vm = vm
            return view
        }

        func updateNSView(_ nsView: TrackerView, context: Context) { nsView.vm = vm }
    }
}

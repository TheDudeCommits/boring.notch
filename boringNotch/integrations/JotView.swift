//
//  JotView.swift
//  boringNotch
//
//  The Jot tab: open tasks and the "New task" line on the left, crossed-off tasks on
//  the right (most recent first). Crossing a task off ticks it in place, then it glides over.
//

import Defaults
import SwiftUI

struct JotView: View {
    @EnvironmentObject var vm: BoringViewModel
    @ObservedObject private var jot = JotManager.shared

    @Namespace private var rows
    @State private var draft = ""
    @FocusState private var composerFocused: Bool
    @State private var settling: Set<String> = []
    @State private var editingID: String?
    @State private var editText = ""
    @FocusState private var editFocused: Bool
    @State private var holdingOpen = false
    @State private var showUndo = false
    @State private var undoTask: Task<Void, Never>?

    static let gold = Color(red: 1.0, green: 0.773, blue: 0.239)
    private let rowFont = Font.system(size: 13, weight: .medium, design: .rounded)

    var body: some View {
        Group {
            if jot.isConfigured {
                lists
            } else {
                setup
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(NotchKeyboardEnabler())
        .onChange(of: wantsToStayOpen) { _, stay in holdNotchOpen(stay) }
        .onChange(of: editFocused) { _, focused in
            if !focused { commitEdit() }
        }
        .onChange(of: jot.lastDeleted) { _, deleted in
            guard deleted != nil else { return }
            showUndo = true
            undoTask?.cancel()
            undoTask = Task {
                try? await Task.sleep(for: .seconds(5))
                guard !Task.isCancelled else { return }
                withAnimation(.easeOut(duration: 0.2)) { showUndo = false }
            }
        }
        .onAppear { jot.refresh() }
        .onDisappear {
            holdNotchOpen(false)
            commitEdit()
        }
    }

    /// Keep the notch open while something is being typed, so moving the mouse doesn't lose it.
    private var wantsToStayOpen: Bool {
        (composerFocused && !draft.isEmpty) || editingID != nil
    }

    private func holdNotchOpen(_ stay: Bool) {
        if stay && !holdingOpen {
            SharingStateManager.shared.beginInteraction()
            holdingOpen = true
        } else if !stay && holdingOpen {
            SharingStateManager.shared.endInteraction()
            holdingOpen = false
        }
    }

    // MARK: - Lists

    private var lists: some View {
        HStack(alignment: .top, spacing: 14) {
            VStack(alignment: .leading, spacing: 0) {
                composer
                ScrollView(.vertical, showsIndicators: false) {
                    VStack(spacing: 0) {
                        ForEach(jot.openTasks) { task in row(task) }
                    }
                }
                .overlay {
                    if jot.openTasks.isEmpty {
                        Text("All clear")
                            .font(rowFont)
                            .foregroundStyle(.white.opacity(0.28))
                    }
                }
            }
            .frame(maxWidth: .infinity)

            Rectangle()
                .fill(.white.opacity(0.08))
                .frame(width: 1)
                .padding(.vertical, 6)

            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 6) {
                    Text("Done")
                        .font(.system(size: 11, weight: .semibold, design: .rounded))
                        .foregroundStyle(.white.opacity(0.32))
                    Spacer()
                    if !jot.isLive || jot.hasPending {
                        Circle()
                            .strokeBorder(.white.opacity(0.35), lineWidth: 1.2)
                            .frame(width: 7, height: 7)
                            .help(jot.authFailed ? "Jot rejected the key" : "Not synced yet")
                    }
                }
                .frame(height: 26)
                ScrollView(.vertical, showsIndicators: false) {
                    VStack(spacing: 0) {
                        ForEach(jot.doneTasks) { task in row(task) }
                    }
                }
            }
            .frame(width: 210)
        }
        .padding(.horizontal, 8)
        .padding(.top, 2)
        .animation(.spring(response: 0.5, dampingFraction: 0.86), value: jot.tasks)
    }

    private var composer: some View {
        HStack(spacing: 9) {
            Image(systemName: "plus")
                .font(.system(size: 10, weight: .heavy))
                .foregroundStyle(Self.gold)
                .frame(width: 15, height: 15)
                .padding(4)
            TextField("New task", text: $draft)
                .textFieldStyle(.plain)
                .font(rowFont)
                .foregroundStyle(.white)
                .focused($composerFocused)
                .onSubmit(submit)
                .onExitCommand {
                    draft = ""
                    composerFocused = false
                }
            if showUndo, jot.lastDeleted != nil {
                Button("Undo") {
                    jot.undoDelete()
                    showUndo = false
                }
                .buttonStyle(.plain)
                .font(.system(size: 11, weight: .semibold, design: .rounded))
                .foregroundStyle(Self.gold)
                .transition(.opacity)
            }
        }
        .frame(height: 26)
        .contentShape(Rectangle())
        .simultaneousGesture(TapGesture().onEnded {
            NotchKeyboard.focusNotch()
            composerFocused = true
        })
        .background {
            // ⌘Z brings back the last deleted task while the composer has the keyboard
            Button("") { jot.undoDelete() }
                .keyboardShortcut("z", modifiers: .command)
                .opacity(0)
                .allowsHitTesting(false)
        }
    }

    private func row(_ task: JotTask) -> some View {
        JotRowView(
            task: task,
            shownDone: task.done || settling.contains(task.id),
            isEditing: editingID == task.id,
            editText: $editText,
            editFocused: $editFocused,
            onToggle: { toggle(task) },
            onDelete: { withAnimation(.easeOut(duration: 0.2)) { jot.delete(task) } },
            onStartEdit: { startEdit(task) }
        )
        .matchedGeometryEffect(id: task.id, in: rows)
        .transition(.opacity)
    }

    // MARK: - Actions

    private func submit() {
        let text = draft
        draft = ""
        jot.add(text)
        composerFocused = true
    }

    private func toggle(_ task: JotTask) {
        guard !task.done else {
            jot.toggle(task)
            return
        }
        // tick in place first, then let it glide over to Done
        settling.insert(task.id)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.55) {
            jot.toggle(task)
            settling.remove(task.id)
        }
    }

    private func startEdit(_ task: JotTask) {
        editText = task.text
        editingID = task.id
        NotchKeyboard.focusNotch()
        DispatchQueue.main.async { editFocused = true }
    }

    private func commitEdit() {
        guard let id = editingID else { return }
        editingID = nil
        if let task = jot.tasks.first(where: { $0.id == id }) {
            jot.edit(task, to: editText)
        }
    }

    // MARK: - Not set up yet

    private var setup: some View {
        VStack(spacing: 10) {
            Image(systemName: "checklist")
                .font(.system(size: 24, weight: .regular))
                .foregroundStyle(.white.opacity(0.45))
            Text("Connect Jot in Settings")
                .font(.system(.headline, design: .rounded))
                .foregroundStyle(.white.opacity(0.8))
            Button {
                DispatchQueue.main.async { SettingsWindowController.shared.showWindow() }
            } label: {
                Text("Open Settings")
                    .font(.system(size: 12, weight: .semibold, design: .rounded))
                    .padding(.horizontal, 12)
                    .padding(.vertical, 5)
                    .background(Capsule().fill(.white.opacity(0.1)))
            }
            .buttonStyle(.plain)
            .foregroundStyle(.white.opacity(0.85))
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

private struct JotRowView: View {
    let task: JotTask
    let shownDone: Bool
    let isEditing: Bool
    @Binding var editText: String
    var editFocused: FocusState<Bool>.Binding
    let onToggle: () -> Void
    let onDelete: () -> Void
    let onStartEdit: () -> Void

    @State private var hovering = false

    var body: some View {
        HStack(spacing: 9) {
            Button(action: onToggle) {
                JotCheck(done: shownDone, hovering: hovering)
            }
            .buttonStyle(.plain)

            if isEditing {
                TextField("", text: $editText)
                    .textFieldStyle(.plain)
                    .foregroundStyle(.white)
                    .focused(editFocused)
                    .onSubmit { editFocused.wrappedValue = false }
            } else {
                Text(task.text)
                    .strikethrough(shownDone, color: .white.opacity(0.4))
                    .foregroundStyle(.white.opacity(shownDone ? 0.36 : 0.92))
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                    .onTapGesture(count: 2, perform: onStartEdit)
                    .help(task.text)
            }

            Button(action: onDelete) {
                Image(systemName: "xmark")
                    .font(.system(size: 9, weight: .bold))
                    .frame(width: 16, height: 16)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .foregroundStyle(.white.opacity(0.45))
            .opacity(hovering && !isEditing ? 1 : 0)
        }
        .font(.system(size: 13, weight: .medium, design: .rounded))
        .frame(height: 24)
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
    }
}

private struct JotCheck: View {
    let done: Bool
    let hovering: Bool

    var body: some View {
        ZStack {
            Circle()
                .strokeBorder(.white.opacity(done ? 0 : (hovering ? 0.6 : 0.32)), lineWidth: 1.3)
            Circle()
                .fill(.white.opacity(0.82))
                .scaleEffect(done ? 1 : 0.2)
                .opacity(done ? 1 : 0)
            Image(systemName: "checkmark")
                .font(.system(size: 7.5, weight: .black))
                .foregroundStyle(.black.opacity(0.85))
                .scaleEffect(done ? 1 : 0.4)
                .opacity(done ? 1 : 0)
        }
        .frame(width: 15, height: 15)
        .padding(4)
        .contentShape(Circle())
        .animation(.spring(response: 0.3, dampingFraction: 0.6), value: done)
    }
}

import SwiftUI
import AppKit

struct ContentView: View {
    @ObservedObject var model: EditorModel
    @ObservedObject private var layout = PanelLayout.shared
    @AppStorage("magicEnabled") private var magicEnabled = true
    @State private var dropTargeted = false
    /// While Magic works the editor is locked: nothing under the mouse reacts (hover, scrubbing).
    @ObservedObject private var magic = MagicState.shared
    private var locked: Bool { magic.stage != nil }
    @Environment(\.openSettings) private var openSettings
    /// A new theme rebuilds the editor's views, so every colour is read again.
    @ObservedObject private var themes = ThemeStore.shared

    private func editor(frame: CGRect, width: CGFloat, chat: Bool) -> some View {
        // Keep the viewer usable on smaller screens. Closing chat restores the previous panel sizes.
        let showInspector = !chat || width >= 940
        let libraryLimit = chat ? min(440, width - (showInspector ? InspectorView.width : 0) - 420) : 440
        return VStack(spacing: 0) {
            HStack(spacing: 0) {
                LibraryView(model: model, media: model.media)
                    .frame(width: min(layout.libraryWidth, libraryLimit))
                    // `--library-width N` (testing): the Media panel that wide.
                    .onAppear {
                        let args = CommandLine.arguments
                        if let k = args.firstIndex(of: "--library-width"), args.count > k + 1, let w = Double(args[k + 1]) {
                            layout.libraryWidth = min(440, max(190, w))
                        }
                    }
                    .background(MagicAnchor(key: "library"))
                Splitter(vertical: true) { x in
                    layout.libraryWidth = min(libraryLimit, max(190, x - frame.minX))
                }
                PreviewView(model: model)
                if showInspector {
                    Hairline(vertical: true)
                    InspectorView(model: model)
                        .frame(width: InspectorView.width)
                        .background(MagicAnchor(key: "inspector"))
                }
            }
            .allowsHitTesting(!locked)
            Splitter(vertical: false) { y in
                layout.timelineHeight = min(max(200, frame.height - 240), max(170, frame.maxY - y))
            }
            TimelinePanel(model: model)
                .frame(height: min(layout.timelineHeight, max(170, frame.height - 240)))
                .allowsHitTesting(!locked)
        }
    }

    var body: some View {
        GeometryReader { geo in
            let frame = geo.frame(in: .global)
            if model.viewerOnly {
                PreviewView(model: model)
            } else {
                let chat = layout.magicOpen && magicEnabled
                let width = chat ? layout.chatWidth(layout.magicWidth, in: frame.width) : 0
                let room = frame.width - (chat ? width + 1 : 0)
                HStack(spacing: 0) {
                    editor(frame: frame, width: room, chat: chat)
                        .frame(width: room)
                    if chat {
                        Splitter(vertical: true) { x in
                            layout.magicWidth = layout.chatWidth(frame.maxX - x, in: frame.width)
                        }
                        MagicPanel(model: model, chat: model.magicChat) { layout.magicOpen = false }
                            .frame(width: width)
                    }
                }
                // A Media item being scrubbed when Magic starts lets the viewer go back.
                .onChange(of: locked) { _, now in if now { model.sourcePreview.clear() } }
                // A hairline under the title bar.
                .overlay(alignment: .top) { Hairline(solid: true) }
            }
        }
        .safeAreaInset(edge: .bottom) {
            if let review = magic.review, review.owner === model {
                MagicReviewBar(review: review, model: model).id(review.id).background(Theme.bg)
            }
        }
        .id(themes.look)
        .background(Theme.bg)
        // Files dropped anywhere the timeline or library doesn't handle them are imported.
        // It lights up the Media panel, where they go, rather than the whole window.
        .onDrop(of: [.fileURL], isTargeted: $dropTargeted) { providers in
            loadURLs(providers) { model.handleOpen($0) }
            return true
        }
        .onChange(of: dropTargeted) { _, on in model.importDropHover = on }
        // Files from other apps are caught here first, so they vanish into Media as they're dropped
        // (the drop above stays as a fallback).
        .overlay { WindowDropCatcher(model: model) }
        .preferredColorScheme(Theme.scheme)
        .sheet(isPresented: $model.showExport) {
            ExportSheet(model: model)
        }
        // "Manage AI Agents" (and `--show-agents`): Settings, on its Magic tab.
        .onChange(of: model.showAgents) { _, show in
            guard show else { return }
            // (`--settings-tab shortcuts|magic|updates`, testing: that tab instead.)
            let args = CommandLine.arguments
            let tab = args.firstIndex(of: "--settings-tab").flatMap { $0 + 1 < args.count ? args[$0 + 1] : nil } ?? "magic"
            UserDefaults.standard.set(tab, forKey: "settingsTab")
            openSettings()
            model.showAgents = false
        }
        .alert("Import", isPresented: Binding(get: { model.importError != nil }, set: { if !$0 { model.importError = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(model.importError ?? "")
        }
        .onAppear {
            KeyCommands.install()
            AppDelegate.shared?.model = model
        }
    }
}

/// The window: the tab in front's editor under a title bar of tabs. A new tab in front builds the
/// editor again for its project; the title bar stays.
struct WindowRoot: View {
    @ObservedObject var workspace: Workspace
    @ObservedObject private var themes = ThemeStore.shared
    @AppStorage("magicEnabled") private var magicEnabled = true
    @State private var width: CGFloat = 1480

    var body: some View {
        let model = workspace.active
        ContentView(model: model)
            .id(ObjectIdentifier(model))
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
            // The title bar in the panel black, not macOS's lighter default.
            .toolbarBackground(Theme.panel, for: .windowToolbar)
            .toolbarBackground(.visible, for: .windowToolbar)
            .toolbar {
                // One item across the title bar from the traffic lights: the tabs, then Magic and Export.
                ToolbarItem(placement: .navigation) {
                    HStack(spacing: 0) {
                        TabStrip(workspace: workspace)
                            .padding(.trailing, 14)
                        ExportProgressPill(queue: model.exports)
                        if magicEnabled {
                            MagicButton()
                                .padding(.trailing, 8)
                        }
                        PillButton(title: "Export", prominent: true) { model.showExport = true }
                            .help("Export (\(ShortcutStore.shared.combos(.export).first?.display ?? "⌘E"))")
                    }
                    .frame(width: max(560, width - 104))
                    .id(themes.look)
                }
                .withoutGlass()
            }
    }
}

/// Bare-key shortcuts (space, V, C, arrows…) that should work anywhere except while typing.
@MainActor
enum KeyCommands {
    private static var installed = false
    /// The editor window, where the bare-key shortcuts work.
    private static weak var editor: NSWindow?

    static func install() {
        guard !installed else { return }
        installed = true
        // Hand the Dock the icon directly rather than relying on its cache of this bundle path.
        if let icon = NSImage(named: "AppIcon") { NSApp.applicationIconImage = icon }
        DispatchQueue.main.async {
            for window in NSApp.windows where window.canBecomeMain {
                window.backgroundColor = Theme.NS.panel
                window.titlebarAppearsTransparent = true
                // The title bar holds the tabs, which have no labels to show: no "Icon and Text" on a right-click.
                if #available(macOS 15.0, *) { window.toolbar?.allowsDisplayModeCustomization = false }
            }
            ThemeStore.shared.apply()
        }
        NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            MainActor.assumeIsolated { handle(event, Workspace.shared.active) ? nil : event }
        }
    }

    private static func handle(_ e: NSEvent, _ model: EditorModel) -> Bool {
        guard let window = NSApp.keyWindow else { return false }
        let keys = ShortcutStore.shared
        // Settings is recording a shortcut: the key is for it.
        if keys.recording != nil { return false }
        // While the magic show runs, keys are handled by the show (any key skips to the end).
        if MagicShow.isRunning { return false }
        // Before the animation starts (or with animations off), Escape still stops a chat request.
        if e.keyCode == 53, window === TimelineCanvas.current?.window, MagicAgent.shared.working,
           MagicState.shared.stage == nil {
            MagicShow.stopAll()
            return true
        }
        let combo = KeyCombo(event: e)
        if let responder = window.firstResponder, responder is NSText {
            // Plain keys that are also menu shortcuts (S, R, K, ⌫…) would be taken by the menu before the
            // text field sees them, so hand them straight to the window to be typed.
            if let combo, keys.isTypedMenuKey(combo) {
                window.sendEvent(e)
                return true
            }
            return false
        }
        // Only the editor window gets these; sheets, panels and Settings keep their keys. It's remembered from
        // the timeline, which the full-screen viewer takes out of the window.
        if let w = TimelineCanvas.current?.window { editor = w }
        guard editor === window, window.attachedSheet == nil, window.sheetParent == nil,
              !(window is NSPanel) else {
            // A plain key that's a menu shortcut (⌫, S, K…) would be taken by the menu and act on the timeline behind:
            // it goes to the window in front instead.
            if let combo, keys.isTypedMenuKey(combo) {
                window.sendEvent(e)
                return true
            }
            return false
        }

        if e.keyCode == 53, e.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty {
            if model.viewerOnly { model.toggleViewerFullScreen(); return true }
            model.selection = []
            model.mediaSelection = []
            model.folderSelection = []
            model.incomingSelection = []
            model.tool = .move
            return true
        }
        guard let combo, let action = keys.action(for: combo) else { return false }
        // A menu item's own ⌘ shortcut goes to the menu, so it flashes; its others (New's ⌘T) are taken here.
        if action.inMenu, combo.command, combo == keys.combos(action).first { return false }
        perform(action, model)
        return true
    }

    static func perform(_ a: ShortcutAction, _ model: EditorModel) {
        switch a {
        case .new: model.newProject()
        case .open: model.openProject()
        case .save: model.save()
        case .saveAs: model.saveAs()
        case .importMedia: model.showImportPanel()
        case .export: model.showExport = true
        case .closeTab: Workspace.shared.closeActive()
        case .previousTab: Workspace.shared.selectPrevious()
        case .nextTab: Workspace.shared.selectNext()
        case .undo: model.undo()
        case .redo: model.redo()
        case .playPause: model.togglePlay()
        case .stepBack: model.step(frames: -1)
        case .stepForward: model.step(frames: 1)
        case .previousEdit: model.jumpToEdit(forward: false)
        case .nextEdit: model.jumpToEdit(forward: true)
        case .goToStart: model.seek(to: 0)
        case .goToEnd: model.seek(to: model.project.duration)
        case .loop: model.loop.toggle()
        case .fullScreenViewer: model.toggleViewerFullScreen()
        case .selectTool: model.tool = .move
        case .cutTool: model.tool = .cut
        case .split: model.splitAtPlayhead()
        case .addDissolve: model.addTransitionAtPlayhead()
        case .detachAudio: model.detachAudio()
        case .duplicate: model.duplicateSelection()
        case .freezeFrame: model.freezeFrame()
        case .reverse: model.reverseSelection()
        case .copyProperties: model.copyProperties()
        case .pasteProperties: model.pasteProperties()
        case .copyGrade: model.copyGrade()
        case .pasteGrade: model.pasteGrade()
        case .delete: model.deleteSelected()
        case .rippleDelete: model.deleteSelected(ripple: true)
        case .rippleTrimStart: model.rippleTrim(head: true)
        case .rippleTrimEnd: model.rippleTrim(head: false)
        case .revealInMedia: model.revealInMedia()
        case .addText: model.addAtPlayhead(.text)
        case .addMarker: model.addMarker()
        case .setIn: model.setInPoint()
        case .setOut: model.setOutPoint()
        case .clearInOut: model.clearRange()
        case .zoomIn: model.zoom(by: 1.4)
        case .zoomOut: model.zoom(by: 1 / 1.4)
        case .zoomToFit: model.zoomToFit()
        case .snapping: model.snapping.toggle()
        case .sticky: model.sticky.toggle()
        case .skimming: model.skimming.toggle()
        case .audioScrubbing: model.audioScrub.toggle()
        }
    }
}

extension ToolbarContent {
    /// Opts a toolbar item out of the system's shared glass background where that exists.
    @ToolbarContentBuilder
    func withoutGlass() -> some ToolbarContent {
        if #available(macOS 26.0, *) {
            sharedBackgroundVisibility(.hidden)
        } else {
            self
        }
    }
}


/// Toggles the docked conversation. While Magic works, a click stops it.
struct MagicButton: View {
    @ObservedObject private var layout = PanelLayout.shared
    @ObservedObject var state = MagicState.shared
    @ObservedObject var ai = MagicAgent.shared
    @ObservedObject var connections = AgentConnect.shared
    @State private var hovering = false

    /// What Magic is doing, shown beside the button ("Looking at kareoke", "Analyzing 3 of 5", "Editing");
    /// the button itself names who is working.
    private var status: String? {
        if ai.running {
            if let stage = state.stage {
                // What it's doing right now, while the thinking show runs; the swarm says "Editing".
                if stage != "Editing", let doing = state.activity { return Self.sentence(doing) }
                return stage
            }
            guard let s = ai.status else { return nil }
            if let name = ai.agent?.name, s.hasPrefix("\(name) is ") { return Self.sentence(String(s.dropFirst(name.count + 4))) }
            return s
        }
        return ai.ready ?? state.status ?? state.stage
    }
    private static func sentence(_ s: String) -> String { s.prefix(1).uppercased() + s.dropFirst() }
    private static func clipped(_ s: String) -> String { s.count > 40 ? String(s.prefix(39)) + "…" : s }
    /// Who's working, in the button: Claude or ChatGPT, or Local for Editroom's own cut.
    private var worker: String? {
        if state.review != nil { return "Magic" }
        if ai.running { return ai.agent?.name }
        return state.busy || state.stage != nil ? "Local" : nil
    }
    /// While Magic works, hovering offers Stop in the same space.
    private var offerStop: Bool { working && hovering }
    /// Anything Magic is doing that Stop (or esc) can stop: an AI working, Local reading or studying, the
    /// thinking show, or the swarm.
    private var working: Bool { ai.working }

    /// One of the button's faces.
    private func face(_ text: String, spinning: Bool = false, icon: String = "wand.and.sparkles") -> some View {
        HStack(spacing: 5) {
            if spinning {
                ProgressView().controlSize(.small).scaleEffect(0.55).frame(width: 12, height: 12)
            } else {
                Image(systemName: icon)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(Theme.text)
            }
            Text(text)
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(Theme.text)
        }
    }

    var body: some View {
        HStack(spacing: 8) {
            // Right-aligned, so it grows to the left, away from the button.
            // Kept at its own size (long ones cut short by hand): in the toolbar, anything that can
            // shrink is shrunk, and the button must never be.
            Text(Self.clipped(status ?? ""))
                .font(.system(size: 11.5))
                .foregroundStyle(Theme.text.opacity(0.6))
                .monospacedDigit()
                .lineLimit(1)
                .fixedSize()
                .id(status ?? "")
                .transition(.opacity)
                .animation(.easeOut(duration: 0.2), value: status)
                .allowsHitTesting(false)
            button.fixedSize().layoutPriority(1)
        }
        .fixedSize()
    }

    private var button: some View {
        Button {
            if working { MagicShow.stopAll() }
            else {
                connections.refresh()
                layout.magicOpen.toggle()
            }
        } label: {
            ZStack {
                // Sized for who's working (or Magic), with room for Stop: it changes size only when a run
                // starts or ends, never during one.
                face(worker ?? "Magic", spinning: worker != nil).hidden()
                face("Stop", icon: "stop.fill").hidden()
                Group {
                    if let worker {
                        face(worker, spinning: true)
                    } else {
                        // Finished while away: sparkles until they're back.
                        face("Magic", icon: ai.ready != nil ? "sparkles" : "wand.and.sparkles")
                    }
                }
                .opacity(offerStop ? 0 : 1)
                HStack(spacing: 5) {
                    Image(systemName: "stop.fill")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(Theme.accent)
                    Text("Stop")
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(Theme.text)
                }
                .opacity(offerStop ? 1 : 0)
            }
            .padding(.horizontal, 11)
            .frame(height: 26)
            .fixedSize()
            .background(Capsule().fill(Theme.ink.opacity(hovering || layout.magicOpen ? 0.16 : 0.08)))
            .overlay(Capsule().strokeBorder(Theme.ink.opacity(0.05)))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .background(MagicAnchor(key: "magicButton"))
        .disabled(!working && MagicShow.isRunning)
        .onHover { hovering = $0 }
        .animation(.easeOut(duration: 0.12), value: hovering)
        // Which AIs are connected can change in AI Agents or in the apps themselves.
        .onAppear { connections.refresh() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            connections.refresh()
        }
        .help(working ? "Stop Magic (esc)" : layout.magicOpen ? "Hide Magic chat" : "Show Magic chat")
    }
}

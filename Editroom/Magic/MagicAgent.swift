import AppKit
import Foundation

/// Magic with an AI: Claude (through Claude Code) or ChatGPT (through Codex, which the ChatGPT app
/// ships) works out the edit in the background on a hidden draft of the project, using Editroom's
/// agent tools and the person's own Claude or ChatGPT plan. Nothing moves while it thinks; when it's
/// done, the Magic swarm plays its edits onto the timeline as one undo step.
@MainActor
final class MagicAgent: ObservableObject {
    static let shared = MagicAgent()

    enum Kind: String, CaseIterable, Identifiable {
        case claude, chatgpt, gemini
        var id: String { rawValue }
        var name: String {
            switch self {
            case .claude: "Claude"
            case .chatgpt: "ChatGPT"
            case .gemini: "Antigravity"
            }
        }
        /// The app Magic runs it through.
        @MainActor var app: AgentApp {
            switch self {
            case .claude: AgentConnect.appURL(AgentConnect.claudeBundleID) != nil ? .claude : .claudeCode
            case .chatgpt: .chatgpt
            case .gemini: .antigravity
            }
        }
        /// The program Magic runs: Claude Code, Codex, or the Antigravity CLI.
        @MainActor var cli: URL? {
            switch self {
            case .claude: AgentConnect.shared.claudeCLI
            case .chatgpt: AgentConnect.shared.codexCLI
            case .gemini: AgentConnect.shared.antigravityCLI
            }
        }
        var tab: Tab {
            switch self {
            case .claude: .claude
            case .chatgpt: .chatgpt
            case .gemini: .gemini
            }
        }
    }

    /// The Magic panel's tabs: an AI, or the built-in cut on this Mac.
    enum Tab: String, CaseIterable, Identifiable {
        case claude, chatgpt, gemini, local
        var id: String { rawValue }
        var kind: Kind? { Kind(rawValue: rawValue) }
        var name: String { kind?.name ?? "Local" }
    }

    /// What an AI said when it finished, shown in the Magic panel.
    struct Note: Identifiable {
        let id = UUID()
        /// Who made the edit: Claude or ChatGPT, or nil for Local.
        let agent: Kind?
        let text: String
        /// It changed the timeline (so there's something to undo).
        let changed: Bool
        /// "Opus 5.5 · Low · 54s"
        var detail = ""
    }

    @Published private(set) var running = false
    @Published private(set) var agent: Kind?
    /// What the AI is doing, for the Magic button.
    @Published private(set) var status: String?
    var working: Bool {
        running || MagicState.shared.busy || MagicState.shared.stage != nil
    }
    /// Finished while the person was in another app: shown on the button until they come back.
    @Published private(set) var ready: String?
    /// The panel's tab, remembered.
    @Published var tab: Tab = Tab(rawValue: UserDefaults.standard.string(forKey: "magicTab") ?? "") ?? .claude {
        didSet { UserDefaults.standard.set(tab.rawValue, forKey: "magicTab") }
    }
    /// The tabs the Magic popover shows (Settings › Magic), in their usual order, at least one. Until they're
    /// chosen, the AIs on this Mac and Local.
    var shownTabs: [Tab] {
        get {
            if let saved = UserDefaults.standard.stringArray(forKey: "magicTabsShown") {
                let tabs = Tab.allCases.filter { saved.contains($0.rawValue) }
                if !tabs.isEmpty { return tabs }
            }
            return Tab.allCases.filter { $0.kind.map(installed) ?? true }
        }
        set {
            objectWillChange.send()
            UserDefaults.standard.set(newValue.map(\.rawValue), forKey: "magicTabsShown")
            if !newValue.contains(tab), let first = newValue.first { tab = first }
        }
    }

    /// The model and effort of the run in progress, for its note.
    private var runDetail = ""
    private var lastSeconds = 0.0

    private var process: Process?
    private var stopped = false
    private var pending = Data()
    private var errorText = Data()
    private var draft: MCPDraft?
    private weak var model: EditorModel?
    private var started = Date()
    /// The request being worked on, so it can be asked again after signing back in.
    private var lastRun: (request: String, kind: Kind, pointers: MagicPointers)?
    /// From the AI's output: its last words, and whether it said it failed.
    private var lastMessage = ""
    private var failure: String?
    private var startedServer = false

    /// The AIs on this Mac that Magic can use.
    /// Only the AIs connected in AI Agents (and only while AI Agents is on): Claude through the Claude
    /// app or Claude Code, ChatGPT through Codex.
    var available: [Kind] { Kind.allCases.filter { connected($0) && runnable($0) } }

    /// Connected in AI Agents (or from the Magic panel), with AI Agents on.
    func connected(_ kind: Kind) -> Bool {
        let c = AgentConnect.shared
        guard MCPServer.shared.enabled else { return false }
        switch kind {
        case .claude: return c.states[.claude] == .connected || c.states[.claudeCode] == .connected
        case .chatgpt: return c.states[.chatgpt] == .connected
        case .gemini: return c.states[.antigravity] == .connected
        }
    }

    /// The program Magic runs is on this Mac: Claude Code, the Codex that comes with ChatGPT, or the Antigravity CLI.
    func runnable(_ kind: Kind) -> Bool { kind.cli != nil }

    /// The app (or its program) is on this Mac at all.
    func installed(_ kind: Kind) -> Bool {
        switch kind {
        case .claude: return AgentConnect.appURL(AgentConnect.claudeBundleID) != nil || AgentConnect.shared.claudeCLI != nil
        case .chatgpt: return AgentConnect.chatgptBundleIDs.contains { AgentConnect.appURL($0) != nil } || AgentConnect.shared.codexCLI != nil
        case .gemini: return AgentConnect.appURL(AgentConnect.antigravityBundleID) != nil || AgentConnect.shared.antigravityCLI != nil
        }
    }

    // MARK: Model and effort

    struct ModelOption: Identifiable, Hashable, Codable {
        /// What the program is given.
        let id: String
        let name: String
        var blurb = ""
        let efforts: [String]
        var defaultEffort = "medium"
    }

    private static let antigravityModelsCacheKey = "magicAntigravityModelsCache"
    private static let effortOrder = ["none", "low", "medium", "high", "xhigh", "max"]

    /// Cached models from `agy models`, refreshed in the background so opening Magic never blocks.
    @Published private var antigravityModels: [ModelOption] = {
        guard let data = UserDefaults.standard.data(forKey: MagicAgent.antigravityModelsCacheKey),
              let saved = try? JSONDecoder().decode([ModelOption].self, from: data) else { return [] }
        return saved
    }()
    private var modelRefresh: Task<Void, Never>?
    private var lastAntigravityRefresh: Date?

    private init() {}

    static func effortName(_ e: String) -> String {
        switch e {
        case "xhigh": "Extra high"
        default: e.prefix(1).uppercased() + e.dropFirst()
        }
    }

    /// Refreshes dynamically discovered CLI model lists (currently Antigravity's `agy models`) in the background.
    func refreshModels(force: Bool = false) async {
        guard connected(.gemini), let cli = AgentConnect.shared.antigravityCLI else { return }
        if let pending = modelRefresh {
            await pending.value
            if !force { return }
        }
        if !force, let last = lastAntigravityRefresh, Date().timeIntervalSince(last) < 300 { return }
        let env = Self.environment
        let refresh = Task {
            defer { modelRefresh = nil }
            let output: String? = await Task.detached {
                let p = Process()
                p.executableURL = cli
                p.arguments = ["models"]
                p.environment = env
                let out = Pipe()
                p.standardOutput = out
                p.standardError = FileHandle.nullDevice
                do { try p.run() } catch { return nil }
                DispatchQueue.global().asyncAfter(deadline: .now() + 15) {
                    if p.isRunning { p.terminate() }
                }
                let data = out.fileHandleForReading.readDataToEndOfFile()
                p.waitUntilExit()
                guard p.terminationStatus == 0 else { return nil }
                return String(data: data, encoding: .utf8)
            }.value
            guard let output else { return }
            let parsed = Self.parseAntigravityModels(output)
            guard !parsed.isEmpty else { return }
            lastAntigravityRefresh = Date()
            if antigravityModels != parsed {
                antigravityModels = parsed
                if let data = try? JSONEncoder().encode(parsed) {
                    UserDefaults.standard.set(data, forKey: Self.antigravityModelsCacheKey)
                }
            }
        }
        modelRefresh = refresh
        await refresh.value
    }

    /// Parses Codex's `~/.codex/models_cache.json` into visible Magic model options, ordered by priority.
    /// A valid cache with no visible models is distinct from an unreadable cache.
    static func parseCodexModels(from data: Data) -> [ModelOption]? {
        guard let models = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["models"] as? [[String: Any]] else {
            return nil
        }
        var items: [(priority: Int, index: Int, option: ModelOption)] = []
        var seen = Set<String>()
        for (index, m) in models.enumerated() {
            guard m["visibility"] as? String == "list",
                  let slug = m["slug"] as? String, !slug.isEmpty, seen.insert(slug).inserted else { continue }
            let rawName = (m["display_name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let name = rawName.isEmpty ? slug : rawName
            let blurb = m["description"] as? String ?? ""
            // Not "ultra" (it hands parts of the job to more agents, which costs much more) or "persistent" (a
            // long-running mode, not how hard it thinks).
            let rawEfforts = (m["supported_reasoning_levels"] as? [[String: Any]])?
                .compactMap { $0["effort"] as? String }
                .filter { $0 != "ultra" && $0 != "persistent" }
            let efforts = rawEfforts ?? ["low", "medium", "high", "xhigh"]
            let wantedDefault = m["default_reasoning_level"] as? String ?? "medium"
            let defaultEffort = efforts.contains(wantedDefault) ? wantedDefault
                : (efforts.contains("medium") ? "medium" : (efforts.first ?? ""))
            let priority = m["priority"] as? Int ?? Int.max
            items.append((priority, index, ModelOption(id: slug, name: name, blurb: blurb, efforts: efforts, defaultEffort: defaultEffort)))
        }
        return items.sorted { ($0.priority, $0.index) < ($1.priority, $1.index) }.map(\.option)
    }

    /// Parses `agy models` output (`slug\tDisplay Name (Effort)` or column-padded lines) into grouped model options.
    static func parseAntigravityModels(_ output: String) -> [ModelOption] {
        struct Group {
            let id: String
            let name: String
            var efforts: [String]
        }
        var order: [String] = []
        var groups: [String: Group] = [:]

        for rawLine in output.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !line.isEmpty else { continue }
            let slug: String
            let rawName: String
            if let tab = line.firstIndex(of: "\t") {
                slug = String(line[..<tab]).trimmingCharacters(in: .whitespaces)
                rawName = String(line[line.index(after: tab)...]).trimmingCharacters(in: .whitespaces)
            } else if let gap = line.range(of: "  +", options: .regularExpression) {
                slug = String(line[..<gap.lowerBound]).trimmingCharacters(in: .whitespaces)
                rawName = String(line[gap.upperBound...]).trimmingCharacters(in: .whitespaces)
            } else {
                continue
            }
            guard !slug.isEmpty, !slug.contains(" "), !rawName.isEmpty else { continue }

            var matchedEffort: String?
            var baseID = slug
            for effort in Self.effortOrder {
                let suffix = "-\(effort)"
                if slug.hasSuffix(suffix), slug.count > suffix.count {
                    matchedEffort = effort
                    baseID = String(slug.dropLast(suffix.count))
                    break
                }
            }

            if let effort = matchedEffort {
                let baseName = stripEffortSuffix(from: rawName, effort: effort)
                if var existing = groups[baseID] {
                    if !existing.efforts.contains(effort) { existing.efforts.append(effort) }
                    groups[baseID] = existing
                } else {
                    order.append(baseID)
                    groups[baseID] = Group(id: baseID, name: baseName, efforts: [effort])
                }
            } else if groups[slug] == nil {
                order.append(slug)
                groups[slug] = Group(id: slug, name: rawName, efforts: [])
            }
        }

        return order.compactMap { key in
            guard let g = groups[key] else { return nil }
            let sortedEfforts = g.efforts.sorted {
                (Self.effortOrder.firstIndex(of: $0) ?? Int.max) < (Self.effortOrder.firstIndex(of: $1) ?? Int.max)
            }
            let defaultEffort = sortedEfforts.contains("medium") ? "medium"
                : (sortedEfforts.contains("high") ? "high" : (sortedEfforts.first ?? ""))
            return ModelOption(id: g.id, name: g.name, efforts: sortedEfforts, defaultEffort: defaultEffort)
        }
    }

    private static func stripEffortSuffix(from name: String, effort: String) -> String {
        guard name.hasSuffix(")"), let open = name.lastIndex(of: "(") else { return name }
        let inside = name[name.index(after: open)..<name.index(before: name.endIndex)]
            .trimmingCharacters(in: .whitespaces).lowercased()
        let matches = inside == effort || inside == effortName(effort).lowercased()
        guard matches else { return name }
        let stripped = name[..<open].trimmingCharacters(in: .whitespaces)
        return stripped.isEmpty ? name : stripped
    }

    /// The models each AI offers. ChatGPT's come from Codex's cache on this Mac; Antigravity's from `agy models`.
    func models(for kind: Kind) -> [ModelOption] {
        switch kind {
        case .claude:
            let efforts = ["low", "medium", "high", "xhigh", "max"]
            return [
                ("claude-opus-5-5", "Opus 5.5", "Best edits"), ("claude-sonnet-5-5", "Sonnet 5.5", "Fast"),
                ("claude-haiku-5-5", "Haiku 5.5", "Fastest"), ("claude-fable-5-2", "Fable 5.2", "Most capable"),
            ].map { ModelOption(id: $0.0, name: $0.1, blurb: $0.2, efforts: efforts) }
        case .chatgpt:
            let file = AgentConnect.shared.codexHome.appendingPathComponent("models_cache.json")
            if let data = try? Data(contentsOf: file), let discovered = Self.parseCodexModels(from: data) {
                // With no visible options let Codex choose, omitting both model and effort flags.
                return discovered.isEmpty ? [ModelOption(id: "", name: "Default", efforts: [], defaultEffort: "")] : discovered
            }
            // Fallback when Codex hasn't written its cache yet.
            return [("gpt-6.2-sol", "GPT-6.2-Sol"), ("gpt-6.3-astra", "GPT-6.3-Astra"),
                    ("gpt-6.1-terra", "GPT-6.1-Terra"), ("gpt-6-luna", "GPT-6-Luna")]
                .map { ModelOption(id: $0.0, name: $0.1, efforts: ["low", "medium", "high", "xhigh"]) }
        case .gemini:
            if !antigravityModels.isEmpty { return antigravityModels }
            // Fallback until `agy models` finishes loading.
            return [("gemini-4-neon", "Gemini 4 Neon", ["low", "medium", "high", "xhigh"]),
                    ("gemini-4-hydrogen", "Gemini 4 Hydrogen", ["low", "medium", "high", "xhigh"]),
                    ("gemini-4-carbon", "Gemini 4 Carbon", ["low", "medium", "high"])]
                .map { ModelOption(id: $0.0, name: $0.1, efforts: $0.2) }
        }
    }

    /// The chosen model: the one picked last time if it's still offered, or the first.
    func model(for kind: Kind) -> String {
        let options = models(for: kind)
        let saved = UserDefaults.standard.string(forKey: "magicModel.\(kind.rawValue)") ?? ""
        return options.contains { $0.id == saved } ? saved : options.first?.id ?? ""
    }

    func effort(for kind: Kind) -> String {
        let id = model(for: kind)
        let option = models(for: kind).first { $0.id == id }
        let saved = UserDefaults.standard.string(forKey: "magicEffort.\(kind.rawValue)") ?? ""
        if let option, option.efforts.contains(saved) { return saved }
        return option?.defaultEffort ?? ""
    }

    func modelName(for kind: Kind) -> String {
        let id = model(for: kind)
        return models(for: kind).first { $0.id == id }?.name ?? (id.isEmpty ? "Default" : id)
    }

    func setModel(_ id: String, effort: String, for kind: Kind) {
        objectWillChange.send()
        UserDefaults.standard.set(id, forKey: "magicModel.\(kind.rawValue)")
        UserDefaults.standard.set(effort, forKey: "magicEffort.\(kind.rawValue)")
    }

    /// "Opus 5.5 · Low"
    func modelLabel(for kind: Kind) -> String {
        let e = effort(for: kind)
        return e.isEmpty ? modelName(for: kind) : "\(modelName(for: kind)) · \(Self.effortName(e))"
    }

    /// The AI the panel's tab is on, if it's ready to use.
    var choice: Kind? { tab.kind.flatMap { available.contains($0) ? $0 : nil } }

    // MARK: The brief

    static func brief(request: String, project p: Project, pointers: MagicPointers? = nil, context: String = "") -> String {
        let ask = request.trimmingCharacters(in: .whitespacesAndNewlines)
        let onTimeline = p.clips.filter { $0.kind != .audio }
        let hasEdit = !onTimeline.isEmpty
        var lines: [String] = []
        lines.append("""
        You're the editor in Editroom, the video editor open on this Mac. Use only the editroom tools, and don't stop \
        to ask anything: nobody can answer until you've finished. If what they wrote isn't about the video (a \
        question, a chat), just answer it in a sentence or two: don't look at the media or change anything.
        """)
        if !context.isEmpty, !ask.isEmpty {
            lines.append("""
            Earlier conversation for reference only. Do not repeat earlier requests. The current timeline is authoritative.
            \(context)
            """)
        }
        if ask.isEmpty {
            lines.append(hasEdit
                ? "They didn't ask for anything in particular: make the edit on the timeline better, the way a skilled editor would."
                : "They didn't ask for anything in particular: make the best short video you can from the library, the way a skilled editor would cut it to share.")
        } else {
            lines.append("Current request: \"\(ask)\"")
            lines.append("Answer questions without editing unless the person asks for a change. The editing instructions below apply only to requests for changes.")
        }
        if let pointers, let said = pointing(pointers, request: ask, project: p) { lines.append(said) }
        if hasEdit {
            lines.append(String(format: """
            The timeline already has an edit (%d clips, about %.0f seconds). Work on that edit: change it to do what they \
            asked, and keep what already works. Don't delete it and start again unless they asked for something new.
            """, onTimeline.count, p.duration))
        } else {
            lines.append("The timeline is empty: build the video from the library.")
        }
        lines.append("""
        Use what's in the library (list_media) and Editroom's own titles, transitions, colour and sound levels. \
        The one thing you can add is music or sound you find online, with download_media (see below). If what \
        they asked for needs something else the library doesn't have (a logo, more footage), do the best you can \
        without it, and say what was missing at the end.

        Finding music or sound: only when they ask for it, or the edit clearly needs music and the library has \
        none. Search the web for tracks that are royalty-free and need no attribution (for example CC0, or a \
        site licence that says no credit is required), and read the licence to make sure. Choose one that suits \
        the footage's mood and pace. Then download_media the direct link to the audio file (not the web page), \
        with the page you found it on and what the licence says, and use it like any other music. Never take \
        music from a place that doesn't clearly allow it. At the end, name the track, where it's from and its \
        licence.

        Your edits go into a draft that the person sees all at once, played onto their timeline, when you finish. \
        So take the time to get it right; if a step goes wrong, history undoes it.

        How to work:
        1. get_project and list_media.
        2. list_media says what each clip "shows" (seen on this Mac): a quick guide to find shots by what's in \
        them, and search_media finds shots by what they show or what's said in them, with times. Look at the footage with look_at_media to see what's in each shot, then save what you saw with note_media. A clip whose list_media "notes" already say what's in it needn't be looked at again unless you need an exact frame. If people talk in it (list_media \
        says "speech"), get_transcript gives what's said with times: cut pauses, retakes and filler between \
        sentences, keep sentences whole, and put other shots over the talking where it helps. For captions or subtitles, use \
        set_captions, never add_title: it captions what's said, timed to the speech, and keeps up with every later edit; its \
        edit option fixes a misheard word or takes a caption out. analyze_media finds a clip's best \
        moments, or a song's tempo and bar starts.
        3. Choose. Leave out shots that are blurry, dark, shaky, accidental, near-duplicates of a better one, or \
        screenshots. Find an order that tells something: an opening that sets the scene, a build, the best moments, \
        and a shot that feels like an ending. Prefer moments where something happens, faces and expressions, and \
        variety of framing.
        4. Cut. Shots on V1 back to back with no gaps, using source_start and duration (or trim_clip) to keep just \
        the best part of each. With music: the song on A1 from 0, cut on bar starts or beats, shorter shots where \
        the music is busy and longer where it's calm, end on a bar start, and turn the clips' own sound down to \
        about -20 dB unless someone is talking and it matters. Without music: keep the clips' sound and cut where \
        the action or sound makes a natural break. If most of the footage is vertical and the timeline is empty, \
        set_sequence to 1080 by 1920 first.
        5. To make an edit shorter or keep people watching: open on the strongest moment, cut the slow starts and \
        ends of shots, drop weak or repeated shots, and close every gap (delete_clips with ripple, or move clips).
        6. Speed: set_speed speeds a clip up (4 to 20 times for a timelapse) or slows it down. Turn a sped-up \
        clip's own sound right down (set_audio gain_db -60) unless they asked to keep it. set_speed_ramp eases \
        the speed within a clip: a slow-motion moment on the best part of an action (look at the frames to find \
        it), fast-normal-fast on travel shots, or ramping up into a cut and down out of it on the next shot. \
        Use ramps when asked, or sparingly where they make the moment. set_transform's zoom pushes in on a \
        moment or follows the action in a screen recording (focus_x and focus_y say where to look): use it \
        when asked, or sparingly. For a long video like a \
        vlog, keep what people say whole, and use short titles to mark each part.
        7. Finish. Colour only when they asked for it, or when the footage clearly needs it (look at the frames): \
        shots from different cameras or light that don't match, or shots too dark or washed out. Then one look \
        from list_looks, or small set_grade fixes, on every shot so it feels like one film. Otherwise leave colour \
        as it is, and on an existing edit don't change colour unless they asked. set_transform reframes a shot \
        (to keep a subject in a vertical frame); set_title_style sets a title's font, size, colour and place, or several titles' at once. \
        Markers (set_marker), the in/out range, freeze frames, reversing, detaching sound, track switches and \
        solids only when they ask for them. Titles and text only when \
        they asked for them, or the kind of video needs them (a vlog's parts); most videos don't. Fade music out over the last 2 seconds. A dissolve or dip to black only where it helps, never on \
        every cut.
        8. Check a few moments with get_frame and fix what's wrong.

        When you're done, write one or two short sentences for the person: what you made or changed, and anything \
        you couldn't do and why. Plain words, no lists, no ids.
        """)
        return lines.joined(separator: "\n\n")
    }

    /// Where they were pointing when they asked (the playhead, the selection, the in/out range), and what
    /// each @ in the request means. Used only when their words point at it.
    static func pointing(_ ptr: MagicPointers, request: String, project p: Project) -> String? {
        let labels = MagicMention.clipLabels(p)
        let marks = MagicMention.markerLabels(p)
        let folders = MagicMention.folderLabels(p)
        let mentions = MagicMention.find(in: request, media: p.assets, clips: labels, markers: marks, folders: folders)
        guard !p.clips.isEmpty || !mentions.isEmpty else { return nil }
        func t(_ s: Double) -> String {
            let exact = abs(s - (s * 100).rounded() / 100) > 1e-6
            return String(format: exact ? "%.6fs" : "%.2fs", s)
        }
        func track(_ c: Clip) -> String {
            if let i = p.videoTracks.firstIndex(where: { $0.id == c.trackID }) { return "V\(i + 1)" }
            return "A\((p.audioTracks.firstIndex { $0.id == c.trackID } ?? 0) + 1)"
        }
        func clip(_ c: Clip) -> String { "\"\(p.name(of: c))\" on \(track(c)) \(t(c.start))-\(t(c.end)) (id \(c.id.uuidString))" }
        var where_: [String] = []
        if !p.clips.isEmpty {
            let under = p.clips.filter { $0.start <= ptr.playhead + 1e-6 && ptr.playhead < $0.end - 1e-6 && $0.kind != .audio }
                .sorted { p.trackOrder($0.trackID) < p.trackOrder($1.trackID) }
            where_.append("- Playhead: \(t(ptr.playhead))" + (under.isEmpty ? "" : ", over " + under.map(clip).joined(separator: "; ")))
            let sel = ptr.selected.compactMap { id in p.clips.first { $0.id == id } }
            where_.append("- Selected: " + (sel.isEmpty ? "nothing" : "\(sel.count) clip\(sel.count == 1 ? "" : "s"): " + sel.map(clip).joined(separator: "; ")))
            where_.append("- In/out range: " + (ptr.range.map { "\(t($0.start)) to \(t($0.end))" } ?? "none"))
        }
        var meant: [String] = []
        for m in Set(mentions.map(\.mention)) {
            switch m {
            case .playhead: meant.append("@playhead means the playhead above.")
            case .selected: meant.append(ptr.selected.isEmpty ? "@selected: nothing was selected, so do the best you can from the rest of what they said."
                                                               : "@selected means exactly the selected clips above, no others.")
            case .range: meant.append(ptr.range == nil ? "@in-out: no in/out range was set, so do the best you can from the rest of what they said."
                                                        : "@in-out means the in/out range above.")
            case .media(let id):
                if let a = p.assets.first(where: { $0.id == id }) { meant.append("@\(a.name) means the library file \(a.name) (asset_id \(a.id.uuidString)).") }
            case .clip(let id):
                if let c = p.clips.first(where: { $0.id == id }), let l = labels.first(where: { $0.id == id }) {
                    meant.append("@clip:\(l.name) means exactly one clip on the timeline: \(clip(c)).")
                }
            case .marker(let id):
                if let l = marks.first(where: { $0.id == id }) {
                    meant.append("@\(l.name) (or @marker:\(l.name)) means the marker \"\(l.name)\" at \(t(l.time)) on the timeline.")
                }
            case .folder(let path, let only):
                if let f = folders.first(where: { $0.path == path }), only || MagicMention.onlyDirect(request), !f.direct.isEmpty {
                    // They asked for just what's directly in it: said outright, so "all" can't be read as the sub-folders too.
                    let files = f.direct.compactMap { id in p.assets.first { $0.id == id } }
                    let skipped = f.files.count - files.count
                    meant.append("@folder:\(f.name)\(only ? ":only" : "") means ONLY the \(files.count) library file\(files.count == 1 ? "" : "s") directly in the Media folder \"\(f.label)\": "
                        + files.prefix(60).map { "\($0.name) (asset_id \($0.id.uuidString))" }.joined(separator: ", ")
                        + (files.count > 60 ? ", and \(files.count - 60) more (list_media gives each file's folder)" : "")
                        + ". \(only ? "That leaves out" : "They asked to leave out") the folders inside it, so don't use any of the \(skipped) file\(skipped == 1 ? "" : "s") in its sub-folders. "
                        + "\"All\" in their request means all of these files: every one goes in the edit, even if only briefly.")
                } else if let f = folders.first(where: { $0.path == path }) {
                    // Its files by where they are: directly in it, then each folder inside it, so "only this folder"
                    // or "skip the B-roll folder" can be done.
                    let tree = MediaTree(p)
                    let files = f.files.compactMap { id in p.assets.first { $0.id == id } }
                    var groups: [(String, [MediaAsset])] = []
                    for a in files {
                        let at = tree.folder(of: a) ?? f.path
                        let name = at == f.path ? "Directly in \"\(f.label)\"" : "In \"\(tree.label(at))\""
                        if let i = groups.firstIndex(where: { $0.0 == name }) { groups[i].1.append(a) } else { groups.append((name, [a])) }
                    }
                    var left = 60
                    let listed = groups.map { name, list in
                        let shown = list.prefix(max(0, left))
                        left -= shown.count
                        let more = list.count > shown.count ? (shown.isEmpty ? "" : ", ") + "and \(list.count - shown.count) more" : ""
                        return name + ": " + shown.map { "\($0.name) (asset_id \($0.id.uuidString))" }.joined(separator: ", ") + more + "."
                    }.joined(separator: " ")
                    let note = files.count > 60 ? " (list_media gives each file's folder)" : ""
                    meant.append("@folder:\(f.name) means the \(files.count) library file\(files.count == 1 ? "" : "s") in the Media folder \"\(f.label)\" and the folders inside it\(note). \(listed) Use all of them unless they ask otherwise: for example only the files directly in the folder (not the folders inside it), or leaving a folder out. If they ask for all of them, every one of those files goes in the edit, even if only briefly.")
                }
            }
        }
        var out = ""
        if !where_.isEmpty {
            out = "Where they were in the editor when they asked:\n" + where_.joined(separator: "\n") + "\n"
        }
        if !meant.isEmpty {
            out += "They pointed with @: " + meant.sorted().joined(separator: " ") + " Act on exactly what they pointed at.\n"
        }
        // Times they typed, in timeline seconds, with what's there (the viewer's timecode ends in frames).
        var timed: [String] = []
        let request = MagicMention.markersAsTimes(request, project: p)
        let span = MagicTimes.span(in: request, fps: p.fps)
        if let span {
            let over = p.clips.filter { $0.kind != .audio && $0.start < span.end - 1e-6 && $0.end > span.start + 1e-6 }
                .sorted { ($0.start, p.trackOrder($0.trackID)) < ($1.start, p.trackOrder($1.trackID)) }
            timed.append("\"\(span.text)\" is \(t(span.start)) to \(t(span.end)) on the timeline" + (over.isEmpty ? "" : ", over " + over.map(clip).joined(separator: "; ")) + ".")
        }
        for typed in MagicTimes.times(in: request, fps: p.fps) where !typed.unitOnly {
            if let span, span.text.contains(typed.text) { continue }
            let under = p.clips.filter { $0.kind != .audio && $0.start <= typed.seconds + 1e-6 && typed.seconds < $0.end - 1e-6 }
                .sorted { p.trackOrder($0.trackID) < p.trackOrder($1.trackID) }
            timed.append("\"\(typed.text)\" is \(t(typed.seconds)) (if it's a place on the timeline" + (under.isEmpty ? "" : ", over " + under.map(clip).joined(separator: "; ")) + "; it may be a length instead).")
        }
        if !timed.isEmpty {
            out += "Times in their request: " + timed.joined(separator: " ") + "\n"
        }
        if !where_.isEmpty {
            out += """
            Use the playhead, selection and range only when their words point at them ("here", "this clip", \
            "these", "this spot", "from here on", or an @). Otherwise the request is about the whole edit, \
            whatever happens to be selected.
            """
        }
        return out.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: Running

    func start(request: String, with kind: Kind, model: EditorModel) {
        start(request: request, with: kind, model: model, pointers: nil)
    }

    private func start(request: String, with kind: Kind, model: EditorModel, pointers given: MagicPointers?) {
        guard !running, !MagicShow.isRunning else { return }
        if given == nil {
            model.magicChat.begin(request, tab: kind.tab, model: model)
        }
        // Disconnected in AI Agents means Magic doesn't use it either.
        AgentConnect.shared.refresh()
        guard available.contains(kind) else {
            MagicChat.interrupt("Reconnect \(kind.name) to send this message.")
            log("MAGIC AI \(kind.rawValue) isn't connected")
            return
        }
        guard let cli = kind.cli else { return MagicChat.interrupt("Couldn't find \(kind.name) on this Mac.") }
        self.model = model
        // What they're pointing at, before Magic locks the window and clears the selection.
        let pointers = given ?? MagicPointers.now(model)
        lastRun = (request, kind, pointers)
        // Nothing plays while the AI works out the edit.
        model.pause()
        stopped = false
        running = true
        agent = kind
        status = "\(kind.name) is starting"
        started = Date()
        log("MAGIC AI \(kind.rawValue) request \"\(request)\"")
        // Stop can release the editor while this task is still waiting for sign-in.
        let runID = MagicShow.runID
        Task {
            guard runID == MagicShow.runID else { return }
            let ready = await serverReady()
            guard runID == MagicShow.runID else { return }
            guard ready else {
                alert("Couldn't start Magic", "Editroom couldn't open its connection for \(kind.name).")
                return done()
            }
            let signedIn = await signIn(kind, cli)
            // A cancelled refresh may finish after the next request has already started.
            guard runID == MagicShow.runID else { return }
            guard signedIn, !stopped, connected(kind) else {
                if !stopped { MagicChat.interrupt(signedIn ? "\(kind.name) isn't connected." : "Sign-in cancelled.") }
                return done()
            }
            guard let endpoint = MCPServer.shared.localEndpoint else {
                MagicChat.interrupt("Magic lost its connection. Try again.")
                return done()
            }
            let d = MCPDraft.open(model.project, model: model)
            d.playhead = pointers.playhead
            draft = d
            status = "\(kind.name) is thinking"
            // The thinking show, driven by its tool calls (see MCPHandler).
            MagicThinking.begin(model: model, name: kind.name, color: MCPTools.color(for: kind.name))
            runDetail = modelLabel(for: kind)
            let brief = Self.brief(request: request, project: model.project, pointers: pointers,
                                   context: model.magicChat.context(for: kind))
            launch(kind, cli, url: "\(endpoint)?draft=\(d.token)", brief: brief)
        }
    }

    /// Stops the AI (or, once it's finished, its edit from being played), with nothing changed.
    func stop() {
        MagicThinking.current?.end()
        stopped = true
        ready = nil
        process?.terminate()
        if running, draft == nil { done() }
    }

    private func done() {
        draft?.close()
        draft = nil
        process = nil
        running = false
        status = nil
        if startedServer, !MCPServer.shared.enabled { MCPServer.shared.stop() }
        startedServer = false
    }

    /// Magic needs Editroom's connection even when other apps aren't allowed in (AI Agents off).
    private func serverReady() async -> Bool {
        let server = MCPServer.shared
        if !server.running {
            server.start()
            startedServer = true
        }
        for _ in 0..<40 where server.localEndpoint == nil { try? await Task.sleep(nanoseconds: 50_000_000) }
        return server.localEndpoint != nil
    }

    /// Signed in already, or signs in now (once, in the browser) if the person wants to.
    private func signIn(_ kind: Kind, _ cli: URL) async -> Bool {
        let runID = MagicShow.runID
        let authenticated = await signedIn(kind, cli)
        guard runID == MagicShow.runID, !stopped else { return false }
        if authenticated {
            if kind == .gemini { await refreshModels() }
            return true
        }
        let ask = EditroomAlert()
        ask.messageText = "Sign in to \(kind.name)"
        ask.informativeText = switch kind {
        case .claude:
            "Magic uses Claude through Claude Code on this Mac, with your Claude plan. It needs signing in once, in your browser."
        case .chatgpt:
            "Magic uses ChatGPT through Codex, which comes with the ChatGPT app, with your ChatGPT plan. It needs signing in once, in your browser."
        case .gemini:
            "Magic uses Antigravity through the Antigravity CLI (agy) on this Mac, with your Google plan. It needs signing in once, in your browser."
        }
        ask.addButton(withTitle: "Sign In")
        ask.addButton(withTitle: "Cancel")
        guard ask.runModal() == .alertFirstButtonReturn else { return false }
        return await login(kind, cli)
    }

    /// Both first sign-in and an expired session need a fresh model list before launching.
    private func login(_ kind: Kind, _ cli: URL) async -> Bool {
        let runID = MagicShow.runID
        status = "Signing in to \(kind.name)"
        let out = await run(cli, kind == .claude ? ["auth", "login", "--claudeai"] : ["login"]).output
        guard runID == MagicShow.runID, !stopped else { return false }
        let success = await signedIn(kind, cli)
        guard runID == MagicShow.runID, !stopped else { return false }
        if success {
            if kind == .gemini { await refreshModels(force: true) }
            return true
        }
        alert("\(kind.name) isn't signed in", out.isEmpty ? "Signing in didn't finish." : String(out.prefix(600)))
        return false
    }

    private func signedIn(_ kind: Kind, _ cli: URL) async -> Bool {
        switch kind {
        case .claude:
            let out = await run(cli, ["auth", "status", "--json"]).output
            guard let data = out.data(using: .utf8), let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return false }
            return json["loggedIn"] as? Bool ?? false
        case .chatgpt:
            let out = await run(cli, ["login", "status"]).output
            return out.localizedCaseInsensitiveContains("logged in") && !out.localizedCaseInsensitiveContains("not logged in")
        case .gemini:
            // agy login --status exits with 0 for a signed-in account, 1 otherwise.
            let result = await run(cli, ["login", "--status"])
            return result.status == 0
        }
    }

    /// Runs a program to the end (stoppable) and returns what it printed.
    private func run(_ cli: URL, _ args: [String]) async -> (status: Int32, output: String) {
        let p = Process()
        p.executableURL = cli
        p.arguments = args
        p.environment = Self.environment
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = pipe
        do { try p.run() } catch { return (-1, error.localizedDescription) }
        process = p
        let data = await Task.detached { () -> Data in
            let d = pipe.fileHandleForReading.readDataToEndOfFile()
            p.waitUntilExit()
            return d
        }.value
        if process === p { process = nil }
        return (p.terminationStatus, String(data: data, encoding: .utf8) ?? "")
    }

    private static var environment: [String: String] {
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = "/usr/bin:/bin:/usr/sbin:/sbin:/opt/homebrew/bin:/usr/local/bin:" + (env["PATH"] ?? "")
        return env
    }

    private func launch(_ kind: Kind, _ cli: URL, url: String, brief: String) {
        let fm = FileManager.default
        // An empty folder of its own, so the AI reads no project's settings or notes.
        let folder = fm.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/Editroom/Magic", isDirectory: true)
        try? fm.createDirectory(at: folder, withIntermediateDirectories: true)

        let p = Process()
        p.executableURL = cli
        p.currentDirectoryURL = folder
        switch kind {
        case .claude:
            let config = #"{"mcpServers":{"editroom":{"type":"http","url":"\#(url)"}}}"#
            p.arguments = [
                "-p", "--output-format", "stream-json", "--verbose", "--no-session-persistence",
                "--mcp-config", config, "--strict-mcp-config",
                // Its own mode, whatever the person's Claude Code settings start in ("plan" never edits, issue #20):
                // the tools allowed below run, and anything else is turned down without asking.
                "--permission-mode", "dontAsk",
                // Editroom's tools, and web search and reading pages (to find music). None of Claude
                // Code's others: no files, no shell.
                "--tools", "WebSearch,WebFetch",
                "--allowedTools", "mcp__editroom", "WebSearch", "WebFetch",
                "--disallowedTools", "mcp__editroom__auto_edit", "mcp__editroom__import_media", "mcp__editroom__save_project",
                "mcp__editroom__export",
            ]
            if !model(for: kind).isEmpty { p.arguments! += ["--model", model(for: kind)] }
            if !effort(for: kind).isEmpty { p.arguments! += ["--effort", effort(for: kind)] }
        case .chatgpt:
            p.arguments = [
                // Web search (to find music); the shell stays read-only and offline.
                "--search",
                "exec", "--json", "--ephemeral", "--skip-git-repo-check", "--ignore-user-config",
                "-s", "read-only", "-C", folder.path,
                "-c", "mcp_servers.editroom.url=\"\(url)\"",
                "-c", "mcp_servers.editroom.tool_timeout_sec=300",
                "-c", "mcp_servers.editroom.startup_timeout_sec=30",
                "-c", "approval_policy=\"never\"",
            ]
            if !model(for: kind).isEmpty { p.arguments! += ["-m", model(for: kind)] }
            if !effort(for: kind).isEmpty { p.arguments! += ["-c", "model_reasoning_effort=\"\(effort(for: kind))\""] }
            p.arguments! += ["-"]
        case .gemini:
            // Its own folder, with the draft as the only server it may use (a name of its own, so the
            // person's own "editroom" connection, to the open project, isn't the one picked).
            let own = folder.appendingPathComponent("antigravity", isDirectory: true)
            try? fm.createDirectory(at: own.appendingPathComponent(".agents"), withIntermediateDirectories: true)
            let config = #"{"mcpServers":{"editroom_magic":{"url":"\#(url)"}}}"#
            try? Data(config.utf8).write(to: own.appendingPathComponent(".agents/mcp_config.json"))
            p.currentDirectoryURL = own
            p.arguments = [
                // The brief is the prompt itself: it doesn't read standard input.
                "-p", brief + "\n\nEditroom's tools are the editroom_magic MCP server.",
                "--output-format", "stream-json",
                // Editroom's tools run; anything else that needs permission (the shell, writing files) is turned down.
                "--settings", #"{"permissions":{"allow":["mcp(editroom_magic/*)"]}}"#,
            ]
            let m = model(for: kind), e = effort(for: kind)
            if !m.isEmpty { p.arguments! += ["--model", e.isEmpty ? m : "\(m)-\(e)"] }
        }
        p.environment = Self.environment
        let input = Pipe(), output = Pipe(), errors = Pipe()
        p.standardInput = input
        p.standardOutput = output
        p.standardError = errors

        pending = Data()
        errorText = Data()
        lastMessage = ""
        failure = nil
        output.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            // At the end, stop listening, or this is called again and again.
            if data.isEmpty { handle.readabilityHandler = nil; return }
            Task { @MainActor in self.read(data, kind) }
        }
        errors.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            if data.isEmpty { handle.readabilityHandler = nil; return }
            Task { @MainActor in self.errorText.append(data.prefix(20_000)) }
        }
        p.terminationHandler = { proc in
            Task { @MainActor in
                // Let the last lines of output land first.
                try? await Task.sleep(nanoseconds: 300_000_000)
                self.finish(code: proc.terminationStatus)
            }
        }
        do {
            try p.run()
        } catch {
            alert("Couldn't start \(kind.name)", error.localizedDescription)
            return done()
        }
        if kind != .gemini { input.fileHandleForWriting.write(Data(brief.utf8)) }
        try? input.fileHandleForWriting.close()
        process = p
    }

    /// The AI's progress, one JSON object a line.
    private func read(_ data: Data, _ kind: Kind) {
        pending.append(data)
        while let nl = pending.firstIndex(of: 0x0A) {
            let line = pending[pending.startIndex..<nl]
            pending.removeSubrange(pending.startIndex...nl)
            guard let json = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else { continue }
            switch kind {
            case .claude: readClaude(json)
            case .chatgpt: readCodex(json)
            case .gemini: readAntigravity(json)
            }
        }
    }

    private func readClaude(_ json: [String: Any]) {
        switch json["type"] as? String {
        case "result":
            lastMessage = json["result"] as? String ?? lastMessage
            if (json["is_error"] as? Bool ?? false) || json["subtype"] as? String != "success" {
                failure = lastMessage.isEmpty ? "Claude stopped (\(json["subtype"] as? String ?? "error"))." : lastMessage
            }
        case "assistant":
            guard let content = (json["message"] as? [String: Any])?["content"] as? [[String: Any]] else { return }
            if let tool = content.last(where: { $0["type"] as? String == "tool_use" })?["name"] as? String {
                toolCalled(tool.replacingOccurrences(of: "mcp__editroom__", with: ""))
            }
            if let text = content.last(where: { $0["type"] as? String == "text" })?["text"] as? String, !text.isEmpty {
                lastMessage = text
            }
        default: break
        }
    }

    private func readCodex(_ json: [String: Any]) {
        let type = json["type"] as? String ?? ""
        let item = json["item"] as? [String: Any] ?? [:]
        switch (type, item["type"] as? String) {
        case ("item.started", "mcp_tool_call"):
            toolCalled(item["tool"] as? String ?? "")
        case ("item.completed", "agent_message"):
            if let text = item["text"] as? String, !text.isEmpty { lastMessage = text }
        case ("turn.failed", _):
            failure = ((json["error"] as? [String: Any])?["message"] as? String) ?? "ChatGPT stopped."
        case ("error", _):
            failure = json["message"] as? String ?? failure
        default: break
        }
    }

    private func readAntigravity(_ json: [String: Any]) {
        switch json["event"] as? String {
        case "step_update":
            guard let step = json["step_update"] as? [String: Any] else { return }
            let info = step["tool_info"] as? [String: Any]
            if step["state"] as? String == "ACTIVE", let tool = (info?["parameters"] as? [String: Any])?["ToolName"] as? String {
                toolCalled(tool)
            }
            if step["step_type"] as? String == "agent_response", let text = step["text_delta"] as? String {
                lastMessage = step["state"] as? String == "DONE" && lastMessage.isEmpty ? text : lastMessage + text
            }
        case "result":
            guard let result = json["result"] as? [String: Any] else { return }
            if let text = result["response"] as? String, !text.isEmpty { lastMessage = text }
            if let status = result["status"] as? String, status != "SUCCESS" {
                failure = (result["error"] as? String) ?? (lastMessage.isEmpty ? "Antigravity stopped (\(status.lowercased()))." : lastMessage)
            }
        case "error":
            failure = json["message"] as? String ?? (json["error"] as? String) ?? failure
        default: break
        }
    }

    private func toolCalled(_ tool: String) {
        guard let kind = agent else { return }
        log("MAGIC AI tool \(tool)")
        status = "\(kind.name) is " + Self.doing(tool)
    }

    private static func doing(_ tool: String) -> String {
        switch tool {
        case "list_media", "get_project", "list_looks": "reading"
        case "look_at_media": "watching"
        case "note_media": "noting"
        case "analyze_media": "studying"
        case "get_transcript": "listening"
        case "add_clip", "trim_clip", "move_clip", "split_clip", "delete_clips", "remove_range", "set_sequence", "add_track": "cutting"
        case "set_grade": "grading"
        case "add_title", "set_title_style": "titling"
        case "search_media": "searching"
        case "set_marker", "delete_markers", "set_in_out": "marking"
        case "set_transform", "freeze_frame", "reverse_clip", "detach_audio", "duplicate_clip", "add_solid", "set_solid_color", "set_track": "editing"
        case "set_audio", "set_transition": "finishing"
        case "get_frame", "playback", "history": "checking"
        default: "thinking"
        }
    }

    private func finish(code: Int32) {
        guard running, let kind = agent else { return }
        let draft = self.draft
        let edits = draft?.edits ?? []
        let seconds = Date().timeIntervalSince(started)
        lastSeconds = seconds
        done()
        if stopped { return log("MAGIC AI stopped") }
        let stderr = String(data: errorText, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        log(String(format: "MAGIC AI finished code %d in %.0fs, %d tool calls, %d edits; said: %@", code, seconds,
                   draft?.calls ?? 0, edits.count, lastMessage))
        if edits.isEmpty { MagicThinking.current?.end() }
        if edits.isEmpty, failure != nil || code != 0, Self.signInExpired(failure ?? "") || Self.signInExpired(stderr) {
            log("MAGIC AI failure: signed out \(failure ?? "") \(stderr.suffix(400))")
            return signInAgain(kind)
        }
        if let failure, edits.isEmpty {
            log("MAGIC AI failure: \(failure) \(stderr.suffix(400))")
            return alert("\(kind.name) couldn't make the edit", String(failure.prefix(600)))
        }
        if edits.isEmpty, code != 0 {
            log("MAGIC AI failure: exit \(code) \(stderr.suffix(400))")
            return alert("\(kind.name) couldn't make the edit", String((stderr.isEmpty ? "It stopped (code \(code))." : stderr).suffix(600)))
        }
        let said = lastMessage.trimmingCharacters(in: .whitespacesAndNewlines)
        // Played now, even from another app: it doesn't wait to be watched (the Dock icon bounces to say so).
        if !NSApp.isActive { NSApp.requestUserAttention(.informationalRequest) }
        reveal(kind, edits, said)
    }

    /// The program's sign-in has run out or been turned down (issue #25): "401", "OAuth access token has expired",
    /// "Please run /login", "Not logged in"…
    static func signInExpired(_ text: String) -> Bool {
        let t = text.lowercased()
        return t.contains("401") || t.contains("oauth") || t.contains("authenticat") || t.contains("/login")
            || t.contains("not logged in") || t.contains("not signed in") || t.contains("unauthorized") || t.contains("token has expired") || t.contains("refresh token")
    }

    /// Signs in again, in the browser, with the same program Magic runs, and asks again.
    private func signInAgain(_ kind: Kind) {
        let ask = EditroomAlert()
        ask.messageText = "Sign in to \(kind.name) again"
        ask.informativeText = switch kind {
        case .claude:
            "Claude Code's sign-in on this Mac has expired. Sign in again in your browser, and Magic will try your request again."
        case .chatgpt:
            "Codex's sign-in on this Mac has expired. Sign in again in your browser, and Magic will try your request again."
        case .gemini:
            "Antigravity's sign-in on this Mac has expired. Sign in again in your browser, and Magic will try your request again."
        }
        ask.addButton(withTitle: "Sign In")
        ask.addButton(withTitle: "Cancel")
        guard ask.runModal() == .alertFirstButtonReturn,
              let cli = kind.cli else { return MagicChat.interrupt("Sign-in cancelled.") }
        let retry = lastRun
        let runID = MagicShow.runID
        running = true
        stopped = false
        Task {
            guard runID == MagicShow.runID else { return }
            let success = await login(kind, cli)
            guard runID == MagicShow.runID else { return }
            running = false
            status = nil
            guard success else { return MagicChat.interrupt("Sign-in didn't finish.") }
            log("MAGIC AI signed in again; asking again")
            if let retry, retry.kind == kind, let model {
                start(request: retry.request, with: kind, model: model, pointers: retry.pointers)
            }
        }
    }

    /// Plays the AI's edits onto the timeline with the swarm, then shows what it said.
    private func reveal(_ kind: Kind, _ edits: [MagicEdit], _ said: String) {
        guard !stopped else { return }
        guard let model else { return }
        guard !edits.isEmpty else {
            model.magicChat.finish(Note(agent: kind, text: said.isEmpty ? "\(kind.name) didn't change anything." : said, changed: false, detail: noteDetail), model: model)
            return
        }
        // Played onto the timeline as it is now (in case it changed while the AI was thinking).
        // Shown as its result (every new clip flying in at once, like Local), not step by step as it worked.
        let plan = MCPDraft.resultPlan(base: model.project, edits: edits)
        log("MAGIC AI playing \(plan.tasks.count) edits")
        let detail = noteDetail
        let play = { [weak self] in
            guard self?.stopped == false else { return }
            // The same multicolour swarm as Local's: who made it is said before (the thinking show) and after (the note).
            let shown = MagicShow.play(model: model, plan: plan) {
                model.magicChat.finish(Note(agent: kind, text: said, changed: true, detail: detail), model: model)
            }
            if !shown {
                model.mutate { p in for e in edits { e.apply(&p, 1) } }
                model.magicChat.finish(Note(agent: kind, text: said, changed: true, detail: detail), model: model)
            }
        }
        // The thinking show hands over to the swarm, which sets off as it fades: the timeline laid out
        // for the finished cut first, so the sketched clips move with it to where they'll land.
        if let thinking = MagicThinking.current {
            MagicShow.fit(model: model, plan: plan)
            thinking.handOver()
        }
        play()
    }

    private var noteDetail: String {
        "\(runDetail) · \(Int(lastSeconds.rounded()))s"
    }

    private func alert(_ title: String, _ text: String) {
        MagicChat.interrupt(title)
        let a = EditroomAlert()
        a.messageText = title
        a.informativeText = text
        a.runModal()
    }

    private func log(_ s: String) {
        guard CommandLine.arguments.contains("--magic-ai") else { return }
        FileHandle.standardError.write((s + "\n").data(using: .utf8)!)
    }
}

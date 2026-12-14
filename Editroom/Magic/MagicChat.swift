import Foundation

/// One conversation per open project; the draft is EditorModel.magicPrompt. Only the existing prompt history is saved to disk.
@MainActor
final class MagicChat: ObservableObject {
    struct Turn: Identifiable {
        let id = UUID()
        let request: String
        let tab: MagicAgent.Tab
        var reply: MagicAgent.Note?
        var interrupted = false
        var undone = false
    }

    @Published private(set) var turns: [Turn] = []
    private var undoRevision: Int?
    private var startRevision = 0
    private static weak var active: MagicChat?

    func begin(_ request: String, tab: MagicAgent.Tab, model: EditorModel) {
        let text = request.trimmingCharacters(in: .whitespacesAndNewlines)
        let automatic = model.project.clips.isEmpty ? "Make a cut from my media." : "Improve the current edit."
        turns.append(Turn(request: text.isEmpty ? automatic : text, tab: tab))
        startRevision = model.undoRevision
        undoRevision = nil
        Self.active = self
    }

    func finish(_ note: MagicAgent.Note, model: EditorModel) {
        guard Self.active === self, !turns.isEmpty else { return }
        Self.active = nil
        turns[turns.count - 1].reply = note
        if note.changed, model.undoRevision != startRevision {
            undoRevision = model.undoRevision
        }
    }

    static func interrupt(_ message: String) {
        guard let chat = active, let turn = chat.turns.last else { return }
        active = nil
        let index = chat.turns.count - 1
        chat.turns[index].interrupted = true
        chat.turns[index].reply = MagicAgent.Note(agent: turn.tab.kind, text: message, changed: false)
    }

    func canUndo(in model: EditorModel) -> Bool {
        undoRevision == model.undoRevision && model.canUndo && !model.hasLiveEdit
    }

    func undo(in model: EditorModel) {
        guard canUndo(in: model) else { return }
        undoRevision = nil
        turns[turns.count - 1].undone = true
        model.undo()
    }

    func clear() {
        if Self.active === self { Self.active = nil }
        turns = []
        undoRevision = nil
    }

    /// A fresh CLI process handles each request. Keep follow-ups bounded and private to this provider.
    func context(for kind: MagicAgent.Kind) -> String {
        turns.filter { $0.tab.kind == kind && $0.reply != nil && !$0.interrupted }
            .suffix(6).map { turn in
                let result = turn.undone ? " (edit undone)" : ""
                return "User: \(turn.request.prefix(800))\nAssistant\(result): \((turn.reply?.text ?? "").prefix(1200))"
            }.joined(separator: "\n")
    }
}

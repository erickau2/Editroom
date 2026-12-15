import SwiftUI

/// A proposal is immutable. Never replay positional edits on a moving timeline.
struct MagicProposal {
    let base: Project
    let result: Project

    func merged(into live: Project) -> Project? {
        if live == base { return result }
        // Keep independent clip edits. Structural changes require a fresh plan.
        var metadata = live
        metadata.clips = base.clips
        metadata.magicHistory = base.magicHistory
        metadata.exportDir = base.exportDir
        metadata.exportName = base.exportName
        guard metadata == base else { return nil }
        var merged = result
        merged.magicHistory = live.magicHistory
        merged.exportDir = live.exportDir
        merged.exportName = live.exportName
        if live.clips == base.clips { return merged }
        // A cut that rebuilds tracks or captions may depend on every clip.
        var structure = result
        structure.clips = base.clips
        structure.captions = base.captions
        guard structure == base else { return nil }
        let original = Dictionary(uniqueKeysWithValues: base.clips.map { ($0.id, $0) })
        let manual = Dictionary(uniqueKeysWithValues: live.clips.map { ($0.id, $0) })
        let proposed = Dictionary(uniqueKeysWithValues: result.clips.map { ($0.id, $0) })
        let ids = Set(original.keys).union(manual.keys).union(proposed.keys)
        let user = ids.filter { original[$0] != manual[$0] }
        let magic = ids.filter { original[$0] != proposed[$0] }
        guard user.isDisjoint(with: magic) else { return nil }
        let touched = (base.clips + result.clips).filter { magic.contains($0.id) }
        for clip in (base.clips + live.clips) where user.contains(clip.id) {
            if result.captions != base.captions && clip.captioned == true { return nil }
            if touched.contains(where: {
                ($0.linkID != nil && $0.linkID == clip.linkID) ||
                ($0.trackID == clip.trackID && $0.start < clip.end && clip.start < $0.end)
            }) { return nil }
        }
        merged.clips = result.clips.compactMap { user.contains($0.id) ? manual[$0.id] : $0 }
        merged.clips += live.clips.filter { original[$0.id] == nil }
        return merged
    }
}

@MainActor
final class MagicReview: Identifiable {
    let id = UUID()
    let proposal: MagicProposal
    let summary: String
    weak var owner: EditorModel?
    let accepted: () -> Void

    init(_ model: EditorModel, base: Project, result: Project, summary: String, accepted: @escaping () -> Void) {
        owner = model
        proposal = MagicProposal(base: base, result: result)
        self.summary = summary
        self.accepted = accepted
    }

    static func offer(_ model: EditorModel, base: Project, plan: MagicPlan, summary: String, accepted: @escaping () -> Void) {
        var result = plan.base
        for task in plan.tasks { task.edit.apply(&result, 1) }
        offer(model, base: base, result: result, summary: summary, accepted: accepted)
    }

    static func offer(_ model: EditorModel, base: Project, result: Project, summary: String, accepted: @escaping () -> Void) {
        let state = MagicState.shared
        var clean = result
        clean.sanitize()
        state.review = MagicReview(model, base: base, result: clean, summary: summary, accepted: accepted)
        state.busy = true
        state.status = "Ready for review"
    }

    func apply() -> Bool {
        let state = MagicState.shared
        guard state.review === self, let owner, !MagicShow.isRunning else { return false }
        guard !owner.hasLiveEdit else { return false }
        guard let final = proposal.merged(into: owner.project) else { return false }
        // Check and commit synchronously on the main actor. No multi-frame lock.
        guard final != owner.project else {
            MagicShow.stopAll()
            return true
        }
        owner.mutate { $0 = final }
        state.review = nil
        state.busy = false
        state.status = nil
        accepted()
        return true
    }
}

struct MagicReviewBar: View {
    let review: MagicReview
    @ObservedObject var model: EditorModel
    @State private var frame: NSImage?
    @State private var time = 0.0
    @State private var conflict = false

    var body: some View {
        let p = review.proposal.result
        HStack(spacing: 14) {
            Group {
                if let frame { Image(nsImage: frame).resizable().scaledToFit() }
                else { Text("No frame") }
            }.frame(width: 144, height: 81).background(Color.black)
            VStack(alignment: .leading) {
                Text("Magic draft · \(p.clips.count) clips · \(p.duration, specifier: "%.1f")s").bold()
                if conflict {
                    Text("Conflicting edits. Discard and run Magic again, or undo the conflict and retry.").foregroundStyle(.orange)
                } else {
                    Text(review.summary).lineLimit(2).help(review.summary)
                }
                Slider(value: $time, in: 0...max(0.01, p.duration))
            }
            Button("Discard") { MagicShow.stopAll() }
            Button("Apply") { conflict = !review.apply() }.buttonStyle(.borderedProminent)
        }
        .padding(12)
        .task(id: time) {
            try? await Task.sleep(nanoseconds: 90_000_000)
            guard !Task.isCancelled else { return }
            let image = await model.snapshot(of: p, at: time)
            if !Task.isCancelled { frame = image }
        }
    }
}

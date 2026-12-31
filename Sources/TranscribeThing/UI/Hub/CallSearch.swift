import Foundation

/// The search of the Calls tab: finds the calls `CallsList.filter` would, without reading every transcript again for
/// each letter typed. What a call is searched in is kept folded, its case and accents gone, and folded again only when
/// the call changes.
@MainActor
final class CallSearch {
    private struct Folded: Sendable {
        var call: CallRecord
        /// The call's texts in UTF-8, each ended by a byte UTF-8 never has, so nothing matches across two of them.
        var text: Data
    }

    private var folded: [UUID: Folded] = [:]

    /// Folds the calls that aren't yet, off the main thread, so the first letter typed finds them ready.
    func prepare(_ calls: [CallRecord]) async {
        forgetAllBut(calls)
        let new = calls.filter { folded[$0.id]?.call != $0 }
        guard !new.isEmpty else { return }
        let made = await Task.detached(priority: .userInitiated) { new.map { CallSearch.fold($0) } }.value
        for entry in made { folded[entry.call.id] = entry }
    }

    /// The calls that match `query`; one that changed since it was folded, or never was, is folded here.
    func filter(_ calls: [CallRecord], query: String) -> [CallRecord] {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !needle.isEmpty else { return calls }
        forgetAllBut(calls)
        let bytes = Self.bytes(needle)
        return calls.filter { text(of: $0).range(of: bytes) != nil }
    }

    private func text(of call: CallRecord) -> Data {
        if let kept = folded[call.id], kept.call == call { return kept.text }
        let made = Self.fold(call)
        folded[call.id] = made
        return made.text
    }

    /// A deleted call's words don't stay in memory.
    private func forgetAllBut(_ calls: [CallRecord]) {
        let ids = Set(calls.map(\.id))
        folded = folded.filter { ids.contains($0.key) }
    }

    private nonisolated static func fold(_ call: CallRecord) -> Folded {
        var text = Data()
        for part in CallsList.searched(call) {
            text.append(bytes(part))
            text.append(0xFF)
        }
        return Folded(call: call, text: text)
    }

    /// Composed after folding: Korean and Japanese keep their marks, which a file's name may have as characters apart.
    private nonisolated static func bytes(_ text: String) -> Data {
        Data(text.folding(options: CallsList.searchOptions, locale: nil).precomposedStringWithCanonicalMapping.utf8)
    }
}

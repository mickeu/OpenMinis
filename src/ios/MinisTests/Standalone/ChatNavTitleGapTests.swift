#!/usr/bin/env swift
// [FIX-261102-18] After a cancelled back swipe the bar host keeps the title
// layout's ideal width, and the title must still land in the real gap.
// [UI-261102-07] The chat page's first frame has the session's title.
// [FIX-261102-19] A chat's first fill waits for the push to end.
//
//   (the ChatNavGap rule tests were removed together with ChatNavGapCentredLayout /
//    ChatNavGap: the big-face avatar header replaced the 3-line title view)
//   [2] source guards on the seed
//
// UIKit's bar is not run here; the swipe itself was reproduced on the iPhone VM.
//
// Run: swift ChatNavTitleGapTests.swift   (needs swiftc)
import Foundation

var failures = 0
func check(_ label: String, _ cond: Bool, _ detail: String = "") {
    print(cond ? "  ✅ \(label)" : "  ❌ \(label) \(detail)")
    if !cond { failures += 1 }
}
let iosRoot = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
func source(_ rel: String) -> String {
    (try? String(contentsOf: iosRoot.appendingPathComponent(rel), encoding: .utf8)) ?? ""
}
func between(_ s: String, _ a: String, _ b: String) -> String? {
    guard let r0 = s.range(of: a), let r1 = s.range(of: b, range: r0.upperBound..<s.endIndex) else { return nil }
    return String(s[r0.upperBound..<r1.lowerBound])
}
func run(_ args: [String]) -> (Int32, String) {
    let p = Process(); p.executableURL = URL(fileURLWithPath: "/usr/bin/env"); p.arguments = args
    let pipe = Pipe(); p.standardOutput = pipe; p.standardError = pipe
    do { try p.run() } catch { return (-1, "\(error)") }
    let d = pipe.fileHandleForReading.readDataToEndOfFile(); p.waitUntilExit()
    return (p.terminationStatus, String(decoding: d, as: UTF8.self))
}

let titleSrc = source("Views/Chat/AIChatView/AIChatView+NavigationTitle.swift")

print("[2] source guards")
let lifecycle = source("Agent/Chat/ChatLifecycleSupport.swift")
let view = source("Views/Chat/AIChatView/AIChatView.swift")
check("the list keeps a copy per session", lifecycle.contains("sessionSeeds = Dictionary(visible.map { ($0.id, $0) }"))
check("the page starts from it", view.contains("_titlePillSession = State(initialValue: sessionId.flatMap { ViewModelCache.sessionSeeds[$0] })"))
let refresh = between(titleSrc, "func refreshTitlePillSession()", "\n    }\n}") ?? ""
check("the page's own query still takes over", refresh.contains("await ChatStore.shared.getSession(sid)") && refresh.contains("titlePillSession = next"))

// [FIX-261102-19] Filling an empty list during a push froze the transition.
let snap = source("Agent/MessageList/CollectionViewMessageListV3/Coordinator/MessageListV3Coordinator+Snapshot.swift")
let hold = between(snap, "private func holdFirstFillForPush(", "func applySnapshot(messages rawMessages") ?? ""
check("every apply goes through the hold", snap.contains("guard let vm, !vm.isLoadingSession else { return }\n            if holdFirstFillForPush(rawMessages) { return }"))
check("only a first fill waits", hold.contains("dataSource?.snapshot().itemIdentifiers.isEmpty == true") && hold.contains("!messages.isEmpty"))
check("only an animated transition is waited for", hold.contains("let transition = viewController?.transitionCoordinator, transition.isAnimated else { return false }"))
check("the fill runs when it ends, with the latest messages", hold.contains("transition.animate(alongsideTransition: nil)")
      && hold.contains("self.firstFillHeld = false") && hold.contains("self.applySnapshot(messages: latest, caller: \"after-push\")"))

// [PERF-261103-01] The loading dots stay until the list shows rows, and the
// first fill no longer does O(n^2) work or re-measures a reopened chat.
let area = source("Views/Chat/AIChatView/AIChatView+MessagesArea.swift")
let rep = source("Agent/MessageList/CollectionViewMessageListV3/CollectionViewMessageListV3.swift")
let coord = source("Agent/MessageList/CollectionViewMessageListV3/Coordinator/MessageListV3Coordinator.swift")
let report = between(snap, "func reportFirstFillIfNeeded(", "func applySnapshot(messages rawMessages") ?? ""
check("the dots wait for the list, not for vm.messages",
      view.contains("|| awaitingList {") && view.contains("&& listFilledSessionId != (vm.sessionId ?? \"nil-session\")"))
check("the list reports its first rows once per session, async",
      report.contains("guard itemCount > 0") && report.contains("guard firstFillSessionId != sid else { return }")
      && report.contains("DispatchQueue.main.async { onFirstFill(sid) }"))
check("the report follows the apply and its layout",
      snap.contains("cv.layoutIfNeeded()\n                snapshotLayout?.suppressContentOffsetAdjustment = false\n                isFlushing = false\n                reportFirstFillIfNeeded(itemCount: newItems.count)"))
check("a fill before the closure was set is handed over once",
      rep.contains("if coord.firstFillUndelivered, let onFirstFill, let filled = coord.firstFillSessionId {"))
check("the page takes the report without a fade", area.contains("t.disablesAnimations = true") && area.contains("withTransaction(t) { listFilledSessionId = sid }"))
check("a missing report cannot keep the dots up", area.contains("func armListFillFallback()") && area.contains(".now() + 3")
      && view.contains(".onAppear { armListFillFallback() }"))
check("the TextKit height cache is one per process", coord.contains("static var attrStringHeightCache = HeightLRU(capacity: 4000)"))
check("inserted rows are found by index, not by search",
      snap.contains("if let idx = itemToIndex[item] {") && !snap.contains("newItems.firstIndex(of: item)"))
check("footers are invalidated in one pass", snap.contains("invalidateFooterHeightCaches(messageIds: footerDirtyMessageIds)"))

try? FileManager.default.removeItem(at: dir)
print(failures == 0 ? "\n✅ ALL PASSED" : "\n❌ \(failures) FAILED")
exit(failures == 0 ? 0 : 1)

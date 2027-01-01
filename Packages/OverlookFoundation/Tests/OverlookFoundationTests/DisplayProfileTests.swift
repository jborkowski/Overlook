import Foundation
import OverlookFoundation
import Testing

struct DisplayProfileTests {
    @Test @MainActor
    func presetsFilteringDraftsAndApplyVerification() async throws {
        let all = DisplayProfile.presets
        #expect(all.count == 13 && Set(all.map(\.id)).count == all.count)
        for option in all {
            let payload = try EDID(option.edid)
            #expect(DisplayProfile.matching(payload.formatted.uppercased())?.id == option.id)
        }
        let samsung = all.first { $0.manufacturer == "Samsung" }!
        let ultrawide = all.first { $0.width == 3440 }!
        let repaired = all.first { $0.id == "E2560x1664AOC" }!
        let repairedPayload = try EDID(repaired.edid)
        #expect(repairedPayload.bytes.count == 256 && repairedPayload.bytes[120] == 0x30)
        #expect(samsung.summary == "1920 × 1200 · 60 Hz · Samsung")
        #expect(all.filter { $0.matches("2560 × 1440 60 Hz") }.count == 2)
        #expect(all.filter { $0.matches("sAmSuNg 1920x1200") }.map(\.id) == [samsung.id])
        #expect(all.filter { $0.matches("4K") }.count == 1)

        var active = samsung.edid
        var writes = [String]()
        var reads = 0
        var notifications = 0
        var current = true
        var readFails = false
        var accepted = true
        var replyLost = false
        var delayedWrite: CheckedContinuation<Void, Never>?
        var delay = false
        let editor = DisplayProfileEditor(current: active, read: {
            reads += 1
            if readFails { throw URLError(.timedOut) }
            return active
        }, write: { value in
            writes.append(value)
            if delay { await withCheckedContinuation { delayedWrite = $0 } }
            if accepted { active = value }
            if replyLost { throw URLError(.networkConnectionLost) }
        }, isCurrent: { current }, didRead: { _ in notifications += 1 })

        #expect(editor.visibleProfiles.first?.id == samsung.id && !editor.canApply)
        editor.query = "AOC"
        editor.selection = ultrawide.id
        #expect(editor.canApply)
        editor.query = "samsung"
        #expect(!editor.canApply)
        editor.query = "no such display"
        #expect(editor.visibleProfiles.isEmpty && !editor.canApply)
        editor.query = ""
        editor.mode = .custom
        #expect(!editor.canApply)
        editor.draft = "00 ff bad"
        #expect(!editor.canApply)
        let short = String(EDID.hex(samsung.edid).dropLast(2))
        #expect((try? EDID(short)) == nil)
        let corrupt = "10" + EDID.hex(samsung.edid).dropFirst(2)
        #expect((try? EDID(corrupt)) == nil)
        var bytes = try EDID(samsung.edid).bytes
        bytes[127] ^= 1
        #expect((try? EDID(bytes.map { String(format: "%02x", $0) }.joined())) == nil)
        editor.draft = try EDID(ultrawide.edid).formatted.uppercased()
        #expect(editor.canApply && writes.isEmpty && reads == 0)

        delay = true
        let first = Task { await editor.apply() }
        while delayedWrite == nil { await Task.yield() }
        let duplicate = await editor.apply()
        #expect(!duplicate && writes.count == 1 && editor.working)
        delayedWrite?.resume()
        let applied = await first.value
        #expect(applied && editor.activeID == ultrawide.id && reads == 1 && notifications == 1)
        #expect(!editor.canApply)
        editor.mode = .presets
        editor.selection = samsung.id
        delay = false
        accepted = false
        let mismatch = await editor.apply()
        #expect(!mismatch && editor.activeID == ultrawide.id && editor.message != nil)
        accepted = true
        replyLost = true
        let verifiedAfterLostReply = await editor.apply()
        #expect(verifiedAfterLostReply && editor.activeID == samsung.id)
        replyLost = false
        readFails = true
        editor.selection = ultrawide.id
        let uncertain = await editor.apply()
        #expect(!uncertain && editor.needsRefresh && !editor.canApply)
        let beforeRefresh = writes.count
        readFails = false
        await editor.refresh()
        #expect(editor.activeID == ultrawide.id && !editor.needsRefresh && writes.count == beforeRefresh)

        current = false
        editor.selection = samsung.id
        let stale = await editor.apply()
        #expect(!stale && writes.count == beforeRefresh)
        let custom = DisplayProfileEditor(current: "unrecognized display", read: { "" }, write: { _ in },
                                          isCurrent: { true }, didRead: { _ in })
        #expect(custom.activeID == nil && custom.selection == nil && !custom.canApply)
    }
}

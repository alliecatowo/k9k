import Foundation

@main
@MainActor
struct LogStreamReloadTests {
    static func check(_ condition: Bool, _ message: String) {
        guard condition else {
            FileHandle.standardError.write(Data("FAIL: \(message)\n".utf8))
            exit(1)
        }
    }

    static func main() async {
        let base = LogStreamOptions(previous: false, timestamps: true, tailLines: 500, sinceSeconds: nil)
        var opened: [LogStreamOptions] = []
        let open: @MainActor (LogStreamOptions) async -> Void = { opened.append($0) }

        // Rapid changes collapse into one open carrying the newest parameters.
        let scheduler = LogStreamReloadScheduler(delay: .milliseconds(20))
        scheduler.markOpened(base)
        var previous = base
        previous.previous = true
        scheduler.schedule(previous, open: open)
        var final = previous
        final.sinceSeconds = 300
        final.tailLines = 100
        final.timestamps = false
        scheduler.schedule(final, open: open)
        await scheduler.waitForPending()
        check(opened == [final], "expected one open with newest options, got \(opened)")

        // Each tracked parameter triggers a reopen with that parameter.
        for change in [
            { (o: inout LogStreamOptions) in o.previous.toggle() },
            { (o: inout LogStreamOptions) in o.timestamps.toggle() },
            { (o: inout LogStreamOptions) in o.tailLines = 2_000 },
            { (o: inout LogStreamOptions) in o.sinceSeconds = 900 },
        ] {
            opened.removeAll()
            let s = LogStreamReloadScheduler(delay: .milliseconds(5))
            s.markOpened(base)
            var changed = base
            change(&changed)
            s.schedule(changed, open: open)
            await s.waitForPending()
            check(opened == [changed], "option change did not reopen: \(changed)")
        }

        // Unchanged options (e.g. already opened by container switch) do not reopen.
        opened.removeAll()
        let s = LogStreamReloadScheduler(delay: .milliseconds(5))
        s.markOpened(base)
        s.schedule(base, open: open)
        await s.waitForPending()
        check(opened.isEmpty, "unchanged options reopened")

        // Cancel prevents a pending reopen.
        var changed = base
        changed.previous = true
        s.schedule(changed, open: open)
        s.cancel()
        await s.waitForPending()
        check(opened.isEmpty, "cancelled reopen still ran")
        print("LogStreamReloadTests passed")
    }
}

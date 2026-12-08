import AppKit

// MARK: - Entry point

let args = CommandLine.arguments
func value(after flag: String, offset: Int = 1) -> String? {
    args.firstIndex(of: flag).flatMap { $0 + offset < args.count ? args[$0 + offset] : nil }
}
if args.contains("--selftest") {
    assistantSelfTest()
    prompterSelfTest()
    selfTest()
    if #available(macOS 26, *) {
        Task { await lifecycleSelfTest(); exit(0) }
        RunLoop.main.run()
    }
} else if let dir = value(after: "--assist") {
    guard #available(macOS 26, *) else { print("the Call Assistant needs macOS 26"); exit(1) }
    Task { await assistHeadless(meeting: URL(fileURLWithPath: dir), briefFile: value(after: "--brief").map { URL(fileURLWithPath: $0) }) }
    RunLoop.main.run()
} else if let file = value(after: "--prompt"), let dir = value(after: "--prompt", offset: 2) {
    guard #available(macOS 26, *) else { print("the teleprompter needs macOS 26"); exit(1) }
    Task { await promptHeadless(script: URL(fileURLWithPath: file), meeting: URL(fileURLWithPath: dir)) }
    RunLoop.main.run()
} else if let brief = value(after: "--cards"), let transcript = value(after: "--cards", offset: 2) {
    Task { await cardsOnce(brief: URL(fileURLWithPath: brief), transcript: URL(fileURLWithPath: transcript), cards: value(after: "--cards", offset: 3).map { URL(fileURLWithPath: $0) }) }
    RunLoop.main.run()
} else if let i = args.firstIndex(of: "--process"), i + 1 < args.count {
    let result = process(URL(fileURLWithPath: args[i + 1]))
    print("\(result.kept) kept, \(result.dropped) removed")
} else if let i = args.firstIndex(of: "--capture"), i + 2 < args.count, let seconds = Double(args[i + 2]) {
    // Headless run for testing: OpenOatsExtras --capture <dir> <seconds> [x y w h]
    let nums = args.dropFirst(i + 3).compactMap(Double.init)
    let region = nums.count == 4 ? Region(displayID: CGMainDisplayID(), rect: CGRect(x: nums[0], y: nums[1], width: nums[2], height: nums[3])) : nil
    let session = Session(dir: URL(fileURLWithPath: args[i + 1]), auto: false)
    Task {
        do {
            try await session.start(region: region)
            try await Task.sleep(nanoseconds: UInt64(seconds * 1e9))
            let result = await session.stop()
            print("\(result.kept) kept, \(result.dropped) removed")
            exit(0)
        } catch {
            print("capture failed: \(error)")
            exit(1)
        }
    }
    RunLoop.main.run()
} else {
    MainActor.assumeIsolated {
        let app = NSApplication.shared
        let delegate = App()
        app.delegate = delegate
        app.setActivationPolicy(.accessory)
        app.run()
    }
}

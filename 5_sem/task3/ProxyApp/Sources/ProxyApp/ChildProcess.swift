import Darwin
import Foundation

// A single pipe preserves the order of stdout and stderr. Its reader runs
// alongside the child, and completion waits for both EOF and process exit.
final class ChildProcess {
    private let process = Process()

    init(
        _ executable: String,
        _ arguments: [String],
        in directory: URL,
        onChunk: @escaping (Data) -> Void,
        onExit: @escaping (Int32) -> Void
    ) throws {
        let pipe = Pipe()
        let group = DispatchGroup()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.currentDirectoryURL = directory
        process.standardOutput = pipe
        process.standardError = pipe
        process.standardInput = FileHandle.nullDevice

        group.enter()
        process.terminationHandler = { _ in group.leave() }
        do {
            try process.run()
        } catch {
            process.terminationHandler = nil
            group.leave()
            throw error
        }
        pipe.fileHandleForWriting.closeFile()

        group.enter()
        DispatchQueue.global(qos: .utility).async {
            let reader = pipe.fileHandleForReading
            defer {
                reader.closeFile()
                group.leave()
            }
            while true {
                let data = reader.availableData
                if data.isEmpty { break }
                DispatchQueue.main.async { onChunk(data) }
            }
        }
        let child = process
        group.notify(queue: .main) { onExit(child.terminationStatus) }
    }

    var isRunning: Bool { process.isRunning }

    func stop() {
        guard isRunning else { return }
        process.terminate()
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { self.forceStop() }
    }

    func forceStop() {
        if isRunning { kill(process.processIdentifier, SIGKILL) }
    }
}

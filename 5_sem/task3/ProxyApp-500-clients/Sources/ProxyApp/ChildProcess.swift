import Darwin
import Foundation

// The output reader runs alongside the child; completion waits for both EOF and exit.
final class ChildProcess {
    private let process = Process()

    init(
        _ executable: String,
        _ arguments: [String],
        in directory: URL,
        terminalOutput: Bool = false,
        onChunk: @escaping (Data) -> Void,
        onExit: @escaping (Int32) -> Void
    ) throws {
        let reader: FileHandle
        let writer: FileHandle
        if terminalOutput {
            // A terminal makes C stdout line-buffered, including after rebuilding proxy.c.
            var master: Int32 = -1
            var slave: Int32 = -1
            guard openpty(&master, &slave, nil, nil, nil) == 0 else {
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
            }
            reader = FileHandle(fileDescriptor: master, closeOnDealloc: true)
            writer = FileHandle(fileDescriptor: slave, closeOnDealloc: true)

            var settings = termios()
            guard tcgetattr(slave, &settings) == 0 else {
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
            }
            cfmakeraw(&settings)
            guard tcsetattr(slave, TCSANOW, &settings) == 0 else {
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
            }
            process.standardOutput = writer
            process.standardError = writer
        } else {
            let pipe = Pipe()
            reader = pipe.fileHandleForReading
            writer = pipe.fileHandleForWriting
            process.standardOutput = pipe
            process.standardError = pipe
        }
        let group = DispatchGroup()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.currentDirectoryURL = directory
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
        writer.closeFile()

        group.enter()
        DispatchQueue.global(qos: .utility).async {
            defer {
                reader.closeFile()
                group.leave()
            }
            var buffer = [UInt8](repeating: 0, count: 4096)
            while true {
                let count = Darwin.read(reader.fileDescriptor, &buffer, buffer.count)
                if count < 0 && errno == EINTR { continue }
                // The pseudoterminal may return EIO when the child closes it.
                if count <= 0 { break }
                let data = Data(buffer.prefix(count))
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

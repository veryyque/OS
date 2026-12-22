import Foundation
import SwiftUI

struct RequestResult: Identifiable {
    let id = UUID()
    let name: String
    var output = "Выполняется…"
    var finished = false
}

@MainActor
final class ProxyModel: ObservableObject {
    private let folder = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent() // ProxyApp target
        .deletingLastPathComponent() // Sources
        .deletingLastPathComponent() // Swift package
        .deletingLastPathComponent() // C proxy and test.py

    @Published var address = "http://example.com/"
    @Published var parallelCount = 3
    @Published var selection: UUID?
    @Published private(set) var requests: [RequestResult] = []
    @Published private(set) var logs = ""
    @Published private(set) var testOutput = ""
    @Published private(set) var status = "Прокси остановлен"
    @Published private(set) var error = ""
    @Published private(set) var hits = 0
    @Published private(set) var misses = 0
    @Published private(set) var ready = false
    @Published private(set) var active = false
    @Published private(set) var testing = false

    private var proxy: ChildProcess?
    private var tests: ChildProcess?
    private var clients: [UUID: ChildProcess] = [:]
    private var cancelledClients: Set<UUID> = []
    private var testsCancelled = false
    private var stopping = false
    private var logLine = Data()
    private var testLine = Data()

    var canStart: Bool { !active && !testing && clients.isEmpty }
    var canStop: Bool { active && !stopping }

    func start() {
        guard canStart else { return }
        error = ""
        logs = ""
        logLine.removeAll()
        hits = 0
        misses = 0
        let binary = folder.appendingPathComponent("proxy").path
        guard FileManager.default.isExecutableFile(atPath: binary) else {
            error = "Файл proxy не найден. Выполни make в папке task3."
            return
        }
        do {
            proxy = try ChildProcess(binary, [], in: folder, terminalOutput: true, onChunk: { [weak self] data in
                self?.readProxyOutput(data)
            }, onExit: { [weak self] code in
                self?.proxyExited(code)
            })
            active = true
            status = "Прокси запускается…"
            let launchedProxy = proxy
            DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in
                guard let self, self.proxy === launchedProxy, self.canStop, !self.ready else { return }
                self.error = "Прокси не подтвердил запуск за 5 секунд. Проверь вкладку «Логи прокси»."
                self.stop()
            }
        } catch {
            self.error = "Ошибка запуска proxy: \(error.localizedDescription)"
        }
    }

    func stop() {
        guard canStop else { return }
        stopping = true
        ready = false
        status = "Прокси останавливается…"
        cancelWork()
        proxy?.stop()
    }

    private func cancelWork() {
        cancelledClients.formUnion(clients.keys)
        for client in clients.values { client.stop() }
        if let tests {
            testsCancelled = true
            tests.stop()
        }
    }

    func shutDown() {
        let children = Array(clients.values) + [tests, proxy].compactMap { $0 }
        for child in children { child.stop() }
        let deadline = ProcessInfo.processInfo.systemUptime + 0.4
        while children.contains(where: \.isRunning), ProcessInfo.processInfo.systemUptime < deadline {
            Thread.sleep(forTimeInterval: 0.02)
        }
        for child in children { child.forceStop() }
    }

    private func readProxyOutput(_ data: Data) {
        let lines = Self.takeLines(data, pending: &logLine)
        for line in lines {
            if line.hasPrefix("CACHE HIT:") { hits += 1 }
            if line.hasPrefix("CACHE MISS:") { misses += 1 }
            if line == "Proxy listening on port 80", !stopping {
                ready = true
                status = "Прокси работает на 127.0.0.1:80"
            }
        }
        if !lines.isEmpty { logs += lines.joined(separator: "\n") + "\n" }
    }

    private func proxyExited(_ code: Int32) {
        if !logLine.isEmpty { logs += String(decoding: logLine, as: UTF8.self) + "\n" }
        let wasStopping = stopping
        cancelWork()
        proxy = nil
        stopping = false
        ready = false
        active = false
        status = "Прокси остановлен"
        guard !wasStopping else { return }
        if logs.localizedCaseInsensitiveContains("address already in use") {
            error = "Порт 80 уже занят. Останови прокси в терминале через Ctrl+C или освободи порт и повтори запуск."
        } else if logs.localizedCaseInsensitiveContains("permission denied") {
            error = "Система запретила открывать порт 80. Подробности есть во вкладке «Логи прокси»."
        } else {
            error = "Прокси завершился с кодом \(code). Подробности есть во вкладке «Логи прокси»."
        }
    }

    func send(count: Int) {
        guard ready else { return }
        let url = address.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let parsed = URLComponents(string: url),
              parsed.scheme?.lowercased() == "http", let host = parsed.host, !host.isEmpty else {
            error = "Введи полный адрес, начинающийся с http://."
            return
        }
        error = ""
        for _ in 0..<count {
            let result = RequestResult(name: "GET \(requests.count + 1) · \(url)")
            requests.append(result)
            if selection == nil || count == 1 { selection = result.id }
            send(url, id: result.id)
        }
    }

    private func send(_ url: String, id: UUID) {
        var output = Data()
        var truncated = false
        let limit = 512 * 1024
        let started = ProcessInfo.processInfo.systemUptime
        do {
            clients[id] = try ChildProcess("/usr/bin/curl", [
                "-q", "-sS", "--include", "--http1.0", "--noproxy", "",
                "-x", "http://127.0.0.1:80", "--globoff", "--max-time", "20",
                "--write-out", "\n\nКод HTTP: %{http_code} · Время curl: %{time_total} с\n",
                "--", url
            ], in: folder, onChunk: { data in
                let remaining = limit - output.count
                truncated = truncated || data.count > remaining
                output.append(data.prefix(remaining))
            }, onExit: { [weak self] code in
                guard let self else { return }
                self.clients[id] = nil
                let cancelled = self.cancelledClients.remove(id) != nil
                let elapsed = ProcessInfo.processInfo.systemUptime - started
                let time = String(format: "%.3f с", elapsed)
                let state = cancelled ? "Отменён" : "Код выхода curl: \(code)"
                let preview = String(decoding: output, as: UTF8.self)
                let suffix = truncated ? "\n[Показаны первые 512 КиБ вывода]" : ""
                self.finishRequest(id, text: "\(state) · \(time)\n\n\(preview)\(suffix)")
            })
        } catch {
            finishRequest(id, text: error.localizedDescription)
        }
    }

    private func finishRequest(_ id: UUID, text: String) {
        guard let index = requests.firstIndex(where: { $0.id == id }) else { return }
        requests[index].output = text
        requests[index].finished = true
        // canStart also depends on whether all cancelled children have exited.
        objectWillChange.send()
    }

    func runTests() {
        guard ready, !testing else { return }
        error = ""
        testOutput = ""
        testLine.removeAll()
        testsCancelled = false
        do {
            tests = try ChildProcess("/usr/bin/env", ["python3", "-u", "test.py"], in: folder,
                onChunk: { [weak self] data in self?.readTestOutput(data) },
                onExit: { [weak self] code in self?.testsExited(code) })
            testing = true
        } catch {
            testOutput = "Ошибка запуска test.py: \(error.localizedDescription)"
        }
    }

    private func readTestOutput(_ data: Data) {
        let lines = Self.takeLines(data, pending: &testLine)
        if !lines.isEmpty { testOutput += lines.joined(separator: "\n") + "\n" }
    }

    private func testsExited(_ code: Int32) {
        if !testLine.isEmpty { testOutput += String(decoding: testLine, as: UTF8.self) + "\n" }
        testOutput += testsCancelled ? "\nТесты остановлены.\n" : "\nКод выхода test.py: \(code)\n"
        tests = nil
        testing = false
    }

    private static func takeLines(_ data: Data, pending: inout Data) -> [String] {
        pending.append(data)
        guard let lastNewline = pending.lastIndex(of: 10) else { return [] }
        let complete = String(decoding: pending[..<lastNewline], as: UTF8.self)
        pending.removeSubrange(...lastNewline)
        return complete.components(separatedBy: "\n")
    }
}

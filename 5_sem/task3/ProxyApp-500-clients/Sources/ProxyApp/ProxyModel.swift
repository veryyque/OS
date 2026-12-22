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
    @Published private(set) var loadTesting = false
    @Published private(set) var loadCompleted = 0
    @Published private(set) var loadSucceeded = 0
    @Published private(set) var loadFailed = 0
    @Published private(set) var loadBytes: Int64 = 0
    @Published private(set) var loadOutput = ""
    @Published private(set) var loadTime = ""
    @Published private(set) var loadReferenceSize: Int64?

    let loadExpectedCount = 500
    private var loadProcess: ChildProcess?
    private var loadLine = Data()
    private var loadCancelled = false
    private var loadStarted = 0.0

    private var proxy: ChildProcess?
    private var tests: ChildProcess?
    private var clients: [UUID: ChildProcess] = [:]
    private var cancelledClients: Set<UUID> = []
    private var testsCancelled = false
    private var stopping = false
    private var logLine = Data()
    private var testLine = Data()

    var canStart: Bool { !active && !testing && !loadTesting && clients.isEmpty }
    var canStop: Bool { active && !stopping }
    var canLoadTest: Bool { ready && !testing && !loadTesting && clients.isEmpty }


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
        stopLoadTest()
        cancelledClients.formUnion(clients.keys)
        for client in clients.values { client.stop() }
        if let tests {
            testsCancelled = true
            tests.stop()
        }
    }

    func shutDown() {
        let children = Array(clients.values) + [loadProcess, tests, proxy].compactMap { $0 }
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
        guard ready, !loadTesting else { return }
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
        guard ready, !testing, !loadTesting else { return }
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


    // One curl process, up to 500 independent HTTP/1.0 transfers through the C proxy.
    // Bodies are discarded instead of being stored in SwiftUI or on disk.
    func runLoadTest() {
        guard canLoadTest else { return }
        let url = address.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let parsed = URLComponents(string: url),
              parsed.scheme?.lowercased() == "http", let host = parsed.host, !host.isEmpty else {
            error = "Введи полный HTTP-адрес файла."
            return
        }

        error = ""
        loadCompleted = 0
        loadSucceeded = 0
        loadFailed = 0
        loadBytes = 0
        loadReferenceSize = nil
        loadTime = ""
        loadOutput = "GET \(url)\n500 параллельных запросов через 127.0.0.1:80\n\n"
        loadLine.removeAll()
        loadCancelled = false
        loadStarted = ProcessInfo.processInfo.systemUptime

        var args = [
            "-q", "--silent", "--show-error", "--fail", "--http1.0",
            "--noproxy", "", "--proxy", "http://127.0.0.1:80", "--globoff",
            "--header", "Connection: close",
            "--connect-timeout", "15", "--max-time", "180",
            "--parallel", "--parallel-immediate", "--parallel-max", "\(loadExpectedCount)",
            "--write-out", "LOAD\t%{http_code}\t%{size_download}\t%{time_starttransfer}\t%{time_total}\t%{exitcode}\n"
        ]
        for _ in 0..<loadExpectedCount {
            args += ["--output", "/dev/null", "--url", url]
        }
        do {
            loadProcess = try ChildProcess("/usr/bin/curl", args, in: folder,
                onChunk: { [weak self] data in self?.readLoadOutput(data) },
                onExit: { [weak self] code in self?.loadExited(code) })
            loadTesting = true
        } catch {
            loadOutput += "Не удалось запустить curl: \(error.localizedDescription)\n"
        }
    }

    func stopLoadTest() {
        guard loadTesting, !loadCancelled else { return }
        loadCancelled = true
        loadProcess?.stop()
    }

    private func readLoadOutput(_ data: Data) {
        let lines = Self.takeLines(data, pending: &loadLine)
        for line in lines where !line.isEmpty {
            handleLoadLine(line)
        }
    }

    private func handleLoadLine(_ line: String) {
        let parts = line.components(separatedBy: "\t")
        guard parts.count == 6, parts[0] == "LOAD",
              let status = Int(parts[1]), let bytes = Int64(parts[2]),
              let exitCode = Int(parts[5]) else {
            loadOutput += line + "\n"
            return
        }
        loadCompleted += 1
        loadBytes += bytes
        let valid = exitCode == 0 && status == 200 && bytes > 0
        if valid && loadReferenceSize == nil {
            loadReferenceSize = bytes
        }
        let ok = valid && bytes == loadReferenceSize
        if ok { loadSucceeded += 1 } else { loadFailed += 1 }
        loadOutput += "#\(loadCompleted) · HTTP \(status) · \(bytes) B · первый байт \(parts[3]) с · всё \(parts[4]) с · curl \(exitCode) · \(ok ? "OK" : "FAIL")\n"
    }

    private func loadExited(_ code: Int32) {
        if !loadLine.isEmpty {
            handleLoadLine(String(decoding: loadLine, as: UTF8.self))
            loadLine.removeAll()
        }
        let elapsed = ProcessInfo.processInfo.systemUptime - loadStarted
        loadTime = String(format: "%.2f с", elapsed)
        let missing = max(0, loadExpectedCount - loadCompleted)
        loadOutput += "\n"
        if loadCancelled {
            loadOutput += "Тест остановлен. Не завершено: \(missing).\n"
        } else {
            loadOutput += "Не завершено: \(missing). Код процесса curl: \(code).\n"
            if loadSucceeded == loadExpectedCount && code == 0 {
                loadOutput += "Все 500 ответов: HTTP 200, одинаковый размер, без ошибок curl.\n"
            } else {
                loadOutput += "Не все запросы успешно завершились.\n"
            }
        }
        loadOutput += "Всего времени: \(loadTime)\n"
        loadProcess = nil
        loadTesting = false
    }

    private static func takeLines(_ data: Data, pending: inout Data) -> [String] {
        pending.append(data)
        guard let lastNewline = pending.lastIndex(of: 10) else { return [] }
        let complete = String(decoding: pending[..<lastNewline], as: UTF8.self)
        pending.removeSubrange(...lastNewline)
        return complete.components(separatedBy: "\n")
    }
}

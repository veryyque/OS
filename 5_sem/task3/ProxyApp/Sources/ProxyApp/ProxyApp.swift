import AppKit
import SwiftUI

@main
struct ProxyApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate

    var body: some Scene {
        WindowGroup("HTTP/1.0 Proxy") {
            ProxyView(model: delegate.model)
                .frame(minWidth: 720, minHeight: 470)
        }
        .defaultSize(width: 900, height: 600)
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let model = ProxyModel()

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        true
    }

    func applicationWillTerminate(_ notification: Notification) {
        model.shutDown()
    }
}

struct ProxyView: View {
    @ObservedObject var model: ProxyModel
    @State private var tab = "requests"

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Label(model.status, systemImage: model.ready ? "checkmark.circle.fill" : "circle")
                    .foregroundStyle(model.ready ? Color.green : Color.secondary)
                Spacer()
                Text("CACHE HIT  \(model.hits)")
                Text("CACHE MISS  \(model.misses)")
                Button("Старт", action: model.start)
                    .disabled(!model.canStart)
                Button("Стоп", action: model.stop)
                    .disabled(!model.canStop)
            }
            if !model.error.isEmpty {
                Label(model.error, systemImage: "exclamationmark.circle")
                    .foregroundStyle(.red)
            }
            HStack {
                TextField("http://example.com/", text: $model.address)
                    .onSubmit { send(1) }
                Button("GET") { send(1) }
                    .disabled(!model.ready)
                Stepper(value: $model.parallelCount, in: 2...10) {
                    Text("\(model.parallelCount) запросов").monospacedDigit()
                }
                .fixedSize()
                Button("Параллельно") { send(model.parallelCount) }
                    .disabled(!model.ready)
            }
            TabView(selection: $tab) {
                responses
                    .tabItem { Text("Ответы") }
                    .tag("requests")
                Console(text: model.logs, follow: true)
                    .tabItem { Text("Логи прокси") }
                    .tag("logs")
                VStack(alignment: .leading) {
                    HStack {
                        Button("Запустить test.py", action: model.runTests)
                            .disabled(!model.ready || model.testing)
                        if model.testing {
                            ProgressView().controlSize(.small)
                            Text("Тесты выполняются…").foregroundStyle(.secondary)
                        }
                    }
                    Console(text: model.testOutput, follow: true)
                }
                .padding(8)
                .tabItem { Text("Тесты") }
                .tag("tests")
            }
        }
        .padding(16)
    }

    private var responses: some View {
        HSplitView {
            List(model.requests, selection: $model.selection) { result in
                Label(result.name, systemImage: result.finished ? "doc.text" : "clock")
                    .lineLimit(1)
                    .help(result.name)
                    .tag(result.id)
            }
            .frame(minWidth: 190, idealWidth: 240)
            if let result = model.requests.first(where: { $0.id == model.selection }) {
                Console(text: result.output).id(result.id)
                    .frame(minWidth: 300)
            } else {
                Text("Отправь GET-запрос, чтобы увидеть ответ")
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }

    private func send(_ count: Int) {
        model.send(count: count)
        tab = "requests"
    }
}

private struct Console: View {
    let text: String
    var follow = false

    var body: some View {
        ScrollViewReader { reader in
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    Text(verbatim: text)
                        .font(.system(.body, design: .monospaced))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Color.clear.frame(height: 1).id("end")
                }
                .padding(10)
            }
            .onAppear { if follow { reader.scrollTo("end", anchor: .bottom) } }
            .onChange(of: text) { _ in
                if follow { reader.scrollTo("end", anchor: .bottom) }
            }
        }
    }
}

import AppKit
import PDFCleanCore
import PDFKit
import SwiftUI
import UniformTypeIdentifiers

@MainActor
final class DocumentItem: ObservableObject, Identifiable {
    enum State { case loading, ready, failed(String) }

    let id = UUID()
    let url: URL
    @Published var state = State.loading
    @Published var original: PDFDocument?
    @Published var cleaned: PDFDocument?
    @Published var candidates: [Candidate] = []
    @Published var chosen: Set<String> = []
    @Published var page = 0
    @Published var savedURL: URL?
    @Published var notice: String?
    @Published var isWorking = false
    private(set) var core: WatermarkDocument?
    private var generation = 0

    init(url: URL) { self.url = url }

    var pageCount: Int { original?.pageCount ?? 0 }
    var selection: [Candidate] { candidates.filter { chosen.contains($0.id) } }
    var canSave: Bool { !chosen.isEmpty && core != nil }

    func load() async {
        let url = url
        do {
            let (core, data) = try await Task.detached(priority: .userInitiated) {
                let data = try Data(contentsOf: url)
                return (try WatermarkDocument(data: data), data)
            }.value
            self.core = core
            original = PDFDocument(data: data)
            candidates = core.candidates
            chosen = Set(core.candidates.filter(\.isLikely).map(\.id))
            page = selection.first?.pages.first ?? 0
            state = .ready
            await refresh()
        } catch {
            state = .failed(error.localizedDescription)
        }
    }

    func toggle(_ c: Candidate) {
        if chosen.remove(c.id) == nil { chosen.insert(c.id) }
        savedURL = nil
        Task { await refresh() }
    }

    func pick(at point: CGPoint) {
        guard let core else { return }
        guard let c = core.candidate(at: point, page: page) else {
            notice = core.scannedPages.contains(page)
                ? "Esta página es una sola imagen: la marca no se puede separar."
                : "Ahí no hay ningún elemento que se pueda quitar."
            return
        }
        notice = nil
        if !candidates.contains(where: { $0.id == c.id }) { candidates.append(c) }
        toggle(c)
    }

    private func refresh() async {
        guard let core else { return }
        generation += 1
        let mine = generation, selection = selection
        isWorking = true
        let result = await Task.detached(priority: .userInitiated) { Result { try core.cleaned(removing: selection) } }.value
        guard mine == generation else { return }
        isWorking = false
        switch result {
        case .success(let data): cleaned = PDFDocument(data: data)
        case .failure(let e): cleaned = nil; notice = e.localizedDescription
        }
    }

    /// Saves next to the original without ever replacing a file.
    func save() async throws {
        guard let core else { return }
        let selection = selection, source = url
        savedURL = try await Task.detached(priority: .userInitiated) {
            let data = try core.cleaned(removing: selection)
            let base = source.deletingPathExtension().lastPathComponent, dir = source.deletingLastPathComponent()
            var n = 1
            while true {
                let target = dir.appendingPathComponent("\(base) (sin marca\(n > 1 ? " \(n)" : "")).pdf")
                do {
                    try data.write(to: target, options: .withoutOverwriting)
                    return target
                } catch CocoaError.fileWriteFileExists {
                    n += 1
                }
            }
        }.value
    }
}

@MainActor
final class AppModel: ObservableObject {
    @Published var items: [DocumentItem] = []
    @Published var current: UUID?
    @Published var error: String?

    var item: DocumentItem? { items.first { $0.id == current } }

    func open(_ urls: [URL]) {
        for url in urls where url.pathExtension.lowercased() == "pdf" {
            if let known = items.first(where: { $0.url == url }) { current = known.id; continue }
            let item = DocumentItem(url: url)
            items.append(item)
            if current == nil || urls.count == 1 { current = item.id }
            Task { await item.load() }
        }
    }

    func choose() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.pdf]
        panel.allowsMultipleSelection = true
        if panel.runModal() == .OK { open(panel.urls) }
    }

    func close(_ item: DocumentItem) {
        items.removeAll { $0.id == item.id }
        if current == item.id { current = items.first?.id }
    }

    func save(_ list: [DocumentItem]) {
        Task {
            var failures: [String] = []
            for item in list where item.canSave && item.savedURL == nil {
                do { try await item.save() } catch { failures.append("\(item.url.lastPathComponent): \(error.localizedDescription)") }
            }
            if !failures.isEmpty { error = failures.joined(separator: "\n") }
        }
    }
}

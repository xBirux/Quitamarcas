import PDFCleanCore
import SwiftUI

@main
struct QuitamarcasApp: App {
    @StateObject private var model = AppModel()

    var body: some Scene {
        Window("Quitamarcas", id: "main") {
            ContentView()
                .environmentObject(model)
                .frame(minWidth: 960, minHeight: 600)
                .onOpenURL { model.open([$0]) }
        }
        .defaultSize(width: 1240, height: 780)
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("Abrir…") { model.choose() }.keyboardShortcut("o")
            }
            CommandGroup(replacing: .saveItem) {
                Button("Guardar copia") { model.item.map { model.save([$0]) } }.keyboardShortcut("s")
            }
        }
    }
}

struct ContentView: View {
    @EnvironmentObject var model: AppModel
    @State private var targeted = false

    var body: some View {
        NavigationSplitView {
            List(selection: $model.current) {
                ForEach(model.items) { item in
                    FileRow(item: item).tag(item.id)
                        .contextMenu { Button("Quitar de la lista") { model.close(item) } }
                }
            }
            .navigationSplitViewColumnWidth(min: 190, ideal: 230)
        } detail: {
            if let item = model.item {
                DocumentView(item: item).id(item.id)
            } else {
                ContentUnavailableView {
                    Label("Arrastra aquí tus PDF", systemImage: "doc.badge.arrow.up")
                } description: {
                    Text("Los archivos no salen de este Mac y el original no se modifica.")
                } actions: {
                    Button("Abrir PDF…") { model.choose() }
                }
            }
        }
        .toolbar {
            ToolbarItem { Button("Abrir", systemImage: "plus") { model.choose() }.help("Abrir PDF") }
            if model.items.count > 1 {
                ToolbarItem { Button("Guardar todas") { model.save(model.items) }.help("Guarda una copia de cada PDF que tenga marcas elegidas") }
            }
        }
        .dropDestination(for: URL.self) { urls, _ in model.open(urls); return true } isTargeted: { targeted = $0 }
        .overlay { if targeted { RoundedRectangle(cornerRadius: 10).strokeBorder(Color.accentColor, lineWidth: 4).allowsHitTesting(false) } }
        .alert("No se ha podido guardar", isPresented: Binding(get: { model.error != nil }, set: { if !$0 { model.error = nil } })) {
            Button("Aceptar") {}
        } message: { Text(model.error ?? "") }
    }
}

struct FileRow: View {
    @ObservedObject var item: DocumentItem

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(item.url.lastPathComponent).lineLimit(1).truncationMode(.middle)
            Text(status).font(.caption).foregroundStyle(.secondary)
        }
        .help(item.url.path)
    }

    private var status: String {
        switch item.state {
        case .loading: return "Analizando…"
        case .failed: return "No se puede abrir"
        case .ready:
            if item.savedURL != nil { return "Copia guardada" }
            switch item.chosen.count {
            case 0: return "Sin marcas elegidas"
            case 1: return "1 marca elegida"
            default: return "\(item.chosen.count) marcas elegidas"
            }
        }
    }
}

struct DocumentView: View {
    @EnvironmentObject var model: AppModel
    @ObservedObject var item: DocumentItem

    var body: some View {
        switch item.state {
        case .loading: ProgressView("Analizando…").frame(maxWidth: .infinity, maxHeight: .infinity)
        case .failed(let message): ContentUnavailableView("No se puede abrir", systemImage: "exclamationmark.triangle", description: Text(message))
        case .ready:
            HStack(spacing: 0) {
                VStack(spacing: 0) {
                    HStack(spacing: 1) {
                        column("Antes", PageView(document: item.original, page: item.page, outlines: outlines) { item.pick(at: $0) })
                        column("Después", PageView(document: item.cleaned, page: item.page))
                    }
                    Divider()
                    pager
                }
                Divider()
                panel.frame(width: 270)
            }
        }
    }

    private var outlines: [[CGPoint]] { item.selection.flatMap { $0.outlines[item.page] ?? [] } }

    private func column(_ title: String, _ view: PageView) -> some View {
        VStack(spacing: 0) {
            Text(title).font(.headline).padding(.vertical, 6)
            view
        }
    }

    private var pager: some View {
        HStack {
            Button("Página anterior", systemImage: "chevron.left") { item.page -= 1 }
                .disabled(item.page == 0).keyboardShortcut(.leftArrow, modifiers: .command)
            Text("Página \(item.page + 1) de \(item.pageCount)").monospacedDigit()
            Button("Página siguiente", systemImage: "chevron.right") { item.page += 1 }
                .disabled(item.page + 1 >= item.pageCount).keyboardShortcut(.rightArrow, modifiers: .command)
        }
        .labelStyle(.iconOnly).padding(8)
    }

    private var panel: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Qué se va a quitar").font(.headline)
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    if item.candidates.isEmpty { Text("No se ha detectado ninguna marca.").foregroundStyle(.secondary) }
                    ForEach(item.candidates) { c in
                        Toggle(isOn: Binding(get: { item.chosen.contains(c.id) }, set: { _ in item.toggle(c) })) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(title(c)).lineLimit(2)
                                Text(details(c)).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                                if !c.pages.contains(item.page) {
                                    Button("Ver en la página \(c.pages[0] + 1)") { item.page = c.pages[0] }.buttonStyle(.link).font(.caption)
                                }
                            }
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            Text("¿Falta algo? Haz clic en la marca en la página «Antes».").font(.caption).foregroundStyle(.secondary)
            if let n = item.notice { note(n) }
            if let core = item.core {
                if !core.scannedPages.isEmpty {
                    note(core.scannedPages.count == 1
                         ? "La página \(core.scannedPages[0] + 1) es una sola imagen. Si tiene una marca, no se puede quitar."
                         : "\(core.scannedPages.count) páginas son una sola imagen. Si tienen una marca, no se puede quitar.")
                }
                if core.isSigned { note("El PDF está firmado. La firma dejará de ser válida en la copia.") }
            }
            Divider()
            if let url = item.savedURL {
                Text("Guardado como «\(url.lastPathComponent)»").font(.caption)
                Button("Mostrar en el Finder") { NSWorkspace.shared.activateFileViewerSelecting([url]) }
            } else {
                Button { model.save([item]) } label: { Text("Guardar copia").frame(maxWidth: .infinity) }
                    .buttonStyle(.borderedProminent).controlSize(.large).disabled(!item.canSave || item.isWorking)
            }
        }
        .padding(14)
    }

    private func note(_ s: String) -> some View {
        Label(s, systemImage: "info.circle").font(.caption).fixedSize(horizontal: false, vertical: true)
    }

    private func title(_ c: Candidate) -> String {
        if !c.text.isEmpty { return "«\(c.text)»" }
        switch c.kind {
        case .image: return "Imagen"
        case .path: return "Dibujo"
        case .annotation: return "Sello o anotación"
        case .form, .text: return "Elemento gráfico"
        }
    }

    private func details(_ c: Candidate) -> String {
        c.reasons.isEmpty ? (c.pages.count == 1 ? "En la página \(c.pages[0] + 1)" : "En \(c.pages.count) páginas") : c.reasons.joined(separator: ". ") + "."
    }
}

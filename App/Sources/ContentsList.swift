import Quartz
import SwiftUI
import UniformTypeIdentifiers
import WalnutCore

/// The archive's files and folders, like Finder's list view. AppKit, because
/// SwiftUI's lists can't drag out several files that don't exist yet.
struct ContentsList: NSViewRepresentable {
    let browser: ArchiveBrowser
    let catalog: ArchiveCatalog
    /// Shown as a flat list instead of the tree.
    let matches: [ArchiveNode]?

    func makeCoordinator() -> Coordinator { Coordinator(browser: browser, root: catalog.root) }

    func makeNSView(context: Context) -> NSScrollView {
        let outline = context.coordinator.makeOutline()
        let scroll = NSScrollView()
        scroll.documentView = outline
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        context.coordinator.showFirstLevel()
        return scroll
    }

    func updateNSView(_ view: NSScrollView, context: Context) { context.coordinator.show(matches) }

    @MainActor
    final class Coordinator: NSObject, NSOutlineViewDataSource, NSOutlineViewDelegate {
        fileprivate let browser: ArchiveBrowser
        private let root: ArchiveNode
        private(set) weak var outline: ContentsOutline?
        private var matches: [ArchiveNode]?
        /// Sorting is only done for folders that are open.
        private var sorted: [ObjectIdentifier: [ArchiveNode]] = [:]
        private var sortedMatches: [ArchiveNode]?
        private var icons: [String: NSImage] = [:]
        private var openFolders: [Any] = []
        private var promises: [FilePromise] = []
        fileprivate var previewFile: URL?

        init(browser: ArchiveBrowser, root: ArchiveNode) {
            self.browser = browser
            self.root = root
        }

        func makeOutline() -> ContentsOutline {
            let outline = ContentsOutline()
            for (id, title, width, minimum) in [("name", "Name", 300.0, 160.0), ("size", "Size", 90, 70), ("modified", "Date Modified", 160, 110)] {
                let column = NSTableColumn(identifier: .init(id))
                column.title = title
                column.width = width
                column.minWidth = minimum
                column.sortDescriptorPrototype = NSSortDescriptor(key: id, ascending: id == "name")
                if id == "size" { column.headerCell.alignment = .right }
                outline.addTableColumn(column)
            }
            outline.outlineTableColumn = outline.tableColumns[0]
            outline.columnAutoresizingStyle = .firstColumnOnlyAutoresizingStyle
            outline.allowsMultipleSelection = true
            outline.usesAlternatingRowBackgroundColors = true
            outline.rowHeight = 22
            outline.style = .fullWidth
            outline.sortDescriptors = [NSSortDescriptor(key: "name", ascending: true)]
            outline.dataSource = self
            outline.delegate = self
            outline.target = self
            outline.doubleAction = #selector(doubleClicked)
            outline.setDraggingSourceOperationMask(.copy, forLocal: false)
            outline.setDraggingSourceOperationMask([], forLocal: true)
            outline.setAccessibilityLabel("Contents of \(browser.name)")
            outline.contents = self
            let menu = NSMenu()
            menu.delegate = self
            outline.menu = menu
            self.outline = outline
            outline.reloadData()
            return outline
        }

        /// Most archives hold a single folder. Save the user a click.
        func showFirstLevel() {
            if root.children.count == 1, root.children[0].kind == .folder { outline?.expandItem(root.children[0]) }
        }

        func show(_ new: [ArchiveNode]?) {
            let same = matches == nil ? new == nil : new.map { $0.count == matches!.count && zip($0, matches!).allSatisfy { $0 === $1 } } ?? false
            guard !same, let outline else { return }
            // Searching closes all folders, so open them again afterwards.
            if matches == nil {
                openFolders = (0..<outline.numberOfRows).compactMap { outline.item(atRow: $0) }.filter(outline.isItemExpanded)
            }
            let chosen = selectedNodes
            matches = new
            sortedMatches = nil
            outline.reloadData()
            if new == nil { openFolders.forEach { outline.expandItem($0) } }
            outline.scrollRowToVisible(0)
            select(chosen)
        }

        // MARK: Rows

        private func children(of item: Any?) -> [ArchiveNode] {
            if item == nil, let matches {
                if let sortedMatches { return sortedMatches }
                let result = sort(matches)
                sortedMatches = result
                return result
            }
            let node = item as? ArchiveNode ?? root
            if let found = sorted[ObjectIdentifier(node)] { return found }
            let result = sort(node.children)
            sorted[ObjectIdentifier(node)] = result
            return result
        }

        /// Folders first, whatever the order.
        private func sort(_ nodes: [ArchiveNode]) -> [ArchiveNode] {
            let order = outline?.sortDescriptors.first
            let ascending = order?.ascending ?? true
            func byName(_ a: ArchiveNode, _ b: ArchiveNode) -> ComparisonResult { a.name.localizedStandardCompare(b.name) }
            return nodes.sorted { a, b in
                if (a.kind == .folder) != (b.kind == .folder) { return a.kind == .folder }
                switch order?.key {
                case "size" where a.size != b.size: return (a.size < b.size) == ascending
                case "modified" where a.modified != b.modified:
                    return ((a.modified ?? .distantPast) < (b.modified ?? .distantPast)) == ascending
                case "name": return byName(a, b) == (ascending ? .orderedAscending : .orderedDescending)
                default: return byName(a, b) == .orderedAscending
                }
            }
        }

        func outlineView(_ outline: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int { children(of: item).count }
        func outlineView(_ outline: NSOutlineView, child index: Int, ofItem item: Any?) -> Any { children(of: item)[index] }
        func outlineView(_ outline: NSOutlineView, isItemExpandable item: Any) -> Bool {
            guard matches == nil, let node = item as? ArchiveNode else { return false }
            return !node.children.isEmpty
        }

        func outlineView(_ outline: NSOutlineView, sortDescriptorsDidChange old: [NSSortDescriptor]) {
            let chosen = selectedNodes
            sorted = [:]
            sortedMatches = nil
            outline.reloadData()
            select(chosen)
        }

        /// After a reload. Ones that aren't shown any more must not stay
        /// selected, or the user would extract something they can't see.
        private func select(_ nodes: [ArchiveNode]) {
            guard let outline else { return }
            outline.selectRowIndexes(IndexSet(nodes.map { outline.row(forItem: $0) }.filter { $0 >= 0 }), byExtendingSelection: false)
            selectionChanged()
        }

        func outlineView(_ outline: NSOutlineView, typeSelectStringFor column: NSTableColumn?, item: Any) -> String? {
            column?.identifier.rawValue == "name" ? (item as? ArchiveNode)?.name : nil
        }

        func outlineView(_ outline: NSOutlineView, viewFor column: NSTableColumn?, item: Any) -> NSView? {
            guard let column, let node = item as? ArchiveNode else { return nil }
            let cell = outline.makeView(withIdentifier: column.identifier, owner: nil) as? NSTableCellView ?? Self.makeCell(column.identifier)
            switch column.identifier.rawValue {
            case "name":
                cell.imageView?.image = icon(for: node)
                cell.textField?.attributedStringValue = title(for: node)
                cell.toolTip = node.path.joined(separator: "/")
            case "size":
                cell.textField?.stringValue = node.kind == .file || node.kind == .folder ? BrowserView.size(node.size) : "—"
            default:
                cell.textField?.stringValue = node.modified.map { Self.dates.string(from: $0) } ?? "—"
            }
            return cell
        }

        private static let dates: DateFormatter = {
            let formatter = DateFormatter()
            formatter.dateStyle = .medium
            formatter.timeStyle = .short
            return formatter
        }()

        private func title(for node: ArchiveNode) -> NSAttributedString {
            let text = NSMutableAttributedString(string: node.name)
            func add(_ note: String) {
                text.append(NSAttributedString(string: "  " + note, attributes: [.foregroundColor: NSColor.secondaryLabelColor]))
            }
            if node.kind == .link { add("link") }
            if node.isEncrypted { add("locked") }
            // Search results come from everywhere, so say where.
            if matches != nil, node.path.count > 1 { add("in " + node.path.dropLast().joined(separator: "/")) }
            return text
        }

        private func icon(for node: ArchiveNode) -> NSImage {
            let suffix = (node.name as NSString).pathExtension.lowercased()
            let isFolder = node.kind == .folder && suffix != "app"
            let key = isFolder ? "/" : node.kind == .link ? "@" : suffix
            if let icon = icons[key] { return icon }
            let type: UTType = isFolder ? .folder : node.kind == .link ? .symbolicLink
                : node.kind == .folder ? .applicationBundle : UTType(filenameExtension: suffix) ?? .data
            let icon = NSWorkspace.shared.icon(for: type)
            icons[key] = icon
            return icon
        }

        private static func makeCell(_ id: NSUserInterfaceItemIdentifier) -> NSTableCellView {
            let cell = RowCell()
            cell.identifier = id
            let text = RowLabel(labelWithString: "")
            text.lineBreakMode = .byTruncatingMiddle
            text.translatesAutoresizingMaskIntoConstraints = false
            cell.addSubview(text)
            cell.textField = text
            var leading = cell.leadingAnchor
            if id.rawValue == "name" {
                let image = RowImage()
                image.translatesAutoresizingMaskIntoConstraints = false
                image.setAccessibilityElement(false)
                cell.addSubview(image)
                cell.imageView = image
                NSLayoutConstraint.activate([
                    image.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 2),
                    image.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
                    image.widthAnchor.constraint(equalToConstant: 16), image.heightAnchor.constraint(equalToConstant: 16),
                ])
                leading = image.trailingAnchor
            } else {
                text.textColor = .secondaryLabelColor
                if id.rawValue == "size" {
                    text.alignment = .right
                    text.font = .monospacedDigitSystemFont(ofSize: NSFont.systemFontSize, weight: .regular)
                }
            }
            NSLayoutConstraint.activate([
                text.leadingAnchor.constraint(equalTo: leading, constant: id.rawValue == "name" ? 6 : 2),
                text.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -2),
                text.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
            ])
            return cell
        }

        // MARK: Selecting and opening

        private var selectedNodes: [ArchiveNode] {
            guard let outline else { return [] }
            return outline.selectedRowIndexes.compactMap { outline.item(atRow: $0) as? ArchiveNode }
        }

        func outlineViewSelectionDidChange(_ notification: Notification) { selectionChanged() }

        private func selectionChanged() {
            let nodes = selectedNodes
            // Not while SwiftUI may be in the middle of an update.
            DispatchQueue.main.async { [self] in
                browser.selected = nodes
                if outline?.isShowingPreview == true { updatePreview() }
            }
        }

        @objc private func doubleClicked() {
            guard let outline, let node = outline.item(atRow: outline.clickedRow) as? ArchiveNode else { return }
            if outline.isExpandable(node) {
                if outline.isItemExpanded(node) { outline.animator().collapseItem(node) } else { outline.animator().expandItem(node) }
            } else if node.kind == .file {
                showPreview(of: node)
            }
        }

        // MARK: Quick Look

        /// Space, as in Finder.
        func togglePreview() {
            if outline?.isShowingPreview == true { QLPreviewPanel.shared().orderOut(nil) } else if let node = selectedNodes.first { showPreview(of: node) }
        }

        func showPreview(of node: ArchiveNode) {
            Task {
                guard let file = await browser.preview(node), let outline, outline.window?.isVisible == true else { return }
                previewFile = file
                outline.window?.makeFirstResponder(outline)
                if outline.isShowingPreview { QLPreviewPanel.shared().reloadData() } else { QLPreviewPanel.shared().makeKeyAndOrderFront(nil) }
            }
        }

        /// The selection moved while a preview was open.
        private func updatePreview() {
            guard let node = selectedNodes.first, node.kind == .file else {
                previewFile = nil
                QLPreviewPanel.shared().reloadData()
                return
            }
            showPreview(of: node)
        }

        // MARK: Dragging out

        func outlineView(_ outline: NSOutlineView, pasteboardWriterForItem item: Any) -> NSPasteboardWriting? {
            guard let node = item as? ArchiveNode, node.kind == .file || node.kind == .folder else { return nil }
            // It already comes along with its folder.
            let chosen = selectedNodes
            if chosen.contains(where: { $0 === node }),
               chosen.contains(where: { $0.kind == .folder && $0 !== node && node.path.starts(with: $0.path) }) { return nil }
            let promise = FilePromise(node)
            promises.append(promise)
            return promise.makeProvider()
        }

        func outlineView(_ outline: NSOutlineView, draggingSession: NSDraggingSession, willBeginAt point: NSPoint, forItems items: [Any]) {
            let session = DragSession(promises.map(\.node), from: browser)
            promises.forEach { $0.session = session }
            promises = []
        }
    }
}

extension ContentsList.Coordinator: NSMenuDelegate {
    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        guard let outline, outline.clickedRow >= 0 else { return }
        // As in Finder, a right-click outside the selection moves it there.
        if !outline.selectedRowIndexes.contains(outline.clickedRow) {
            outline.selectRowIndexes([outline.clickedRow], byExtendingSelection: false)
        }
        if (outline.item(atRow: outline.clickedRow) as? ArchiveNode)?.kind == .file {
            menu.addItem(withTitle: "Quick Look", action: #selector(quickLook), keyEquivalent: "").target = self
        }
        menu.addItem(withTitle: "Extract…", action: #selector(extract), keyEquivalent: "").target = self
    }

    @objc private func quickLook() {
        if let node = outline?.item(atRow: outline?.clickedRow ?? -1) as? ArchiveNode { showPreview(of: node) }
    }

    @objc private func extract() {
        // The selection reaches the browser a moment later.
        DispatchQueue.main.async { [self] in BrowserView.saveSelected(in: browser) }
    }
}

extension ContentsList.Coordinator: QLPreviewPanelDataSource, QLPreviewPanelDelegate {
    nonisolated func numberOfPreviewItems(in panel: QLPreviewPanel!) -> Int { MainActor.assumeIsolated { previewFile == nil ? 0 : 1 } }
    nonisolated func previewPanel(_ panel: QLPreviewPanel!, previewItemAt index: Int) -> QLPreviewItem! {
        MainActor.assumeIsolated { previewFile as NSURL? }
    }

    /// Arrow keys go on moving through the list.
    nonisolated func previewPanel(_ panel: QLPreviewPanel!, handle event: NSEvent!) -> Bool {
        MainActor.assumeIsolated {
            guard event.type == .keyDown, [125, 126].contains(event.keyCode) else { return false }
            outline?.keyDown(with: event)
            return true
        }
    }
}

final class ContentsOutline: NSOutlineView {
    weak var contents: ContentsList.Coordinator?

    /// Lets the user drag straight from a window that's behind Finder. A mere
    /// click there only brings it forward, and leaves the selection alone.
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    /// Arrow keys and Space work without a click first.
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        DispatchQueue.main.async { [weak self] in
            guard let self, let window = self.window else { return }
            window.initialFirstResponder = self
            window.makeFirstResponder(self)
        }
    }

    override func keyDown(with event: NSEvent) {
        if event.charactersIgnoringModifiers == " " { contents?.togglePreview() } else { super.keyDown(with: event) }
    }

    var isShowingPreview: Bool {
        QLPreviewPanel.sharedPreviewPanelExists() && QLPreviewPanel.shared().isVisible && QLPreviewPanel.shared().dataSource === contents
    }

    override func acceptsPreviewPanelControl(_ panel: QLPreviewPanel!) -> Bool { true }
    override func beginPreviewPanelControl(_ panel: QLPreviewPanel!) {
        panel.dataSource = contents
        panel.delegate = contents
    }
    override func endPreviewPanelControl(_ panel: QLPreviewPanel!) {
        panel.dataSource = nil
        panel.delegate = nil
    }
}

// The window asks whatever is under the pointer, which is usually one of these.
private final class RowCell: NSTableCellView {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}
private final class RowLabel: NSTextField {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}
private final class RowImage: NSImageView {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

/// A file that is only taken out of the archive once it's dropped somewhere.
final class FilePromise: NSObject, NSFilePromiseProviderDelegate {
    let node: ArchiveNode
    /// Shared by everything that is dragged together.
    var session: DragSession?
    private static let queue: OperationQueue = {
        let queue = OperationQueue()
        queue.qualityOfService = .userInitiated
        return queue
    }()

    init(_ node: ArchiveNode) { self.node = node }

    func makeProvider() -> NSFilePromiseProvider {
        let type = UTType(filenameExtension: (node.name as NSString).pathExtension) ?? .data
        let provider = NSFilePromiseProvider(
            fileType: (node.kind == .folder ? .folder : type.conforms(to: .data) ? type : .data).identifier, delegate: self)
        // The provider doesn't keep its delegate alive by itself.
        provider.userInfo = self
        return provider
    }

    func filePromiseProvider(_ provider: NSFilePromiseProvider, fileNameForType type: String) -> String { node.name }
    func operationQueue(for provider: NSFilePromiseProvider) -> OperationQueue { Self.queue }

    func filePromiseProvider(_ provider: NSFilePromiseProvider, writePromiseTo url: URL, completionHandler done: @escaping (Error?) -> Void) {
        Task { @MainActor in
            guard let session else { return done(CocoaError(.userCancelled)) }
            do {
                try await session.save(node, to: url)
                done(nil)
            } catch { done(error) }
        }
    }
}

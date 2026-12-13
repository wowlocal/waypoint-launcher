import AppKit
import WaypointCore

/// The library window: installed games with Play and Update, games being
/// installed, the Battle.net account games launch as (in the subtitle; a
/// toolbar menu switches it), Available Games to install more, and
/// Waypoint's own update status in a banner when it has something to say.
/// The list runs under the toolbar, as the system's own lists do.
@MainActor
final class LibraryViewController: NSViewController, NSTableViewDataSource, NSTableViewDelegate, NSToolbarDelegate {
    private enum Row {
        case game(GameRowState)
        case installable(InstallableRowState)
        case availableHeader(count: Int, expanded: Bool)
        /// Located older Windows WoW releases, kept apart from Blizzard's own games.
        case legacyHeader(count: Int, expanded: Bool)
        /// `key`: the uid its install would have.
        case available(InstallableProduct, key: String, picture: URL?, icon: URL?)

        /// The same for a game while it is offered, being installed and
        /// installed, so its row moves from one place to the next rather
        /// than one row going and another appearing.
        var id: String {
            switch self {
            case .game(let row): "title \(row.game.id)"
            case .installable(let row): "title \(row.uid)"
            case .availableHeader: "available header"
            case .legacyHeader: "legacy header"
            case .available(_, let key, _, _): "title \(key)"
            }
        }

        /// The installed game, if the row shows one.
        var game: Game? {
            if case .game(let row) = self { row.game } else { nil }
        }

        /// Which kind of cell shows the row.
        var kind: Int {
            switch self {
            case .game: 0
            case .installable: 1
            case .availableHeader, .legacyHeader: 2
            case .available: 3
            }
        }

        var hasBanner: Bool {
            switch self {
            case .game(let row): row.banner != nil
            case .installable(let row): row.picture != nil
            case .availableHeader, .legacyHeader, .available: false
            }
        }

        /// A game's or an install's row: the ones with a hairline between them.
        var isGame: Bool {
            switch self {
            case .game, .installable: true
            case .availableHeader, .legacyHeader, .available: false
            }
        }

        /// What changes a row's height: these optional views, and an error,
        /// which may take a second line. Other labels are single-line.
        var layout: (edition: Bool, progress: Bool, error: Bool) {
            switch self {
            case .game(let row):
                let progress: Bool = switch row.phase {
                case .preparingWindows(let update): update != nil
                case .updating, .pausing, .paused: true
                default: false
                }
                let error = if case .failed = row.phase { true } else { false }
                return (row.showsEdition, progress, error)
            case .installable(let row):
                if case .failed = row.phase { return (false, false, true) }
                if case .uninstalling = row.phase { return (false, false, false) }
                return (false, true, false)
            case .availableHeader, .legacyHeader, .available:
                return (false, false, false)
            }
        }
    }

    private let model: AppModel
    private let appUpdater: AppUpdater
    private var rows: [Row] = []
    /// A game dropped in the list, until its drag ends: its uid, and that
    /// of the game it goes before (nil: last).
    private var dropped: (uid: String, before: String?)?

    private let table = LibraryTable()
    private let scrollView = NSScrollView()
    private let updateBanner = NSView()
    private let updateIcon = NSImageView()
    private let updateSpinner = NSProgressIndicator.spinner()
    private let updateText = NSTextField.label(.callout, color: .secondaryLabelColor)
    private let restartButton = NSButton(title: "Restart to Update", target: nil,
                                         action: #selector(AppDelegate.restartToUpdate(_:)))
    private let accountMenu = NSMenu()
    private var accountItem: NSMenuToolbarItem?
    private var subtitle = ""
    /// Whether the games that can be installed show under their heading, once
    /// the person has opened or closed it. Until then they show while no game
    /// is installed: Available Games is where installing starts.
    private var showsAvailableGames = UserDefaults.standard.object(forKey: "showsAvailableGames") as? Bool {
        didSet { UserDefaults.standard.set(showsAvailableGames, forKey: "showsAvailableGames") }
    }
    /// Open until the user closes it.
    private var showsLegacyGames = UserDefaults.standard.object(forKey: "showsLegacyGames") as? Bool ?? true {
        didSet { UserDefaults.standard.set(showsLegacyGames, forKey: "showsLegacyGames") }
    }

    private(set) lazy var toolbar: NSToolbar = {
        let toolbar = NSToolbar(identifier: "Library")
        toolbar.delegate = self
        toolbar.displayMode = .iconOnly
        toolbar.allowsUserCustomization = false
        return toolbar
    }()

    init(model: AppModel, appUpdater: AppUpdater) {
        self.model = model
        self.appUpdater = appUpdater
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override func loadView() {
        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("library"))
        column.resizingMask = .autoresizingMask
        table.addTableColumn(column)
        table.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        table.style = .inset
        table.headerView = nil
        table.usesAutomaticRowHeights = true
        table.selectionHighlightStyle = .none
        table.dataSource = self
        table.delegate = self
        // Installed games can be dragged into another order.
        table.registerForDraggedTypes([.libraryGame])
        table.canDragRow = { [weak self] row in self?.gameRowCount ?? 0 > row }
        table.dragEnded = { [weak self] in self?.dragEnded() }
        table.setDraggingSourceOperationMask(.move, forLocal: true)
        // Out of Waypoint, a game is its folder, as a link only: Terminal
        // pastes the path, Finder makes an alias rather than copying a game.
        table.setDraggingSourceOperationMask(.link, forLocal: false)
        table.draggingDestinationFeedbackStyle = .gap
        scrollView.documentView = table
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.drawsBackground = false

        // The window's content runs under its toolbar: the scroll view insets
        // its rows itself. There is always a row: Available Games, at least.
        let content = NSView()
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(scrollView)
        NSLayoutConstraint.activate([
            scrollView.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            scrollView.topAnchor.constraint(equalTo: content.topAnchor),
            scrollView.bottomAnchor.constraint(equalTo: content.bottomAnchor),
        ])
        content.setContentHuggingPriority(.init(1), for: .vertical)
        content.setContentCompressionResistancePriority(.init(1), for: .vertical)

        // Waypoint's own updates, inline instead of Sparkle's windows.
        if #available(macOS 26.0, *) { restartButton.borderShape = .capsule }
        restartButton.bezelColor = .controlAccentColor
        let updateBar = NSStackView()
        updateBar.setViews([updateSpinner, updateIcon, updateText], in: .leading)
        updateBar.setViews([restartButton], in: .trailing)
        updateBar.spacing = 8
        updateBar.detachesHiddenViews = true
        updateBar.edgeInsets = NSEdgeInsets(top: 8, left: 12, bottom: 8, right: 8)
        let card = NSBox()
        card.boxType = .custom
        card.titlePosition = .noTitle
        card.borderWidth = 0
        card.cornerRadius = 12
        card.fillColor = .quaternarySystemFill
        card.contentViewMargins = .zero
        card.contentView = updateBar
        card.translatesAutoresizingMaskIntoConstraints = false
        updateBanner.addSubview(card)
        NSLayoutConstraint.activate([
            card.leadingAnchor.constraint(equalTo: updateBanner.leadingAnchor, constant: 10),
            card.trailingAnchor.constraint(equalTo: updateBanner.trailingAnchor, constant: -10),
            card.topAnchor.constraint(equalTo: updateBanner.topAnchor),
            card.bottomAnchor.constraint(equalTo: updateBanner.bottomAnchor, constant: -10),
            card.heightAnchor.constraint(greaterThanOrEqualToConstant: 40),
        ])

        let root = NSStackView(views: [content, updateBanner])
        root.orientation = .vertical
        root.distribution = .fill
        root.spacing = 0
        root.detachesHiddenViews = true
        for view in root.arrangedSubviews {
            view.widthAnchor.constraint(equalTo: root.widthAnchor).isActive = true
        }
        view = root

        observeChanges { [weak self] in self?.render() }
    }

    override func viewWillAppear() {
        super.viewWillAppear()
        view.window?.subtitle = subtitle
    }

    /// Reads everything the window shows from the model, so `observeChanges`
    /// calls this again whenever any of it changes.
    private func render() {
        // Older WoW releases located for other servers get their own group at
        // the end; Blizzard's games and Available Games stay as they are.
        let legacy = model.games.filter(\.install.isLegacyClient).sorted {
            LegacyClient.Edition.allCases.firstIndex(of: $0.install.legacyEdition!)! < LegacyClient.Edition.allCases.firstIndex(of: $1.install.legacyEdition!)!
        }
        let official = model.games.filter { !$0.install.isLegacyClient }
        var rows = official.map { Row.game(GameRowState($0, model: model)) }
        // The ones with no row above.
        var available: [Row] = []
        for product in model.installable {
            let phase = model.rowPhase(of: product)
            if phase != .idle {
                rows.append(.installable(InstallableRowState(product, phase: phase, model: model)))
            } else {
                let artwork = model.artwork(productCode: product.productCode)
                available.append(.available(product, key: model.installKey(for: product), picture: artwork.picture, icon: artwork.icon))
            }
        }
        // Under the installed ones: the one place to install from. Open
        // while nothing is installed, so a new library starts with it.
        if !available.isEmpty {
            // A HotS download has a game row of its own before it's installed.
            let expanded = showsAvailableGames ?? (!official.contains(where: \.isInstalled) && model.unreadGames.isEmpty)
            rows.append(.availableHeader(count: available.count, expanded: expanded))
            if expanded { rows += available }
        }
        if !legacy.isEmpty {
            rows.append(.legacyHeader(count: legacy.count, expanded: showsLegacyGames))
            if showsLegacyGames { rows += legacy.map { Row.game(GameRowState($0, model: model)) } }
        }
        show(rows)

        // NSMenuToolbarItem shows its menu as a pull-down button does: the
        // first item is the button's own and never appears. Without a
        // placeholder, a signed-out account menu's lone "Sign In…" did
        // nothing, and the account list lost its first row.
        accountMenu.items = [.pullDownPlaceholder()] + AccountMenu.items(model: model)
        subtitle = model.activeAccount?.displayName ?? "Not signed in"
        view.window?.subtitle = subtitle
        let accountTooltip = model.activeAccount.map { "Signed in as \($0.displayName)" } ?? "Sign in to Battle.net"
        if accountItem?.toolTip != accountTooltip { accountItem?.toolTip = accountTooltip }
        accountItem?.image = .account(model.activeAccount)

        let ready = appUpdater.readyVersion != nil
        let recoveryError = model.downloadRecoveryError
        updateBanner.isHidden = appUpdater.status == nil && !ready && recoveryError == nil
        updateText.stringValue = appUpdater.status ?? recoveryError ?? ""
        let updateTooltip = appUpdater.status ?? recoveryError
        if updateText.toolTip != updateTooltip { updateText.toolTip = updateTooltip }
        updateSpinner.isHidden = !appUpdater.isBusy
        if appUpdater.isBusy { updateSpinner.startAnimation(nil) } else { updateSpinner.stopAnimation(nil) }
        updateIcon.isHidden = appUpdater.isBusy
        updateIcon.image = .symbol(ready ? "arrow.down.circle.fill" : "info.circle")
        updateIcon.contentTintColor = ready ? .controlAccentColor : .secondaryLabelColor
        restartButton.isHidden = !ready
    }

    private func show(_ newRows: [Row]) {
        // The list stays as it is under a game being dragged: the table
        // loses track of its rows when they change around the gap. What
        // changed meanwhile shows when the drag ends.
        guard table.lifted == nil else { return }
        var previousRows = rows
        rows = newRows
        let current = rows.map(\.id)
        // Nothing on screen to move, or the person asked for less motion:
        // load the list as it is now.
        guard view.window?.isVisible == true, !previousRows.isEmpty, !rows.isEmpty,
              Set(previousRows.map(\.id)).count == previousRows.count, Set(current).count == current.count,
              previousRows.map(\.id) == current || !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else {
            if previousRows.map(\.id) != current || previousRows.map(\.kind) != rows.map(\.kind) {
                table.reloadData()
            } else {
                update(from: previousRows.map { $0 })
            }
            return
        }
        // A row that stays may need another cell: a game offered, then being
        // installed, then installed. It gets it where it is, before any row
        // moves: a cell swapped during the move came out the wrong size.
        let now = Dictionary(uniqueKeysWithValues: rows.map { ($0.id, $0) })
        let replaced = IndexSet(previousRows.indices.filter { row in
            guard let after = now[previousRows[row].id] else { return false }
            return after.kind != previousRows[row].kind
        })
        if !replaced.isEmpty {
            for row in replaced { previousRows[row] = now[previousRows[row].id] ?? previousRows[row] }
            rows = previousRows
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0
                table.removeRows(at: replaced, withAnimation: [])
                table.insertRows(at: replaced, withAnimation: [])
            }
            rows = newRows
        }
        // Rows came, went or changed places: slide them there.
        let previous = previousRows.map(\.id)
        if previous != current { arrange(from: previous, to: newRows) }
        let before = Dictionary(uniqueKeysWithValues: previousRows.map { ($0.id, $0) })
        update(from: rows.map { before[$0.id] })
    }

    /// Shows the rows' new content (progress, say) in the cells they have,
    /// so a button under the pointer isn't swapped out mid-click. `previous`:
    /// each row as it was, nil for a new one, to tell which changed height.
    private func update(from previous: [Row?]) {
        table.enumerateAvailableRowViews { rowView, row in
            configure(rowView.view(atColumn: 0) as? NSView, at: row)
        }
        // Retiling the table on every progress report interrupts native
        // tooltips. Only invalidate heights when the row's layout changes.
        let resized = IndexSet(rows.indices.filter { row in previous[row].map { $0.layout != rows[row].layout } ?? false })
        guard !resized.isEmpty else { return }
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0
            table.noteHeightOfRows(withIndexesChanged: resized)
        }
    }

    /// Takes the table from the rows with the ids `previous` to `final`,
    /// animated: rows that are gone fade out, those that stay slide to
    /// their new places, new ones appear. The table applies each call to the
    /// rows as they are by then, so the steps are worked out the same way,
    /// and `rows` is what the table holds at each step, should it ask.
    private func arrange(from previous: [String], to final: [Row]) {
        let current = final.map(\.id)
        let staying = Set(previous).intersection(current)
        rows = final.filter { staying.contains($0.id) }
        table.beginUpdates()
        table.removeRows(at: IndexSet(previous.indices.filter { !staying.contains(previous[$0]) }), withAnimation: .effectFade)
        var order = previous.filter(staying.contains)
        for (place, id) in current.filter(staying.contains).enumerated() where order[place] != id {
            guard let from = order.firstIndex(of: id) else { continue }
            table.moveRow(at: from, to: place)
            order.remove(at: from)
            order.insert(id, at: place)
        }
        table.endUpdates()
        rows = final
        // New rows are put in place at once: added with the table's own
        // animation, several rows at a time keep its guess at their height
        // and overlap.
        let new = IndexSet(current.indices.filter { !staying.contains(current[$0]) })
        guard !new.isEmpty else { return }
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0
            table.insertRows(at: new, withAnimation: [])
        }
    }

    /// A hairline separates each game's row from the one above it, unless
    /// one of the two has a banner.
    private func configure(_ view: NSView?, at row: Int) {
        let separated = row > 0 && rows[row - 1].isGame && !rows[row - 1].hasBanner
        switch rows[row] {
        case .game(let state): (view as? GameCell)?.configure(state, model: model, showsSeparator: separated)
        case .installable(let state): (view as? InstallableCell)?.configure(state, model: model, showsSeparator: separated)
        case .availableHeader(let count, let expanded):
            let header = view as? AvailableHeaderCell
            header?.configure(title: "Available Games", count: count, expanded: expanded)
            header?.toggle = { [weak self] in
                guard let self else { return }
                self.showsAvailableGames = !expanded
                self.render()
            }
        case .legacyHeader(let count, let expanded):
            let header = view as? AvailableHeaderCell
            header?.configure(title: "Older World of Warcraft", count: count, expanded: expanded)
            header?.toggle = { [weak self] in
                guard let self else { return }
                self.showsLegacyGames = !expanded
                self.render()
            }
        case .available(let product, _, let picture, let icon):
            let cell = view as? AvailableGameCell
            cell?.configure(product, platform: model.shownPlatform(for: product), picture: picture, icon: icon)
            cell?.install = { [weak self] in self?.install(product) }
        }
    }

    private func install(_ product: InstallableProduct) {
        presentAsSheet(InstallSheet(product: product, model: model))
    }

    // MARK: NSToolbarDelegate

    func toolbar(_ toolbar: NSToolbar, itemForItemIdentifier identifier: NSToolbarItem.Identifier,
                 willBeInsertedIntoToolbar flag: Bool) -> NSToolbarItem? {
        if identifier == .account {
            let item = NSMenuToolbarItem(itemIdentifier: identifier)
            item.image = .account(model.activeAccount)
            item.label = "Account"
            item.toolTip = model.activeAccount.map { "Signed in as \($0.displayName)" } ?? "Sign in to Battle.net"
            item.showsIndicator = false
            accountMenu.autoenablesItems = false
            item.menu = accountMenu
            accountItem = item
            return item
        }
        return nil
    }

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [.flexibleSpace, .account]
    }

    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [.flexibleSpace, .account]
    }

    // MARK: NSTableViewDataSource, NSTableViewDelegate

    func numberOfRows(in tableView: NSTableView) -> Int { rows.count }

    // MARK: Reordering

    /// Installed games lead the list; drags start and land among them only.
    private var gameRowCount: Int {
        rows.prefix { $0.game != nil }.count
    }

    func tableView(_ tableView: NSTableView, pasteboardWriterForRow row: Int) -> (any NSPasteboardWriting)? {
        guard row < gameRowCount, case .game(let state) = rows[row] else { return nil }
        // A game on a drive that's away has no folder to hand out.
        let folder = state.game.isOffline ? nil : URL(fileURLWithPath: state.game.install.installPath, isDirectory: true)
        return GameDragWriter(uid: state.game.install.uid, folder: folder)
    }

    func tableView(_ tableView: NSTableView, validateDrop info: any NSDraggingInfo, proposedRow row: Int,
                   proposedDropOperation dropOperation: NSTableView.DropOperation) -> NSDragOperation {
        guard info.draggingSource as? NSTableView === table, let lifted = table.lifted else { return [] }
        // Between two games, or after the last one, whichever place is
        // nearest to the card: `info` is where the card's middle is. The
        // table asks as that enters a row, so a row of another height may
        // make way a little late.
        let carried = tableView.convert(info.draggingLocation, from: nil).y - lifted.frame.midY
        let heights = (0..<gameRowCount).map { Double(tableView.rect(ofRow: $0).height) }
        tableView.setDropRow(LibraryOrder.landing(from: lifted.row, carried: carried, heights: heights), dropOperation: .above)
        return .move
    }

    func tableView(_ tableView: NSTableView, acceptDrop info: any NSDraggingInfo, row: Int,
                   dropOperation: NSTableView.DropOperation) -> Bool {
        guard let lifted = table.lifted, let uid = rows[lifted.row].game?.install.uid else { return false }
        // The card glides from where it was let go into the gap: its own
        // place, past the rows between.
        let from = lifted.row
        let passed = (row > from ? from + 1..<row : row..<from).reduce(0) { $0 + tableView.rect(ofRow: $1).height }
        info.animatesToDestination = true
        info.enumerateDraggingItems(options: [], for: tableView, classes: [NSPasteboardItem.self], searchOptions: [:]) { item, _, _ in
            item.draggingFrame = lifted.frame.offsetBy(dx: 0, dy: row > from ? passed : -passed)
        }
        // The game moves when the drag ends, once the card is there.
        if row != from { dropped = (uid, row < gameRowCount ? rows[row].game?.install.uid : nil) }
        return true
    }

    /// Notes where the game was picked up, and makes the row's picture a
    /// whole card, rounded as the game's picture is, rather than the row's
    /// rectangle with a square edge on the left.
    func tableView(_ tableView: NSTableView, draggingSession session: NSDraggingSession, willBeginAt screenPoint: NSPoint,
                   forRowIndexes rowIndexes: IndexSet) {
        guard let row = rowIndexes.first, let window = tableView.window else { return }
        let pointer = tableView.convert(window.convertPoint(fromScreen: screenPoint), from: nil)
        let rowView = tableView.rowView(atRow: row, makeIfNecessary: false)
        session.enumerateDraggingItems(options: [], for: tableView, classes: [NSPasteboardItem.self], searchOptions: [:]) { item, _, _ in
            let frame = item.draggingFrame
            self.table.lifted = (row, frame, frame.midY - pointer.y)
            guard let rowView, let cell = rowView.view(atColumn: 0) as? NSView else { return }
            // As the picture sits in the cell: 3 points in at the top and
            // bottom, 8 out at the trailing edge, and the same at the leading.
            let card = NSRect(x: cell.frame.minX - 8, y: 3, width: cell.frame.width + 16, height: rowView.bounds.height - 6)
            let components = item.imageComponents ?? []
            let image = NSImage(size: frame.size, flipped: false) { _ in
                NSBezierPath(roundedRect: card, xRadius: 12, yRadius: 12).addClip()
                for component in components {
                    if let picture = component.contents as? NSImage {
                        picture.draw(in: component.frame)
                    } else if let contents = component.contents, CFGetTypeID(contents as CFTypeRef) == CGImage.typeID {
                        NSImage(cgImage: contents as! CGImage, size: component.frame.size).draw(in: component.frame)
                    }
                }
                return true
            }
            item.setDraggingFrame(frame, contents: image)
        }
    }

    /// As a drag ends, the table closes the gap and shows the dragged row
    /// again where it was. A dropped game goes to its new place right then,
    /// at once, before any of that is seen: the rows stay where the gap
    /// left them, which is their new order, and the row shows where its
    /// card landed. Moved any sooner, while its row was still hidden, the
    /// table lost track of its rows; moved with the list's usual animation,
    /// the row slid there from its old place across the others.
    private func dragEnded() {
        // A row view hidden for the drag that the list, scrolling, gave to
        // another row meanwhile would stay hidden.
        table.enumerateAvailableRowViews { rowView, _ in rowView.isHidden = false }
        guard let dropped else {
            render()
            return
        }
        self.dropped = nil
        model.moveGame(dropped.uid, before: dropped.before)
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0
            render()
        }
    }

    /// A reused row view is never one left hidden by a drag.
    func tableView(_ tableView: NSTableView, didAdd rowView: NSTableRowView, forRow row: Int) {
        if table.lifted == nil { rowView.isHidden = false }
    }

    func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool { false }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let view: NSView = switch rows[row] {
        case .game: tableView.makeView(withIdentifier: GameCell.identifier, owner: nil) ?? GameCell()
        case .installable: tableView.makeView(withIdentifier: InstallableCell.identifier, owner: nil) ?? InstallableCell()
        case .availableHeader, .legacyHeader: tableView.makeView(withIdentifier: AvailableHeaderCell.identifier, owner: nil) ?? AvailableHeaderCell()
        case .available: tableView.makeView(withIdentifier: AvailableGameCell.identifier, owner: nil) ?? AvailableGameCell()
        }
        configure(view, at: row)
        return view
    }
}

private extension NSToolbarItem.Identifier {
    static let account = Self("account")
}

extension NSMenuItem {
    /// The hidden first item a pull-down menu (NSMenuToolbarItem's) needs.
    static func pullDownPlaceholder() -> NSMenuItem { NSMenuItem(title: "", action: nil, keyEquivalent: "") }
}

private extension NSPasteboard.PasteboardType {
    /// A library game being dragged to another place; within Waypoint only.
    static let libraryGame = NSPasteboard.PasteboardType("dev.waypoint.library-game")
}

/// A dragged game: its uid, for reordering within Waypoint, and its folder as
/// a file, exactly as a URL from Finder offers it, for other apps.
private final class GameDragWriter: NSObject, NSPasteboardWriting {
    let uid: String
    let folder: NSURL?

    init(uid: String, folder: URL?) {
        self.uid = uid
        self.folder = folder as NSURL?
    }

    func writableTypes(for pasteboard: NSPasteboard) -> [NSPasteboard.PasteboardType] {
        [.libraryGame] + (folder?.writableTypes(for: pasteboard) ?? [])
    }

    func pasteboardPropertyList(forType type: NSPasteboard.PasteboardType) -> Any? {
        type == .libraryGame ? uid : folder?.pasteboardPropertyList(forType: type)
    }
}

/// The library's table: only installed games can be picked up. Asked before a
/// drag starts, so another row (an available game, Available Games) is never
/// lifted and hidden with nothing to drop. A dragged game makes room by
/// where its card is, and `dragEnded` says when the table is done with it.
@MainActor
private final class LibraryTable: NSTableView {
    var canDragRow: ((Int) -> Bool)?
    /// The game being dragged: its row, its card's frame where it was
    /// picked up, and how far under the pointer the card's middle is.
    var lifted: (row: Int, frame: NSRect, grab: CGFloat)?
    /// Called once a drag is over and the table has tidied up after it.
    var dragEnded: (() -> Void)?

    override func canDragRows(with rowIndexes: IndexSet, at mouseDownPoint: NSPoint) -> Bool {
        !rowIndexes.isEmpty && rowIndexes.allSatisfy { canDragRow?($0) ?? false }
            && super.canDragRows(with: rowIndexes, at: mouseDownPoint)
    }

    // The table's delegate hears that a drag ended before the table has
    // closed the gap and shown the dragged row again; `dragEnded`, after.
    override func draggingSession(_ session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation) {
        super.draggingSession(session, endedAt: screenPoint, operation: operation)
        lifted = nil
        dragEnded?()
    }

    // A table opens the gap by where the pointer is, and only asks where
    // to open it as the pointer enters a row: a card held by its lower edge
    // covered the whole row above before that row made way. So it is told
    // where the card's middle is instead.
    override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
        super.draggingEntered(card(sender))
    }

    override func draggingUpdated(_ sender: any NSDraggingInfo) -> NSDragOperation {
        super.draggingUpdated(card(sender))
    }

    private func card(_ drag: any NSDraggingInfo) -> any NSDraggingInfo {
        guard let lifted, drag.draggingSource as? NSTableView === self else { return drag }
        return CardDrag(drag, in: self, grab: lifted.grab)
    }
}

/// A drag as it is, except for where: at the middle of the dragged card,
/// `grab` under the pointer in `table`.
private final class CardDrag: NSObject, NSDraggingInfo {
    private let drag: any NSDraggingInfo
    private let table: NSTableView
    private let grab: CGFloat

    init(_ drag: any NSDraggingInfo, in table: NSTableView, grab: CGFloat) {
        self.drag = drag
        self.table = table
        self.grab = grab
    }

    var draggingLocation: NSPoint {
        var middle = table.convert(drag.draggingLocation, from: nil)
        middle.y += grab
        return table.convert(middle, to: nil)
    }

    var draggingDestinationWindow: NSWindow? { drag.draggingDestinationWindow }
    var draggingSourceOperationMask: NSDragOperation { drag.draggingSourceOperationMask }
    var draggedImageLocation: NSPoint { drag.draggedImageLocation }
    var draggedImage: NSImage? { nil } // Deprecated: the pictures are the dragging items'.
    var draggingPasteboard: NSPasteboard { drag.draggingPasteboard }
    var draggingSource: Any? { drag.draggingSource }
    var draggingSequenceNumber: Int { drag.draggingSequenceNumber }
    var springLoadingHighlight: NSSpringLoadingHighlight { drag.springLoadingHighlight }
    var draggingFormation: NSDraggingFormation {
        get { drag.draggingFormation }
        set { drag.draggingFormation = newValue }
    }
    var animatesToDestination: Bool {
        get { drag.animatesToDestination }
        set { drag.animatesToDestination = newValue }
    }
    var numberOfValidItemsForDrop: Int {
        get { drag.numberOfValidItemsForDrop }
        set { drag.numberOfValidItemsForDrop = newValue }
    }

    /// Whatever else the table asks, it asks the drag itself.
    override func forwardingTarget(for selector: Selector!) -> Any? { drag }

    func slideDraggedImage(to screenPoint: NSPoint) { drag.slideDraggedImage(to: screenPoint) }
    func resetSpringLoading() { drag.resetSpringLoading() }
    func enumerateDraggingItems(options: NSDraggingItemEnumerationOptions, for view: NSView?, classes: [AnyClass],
                                searchOptions: [NSPasteboard.ReadingOptionKey: Any],
                                using block: @escaping (NSDraggingItem, Int, UnsafeMutablePointer<ObjCBool>) -> Void) {
        drag.enumerateDraggingItems(options: options, for: view, classes: classes, searchOptions: searchOptions, using: block)
    }
}

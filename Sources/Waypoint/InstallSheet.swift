import AppKit
import WaypointCore

/// Where, which languages, which region; shows the real download size.
@MainActor
final class InstallSheet: NSViewController {
    private let product: InstallableProduct
    private let model: AppModel
    private var platform: InstallPlatform
    private let locations = InstallLocations()
    private var parentFolder: URL
    private var hasCustomParent = false
    private var sizeTask: Task<Void, Never>?
    private var volumeTask: Task<Void, Never>?
    private var installTask: Task<Void, Never>?
    /// What the download takes, once known.
    private var downloadSize: UInt64?
    /// The location's volume, once read: nil while it's being read, or
    /// (inside) when it can't be.
    private var volume: Result<InstallVolume?, Error>?

    private let location = NSTextField.label(.body, color: .secondaryLabelColor)
    /// The space free there, or why a game can't go there. Its line is kept
    /// while that's read, so the sheet doesn't grow when it arrives.
    private let volumeText = NSTextField(wrappingLabelWithString: " ")
    private let languagePicker: LanguagePicker
    private let regionPopup = NSPopUpButton()
    private let platformPopup = NSPopUpButton()
    private let runtimeDisclosure = NSButton(title: "▸ Experimental runtime", target: nil, action: nil)
    private var runtimeDisclosureRow: NSGridRow?
    private let runtimePopup = NSPopUpButton()
    private var runtimeRow: NSGridRow?
    private var runtimeNoteRow: NSGridRow?
    private let runtimeNote = NSTextField(wrappingLabelWithString: "Switching runtimes later keeps local saves and settings separate.")
    private var showsRuntimePicker = false
    private var chosenWindowsEngine: WindowsEngine?
    /// The download size, or "Calculating…" in its place until it's known:
    /// one line either way, so nothing moves when it arrives.
    private let sizeText = NSTextField.label(.body)
    private let installButton = NSButton(title: "Install", target: nil, action: nil)
    /// Checked for big downloads, where sleep would stall the install for
    /// longest; until the size is known it assumes one, as most are.
    private let keepAwakeCheckbox = NSButton(checkboxWithTitle: "Keep Mac awake until the download finishes",
                                             target: nil, action: nil)
    /// Set once the user clicks the checkbox: the size no longer changes it.
    private var keepAwakeChosen = false
    static let keepAwakeFromBytes: UInt64 = 10_000_000_000

    private var folderName: String { product.folderName + (platform == .windows ? " (Windows)" : "") }
    private var folder: URL { parentFolder.appendingPathComponent(folderName, isDirectory: true) }
    private var languages: GameLanguages? { languagePicker.languages }
    private var region: Region { Region.allCases[max(regionPopup.indexOfSelectedItem, 0)] }

    init(product: InstallableProduct, model: AppModel, platform: InstallPlatform? = nil) {
        self.product = product
        self.model = model
        self.platform = platform ?? model.defaultPlatform(for: product)
        parentFolder = URL(fileURLWithPath: "/Applications", isDirectory: true)
        languagePicker = LanguagePicker(codes: product.languages, selected: GameLanguages(text: product.defaultLanguage()),
                                        hasSpokenLanguage: product.hasSpokenLanguage)
        super.init(nibName: nil, bundle: nil)
        parentFolder = offeredParent()
        languagePicker.onChange = { [weak self] in
            self?.refreshSize()
            self?.showVolume()
        }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override func loadView() {
        let title = NSTextField.label(.title2)
        title.font = .boldSystemFont(ofSize: title.font?.pointSize ?? 17)
        title.stringValue = "Install \(product.displayName)"

        location.lineBreakMode = .byTruncatingMiddle
        let change = NSButton(title: "Change…", target: self, action: #selector(chooseParent))
        let locationRow = NSStackView(views: [location, change])
        volumeText.font = .preferredFont(forTextStyle: .subheadline)
        volumeText.textColor = .secondaryLabelColor
        volumeText.preferredMaxLayoutWidth = 360
        regionPopup.addItems(withTitles: Region.allCases.map(\.displayName))
        regionPopup.selectItem(at: Region.allCases.firstIndex(of: model.regionOverride ?? Region.preferred(games: model.games)) ?? 0)
        regionPopup.target = self
        regionPopup.action = #selector(refreshSize)
        sizeText.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let windowsLabel = model.recommendsWindowsHeroes ? "Windows (recommended)" : "Windows (experimental)"
        platformPopup.addItems(withTitles: [windowsLabel, "macOS"])
        platformPopup.selectItem(at: platform == .windows ? 0 : 1)
        platformPopup.target = self
        platformPopup.action = #selector(changePlatform)
        let platformRows: [[NSView]] = product.productCode == "hero" && model.offersWindowsHeroesInstall
            ? [[Self.formLabel("Version:"), platformPopup]] : []
        var runtimeRows: [[NSView]] = []
        if let title = product.windowsTitle, model.offersWindowsEngineChoice(for: title) {
            let current = model.windowsEngine(for: title) ?? .wine
            chosenWindowsEngine = current
            runtimeDisclosure.isBordered = false
            runtimeDisclosure.font = .preferredFont(forTextStyle: .subheadline)
            runtimeDisclosure.contentTintColor = .secondaryLabelColor
            runtimeDisclosure.alignment = .left
            runtimeDisclosure.target = self
            runtimeDisclosure.action = #selector(toggleRuntimeDisclosure)
            for engine in WindowsEngine.allCases {
                runtimePopup.addItem(withTitle: engine.menuTitle)
                runtimePopup.lastItem?.toolTip = title.backendDescription(for: engine)
            }
            runtimePopup.selectItem(at: WindowsEngine.allCases.firstIndex(of: current) ?? 0)
            runtimePopup.target = self
            runtimePopup.action = #selector(changeRuntime)
            runtimeNote.font = .preferredFont(forTextStyle: .subheadline)
            runtimeNote.textColor = .secondaryLabelColor
            runtimeNote.preferredMaxLayoutWidth = 360
            runtimeRows = [
                [NSGridCell.emptyContentView, runtimeDisclosure],
                [Self.formLabel("Runtime:"), runtimePopup],
                [NSGridCell.emptyContentView, runtimeNote],
            ]
        }
        let grid = NSGridView(views: platformRows + [[Self.formLabel("Location:"), locationRow], [NSGridCell.emptyContentView, volumeText]] + languagePicker.rows + [
            [Self.formLabel("Region:"), regionPopup],
            [Self.formLabel("Download:"), sizeText],
            [NSGridCell.emptyContentView, keepAwakeCheckbox],
        ] + runtimeRows)
        grid.column(at: 0).xPlacement = .trailing
        grid.rowAlignment = .firstBaseline
        grid.rowSpacing = 10
        grid.columnSpacing = 8
        grid.cell(for: volumeText)?.row?.topPadding = -4
        if !runtimeRows.isEmpty {
            runtimeDisclosureRow = grid.cell(for: runtimeDisclosure)?.row
            runtimeRow = grid.cell(for: runtimePopup)?.row
            runtimeNoteRow = grid.cell(for: runtimeNote)?.row
            runtimeNoteRow?.topPadding = -4
            updateRuntimeVisibility()
        }
        keepAwakeCheckbox.state = .on
        keepAwakeCheckbox.target = self
        keepAwakeCheckbox.action = #selector(keepAwakeClicked)

        let cancel = NSButton(title: "Cancel", target: self, action: #selector(cancel))
        cancel.keyEquivalent = "\u{1b}"
        installButton.target = self
        installButton.action = #selector(install)
        installButton.keyEquivalent = "\r"
        installButton.isEnabled = false
        let buttons = NSStackView()
        buttons.setViews([cancel, installButton], in: .trailing)

        let stack = NSStackView.column([title, grid, buttons], spacing: 16)
        stack.edgeInsets = NSEdgeInsets(top: 20, left: 20, bottom: 20, right: 20)
        NSLayoutConstraint.activate([
            stack.widthAnchor.constraint(equalToConstant: 480),
            grid.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -40),
            buttons.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -40),
        ])
        view = stack
        showLocation()
        refreshSize()
        readVolume(resolvingRemembered: true)
    }

    override func viewWillDisappear() {
        super.viewWillDisappear()
        sizeTask?.cancel()
        volumeTask?.cancel()
        installTask?.cancel()
    }

    /// Where another edition sharing the game's folder is (WoW's), so the
    /// two share their data; else the folder chosen last, or the built-in one.
    private func offeredParent() -> URL {
        model.sharedFolderParent(named: folderName, platform: platform) ?? locations.offered(for: platform)
    }

    private func showLocation() {
        location.stringValue = folder.path
        location.toolTip = folder.path
    }

    /// Reads the location's volume off the main thread. With
    /// `resolvingRemembered`, first checks the folder remembered from last
    /// time is still there, and goes back to the built-in one if not.
    private func readVolume(resolvingRemembered: Bool = false) {
        volumeTask?.cancel()
        volume = nil
        showVolume()
        let (locations, platform, parent, folderName) = (locations, platform, parentFolder, folderName)
        let resolves = resolvingRemembered && !hasCustomParent &&
            model.sharedFolderParent(named: folderName, platform: platform) == nil
        volumeTask = Task { [weak self] in
            let (resolved, volume) = await Task.detached(priority: .userInitiated) {
                let resolved = resolves ? locations.resolved(for: platform) : parent
                let folder = resolved.appendingPathComponent(folderName, isDirectory: true)
                return (resolved, Result { try InstallVolume.read(at: folder) })
            }.value
            guard !Task.isCancelled, let self else { return }
            if resolved != self.parentFolder {
                self.parentFolder = resolved
                self.showLocation()
                self.refreshSize()
            }
            self.volume = volume
            self.showVolume()
        }
    }

    /// The space free at the location, a caution about its format, or what
    /// keeps a game from going there; and whether Install can be clicked.
    private func showVolume() {
        var text: String?
        var problem = false
        switch volume {
        case nil:
            break
        case .failure(let error):
            text = errorMessage(error)
            problem = true
        case .success(let volume?):
            if let reason = volume.problem(download: downloadSize, platform: platform) {
                text = reason
                problem = true
            } else {
                text = [volume.summary, volume.caution(platform: platform)].compactMap { $0 }.joined(separator: "\n")
            }
        case .success(nil):
            break
        }
        volumeText.stringValue = text.flatMap { $0.isEmpty ? nil : $0 } ?? " "
        volumeText.textColor = problem ? .systemRed : .secondaryLabelColor
        installButton.isEnabled = languages != nil && volume != nil && !problem
    }

    /// The download size depends on languages and region; asks again when
    /// any changes, dropping an answer that's no longer wanted.
    @objc private func refreshSize() {
        sizeTask?.cancel()
        let (product, model, folder, region, platform) = (product, model, folder, region, platform)
        guard let languages else { return }
        show(size: nil)
        downloadSize = nil
        showVolume()
        sizeTask = Task { [weak self] in
            // A WoW plan is big: quick changes wait for the last one.
            try? await Task.sleep(for: .milliseconds(300))
            guard !Task.isCancelled else { return }
            let size: Result<(download: UInt64, stored: UInt64), Error>
            do {
                size = .success(try await model.installSize(product, folder: folder, region: region, languages: languages, platform: platform))
            } catch {
                size = .failure(error)
            }
            guard !Task.isCancelled, let self else { return }
            self.show(size: size)
            self.downloadSize = try? size.get().download
            self.showVolume()
        }
    }

    private func show(size: Result<(download: UInt64, stored: UInt64), Error>?) {
        switch size {
        case nil:
            sizeText.stringValue = "Calculating…"
            sizeText.textColor = .secondaryLabelColor
            sizeText.toolTip = nil
        case .success(let bytes):
            if !keepAwakeChosen { keepAwakeCheckbox.state = bytes.download >= Self.keepAwakeFromBytes ? .on : .off }
            let download = ByteCountFormatter.string(fromByteCount: Int64(bytes.download), countStyle: .file)
            sizeText.stringValue = bytes.stored == 0 ? download
                : "\(download) left (\(ByteCountFormatter.string(fromByteCount: Int64(bytes.stored), countStyle: .file)) already downloaded)"
            sizeText.textColor = .labelColor
            sizeText.toolTip = nil
        case .failure(let error):
            sizeText.stringValue = errorMessage(error)
            sizeText.textColor = .systemRed
            sizeText.toolTip = sizeText.stringValue
        }
    }

    @objc private func chooseParent() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.prompt = "Choose"
        panel.message = "\(product.displayName) will be installed in a \"\(folderName)\" folder here."
        panel.directoryURL = parentFolder
        guard let window = view.window else { return }
        // On the install sheet, which waits for it; the rest of the app doesn't.
        panel.beginSheetModal(for: window) { [weak self] response in
            guard response == .OK, let url = panel.url, let self else { return }
            self.parentFolder = url
            self.hasCustomParent = true
            self.showLocation()
            self.refreshSize() // another folder may hold a partial install, or not
            self.readVolume()
        }
    }

    @objc private func keepAwakeClicked() { keepAwakeChosen = true }

    @objc private func cancel() {
        installTask?.cancel()
        installTask = nil
        dismiss(nil)
    }

    @objc private func toggleRuntimeDisclosure() {
        showsRuntimePicker.toggle()
        updateRuntimeVisibility()
        view.window?.layoutIfNeeded()
    }

    @objc private func changeRuntime() {
        let index = runtimePopup.indexOfSelectedItem
        guard WindowsEngine.allCases.indices.contains(index) else { return }
        chosenWindowsEngine = WindowsEngine.allCases[index]
        updateRuntimeVisibility()
    }

    private func updateRuntimeVisibility() {
        let isWindows = platform == .windows
        runtimeDisclosureRow?.isHidden = !isWindows
        runtimeDisclosure.title = showsRuntimePicker ? "▾ Experimental runtime" : "▸ Experimental runtime"
        let showPicker = isWindows && showsRuntimePicker
        runtimeRow?.isHidden = !showPicker
        runtimeNoteRow?.isHidden = !showPicker
        if let title = product.windowsTitle, let engine = chosenWindowsEngine {
            runtimePopup.toolTip = title.backendDescription(for: engine)
        }
    }

    @objc private func changePlatform() {
        platform = platformPopup.indexOfSelectedItem == 0 ? .windows : .macOS
        if model.heroesEdition(platform)?.isInstalled == true {
            model.selectHeroesEdition(platform)
            dismiss(nil)
            return
        }
        updateRuntimeVisibility()
        if !hasCustomParent { parentFolder = offeredParent() }
        showLocation()
        refreshSize()
        readVolume(resolvingRemembered: true)
    }

    @objc private func install() {
        let (product, model, folder, region, platform) = (product, model, folder, region, platform)
        guard let languages, installButton.isEnabled, installTask == nil else { return }
        // Chosen with Change…: offered first from now on.
        let remembers = hasCustomParent, keepsAwake = keepAwakeCheckbox.state == .on
        let engine = platform == .windows && showsRuntimePicker ? chosenWindowsEngine : nil
        let window = view.window
        installButton.isEnabled = false
        installTask = Task { [weak self] in
            let started = await model.install(product, folder: folder, region: region, languages: languages, platform: platform,
                                              remembersFolder: remembers, keepsMacAwake: keepsAwake,
                                              windowsEngine: engine, consentWindow: window)
            guard let self else { return }
            self.installTask = nil
            if started {
                self.dismiss(nil)
            } else if !Task.isCancelled {
                self.showVolume()
            }
        }
    }

    private static func formLabel(_ text: String) -> NSTextField {
        NSTextField(labelWithString: text)
    }
}

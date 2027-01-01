import AppKit
import FileProvider

// MARK: - 飞牛 NAS 多账号设置窗口

private final class SidebarNavItem: NSControl {
    var onSelect: (() -> Void)?
    private let iconView = NSImageView()
    private let labelField = NSTextField(labelWithString: "")
    private let dotView: NSView?
    private let guideView = NSView()
    private let isChild: Bool
    var leafSelected = false { didSet { applyAppearance() } }
    var parentActive = false { didSet { applyAppearance() } }
    private var hovered = false { didSet { applyAppearance() } }

    init(title: String, symbol: String, indent: CGFloat = 0, dotColor: NSColor? = nil, toolTipText: String? = nil, onSelect: @escaping () -> Void) {
        self.isChild = indent > 0
        self.onSelect = onSelect
        if let dotColor {
            let d = NSView()
            d.wantsLayer = true
            d.layer?.cornerRadius = 3.5
            d.layer?.backgroundColor = dotColor.cgColor
            d.translatesAutoresizingMaskIntoConstraints = false
            self.dotView = d
        } else {
            self.dotView = nil
        }
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 6
        translatesAutoresizingMaskIntoConstraints = false
        toolTip = toolTipText

        iconView.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
        iconView.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: isChild ? 12 : 13.5, weight: .regular)
        iconView.translatesAutoresizingMaskIntoConstraints = false
        labelField.stringValue = title
        labelField.font = .systemFont(ofSize: isChild ? 12.5 : 13, weight: isChild ? .regular : .medium)
        labelField.lineBreakMode = .byTruncatingTail
        labelField.translatesAutoresizingMaskIntoConstraints = false
        guideView.wantsLayer = true
        guideView.layer?.backgroundColor = NSColor.separatorColor.cgColor
        guideView.isHidden = !isChild
        guideView.translatesAutoresizingMaskIntoConstraints = false

        addSubview(guideView)
        addSubview(iconView)
        addSubview(labelField)
        var constraints = [
            heightAnchor.constraint(equalToConstant: isChild ? 28 : 33),
            iconView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12 + indent),
            iconView.centerYAnchor.constraint(equalTo: centerYAnchor),
            iconView.widthAnchor.constraint(equalToConstant: isChild ? 14 : 17),
            iconView.heightAnchor.constraint(equalToConstant: isChild ? 14 : 17),
            labelField.leadingAnchor.constraint(equalTo: iconView.trailingAnchor, constant: 7),
            labelField.centerYAnchor.constraint(equalTo: centerYAnchor),
            guideView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 20),
            guideView.topAnchor.constraint(equalTo: topAnchor),
            guideView.bottomAnchor.constraint(equalTo: bottomAnchor),
            guideView.widthAnchor.constraint(equalToConstant: 1),
        ]
        labelField.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: dotView != nil ? -24 : -10).isActive = true
        if let d = dotView {
            addSubview(d)
            constraints.append(contentsOf: [
                d.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -11),
                d.centerYAnchor.constraint(equalTo: centerYAnchor),
                d.widthAnchor.constraint(equalToConstant: 7),
                d.heightAnchor.constraint(equalToConstant: 7),
            ])
        }
        NSLayoutConstraint.activate(constraints)
        applyAppearance()
    }
    required init?(coder: NSCoder) { fatalError() }

    private func applyAppearance() {
        if leafSelected {
            layer?.backgroundColor = NSColor.controlAccentColor.cgColor
        } else if parentActive {
            layer?.backgroundColor = NSColor.controlAccentColor.withAlphaComponent(0.12).cgColor
        } else if hovered {
            layer?.backgroundColor = NSColor.labelColor.withAlphaComponent(0.06).cgColor
        } else {
            layer?.backgroundColor = NSColor.clear.cgColor
        }
        labelField.textColor = leafSelected ? .white : .labelColor
        labelField.font = .systemFont(ofSize: isChild ? 12.5 : 13, weight: (leafSelected || parentActive || !isChild) ? .medium : .regular)
        iconView.contentTintColor = leafSelected ? .white : (parentActive ? .controlAccentColor : .secondaryLabelColor)
        guideView.isHidden = !isChild || leafSelected
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        for t in trackingAreas { removeTrackingArea(t) }
        addTrackingArea(NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeAlways], owner: self, userInfo: nil))
    }
    override func mouseEntered(with event: NSEvent) { hovered = true }
    override func mouseExited(with event: NSEvent) { hovered = false }
    override func mouseDown(with event: NSEvent) { onSelect?() }
}

private final class AccountButton: NSButton {
    var accountID = ""
}

private final class FnAccentButton: NSButton {
    private var hovered = false { didSet { applyStyle() } }
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        setup()
    }
    init(title: String, target: AnyObject?, action: Selector?) {
        super.init(frame: .zero)
        self.title = title
        self.target = target
        self.action = action
        setup()
    }
    required init?(coder: NSCoder) { fatalError() }
    private func setup() {
        bezelStyle = .rounded
        isBordered = false
        wantsLayer = true
        layer?.cornerRadius = 6
        setButtonType(.momentaryPushIn)
        font = .systemFont(ofSize: 12.5, weight: .medium)
        applyStyle()
    }
    override var intrinsicContentSize: NSSize {
        var s = super.intrinsicContentSize
        s.width += 22
        s.height = 28
        return s
    }
    private func applyStyle() {
        let base = NSColor.controlAccentColor
        let color = isHighlighted ? base.blended(withFraction: 0.16, of: .black) : (hovered ? base.blended(withFraction: 0.1, of: .white) : base)
        layer?.backgroundColor = (color ?? base).cgColor
        attributedTitle = NSAttributedString(string: title, attributes: [
            .font: NSFont.systemFont(ofSize: 12.5, weight: .medium),
            .foregroundColor: NSColor.white,
        ])
    }
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        for t in trackingAreas { removeTrackingArea(t) }
        addTrackingArea(NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeAlways], owner: self, userInfo: nil))
    }
    override func mouseEntered(with event: NSEvent) { hovered = true }
    override func mouseExited(with event: NSEvent) { hovered = false }
    override var isHighlighted: Bool {
        didSet { applyStyle() }
    }
}

private final class SettingsCardView: NSView {
    init() {
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 10
        layer?.borderWidth = 1
        translatesAutoresizingMaskIntoConstraints = false
    }
    required init?(coder: NSCoder) { fatalError() }
    override var wantsUpdateLayer: Bool { true }
    override func updateLayer() {
        layer?.backgroundColor = NSColor.controlBackgroundColor.cgColor
        layer?.borderColor = NSColor.separatorColor.withAlphaComponent(0.55).cgColor
    }
}

private final class WindowBarView: NSView {
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
    }
    required init?(coder: NSCoder) { fatalError() }
    override var wantsUpdateLayer: Bool { true }
    override func updateLayer() {
        layer?.backgroundColor = NSColor.windowBackgroundColor.cgColor
    }
}

private final class FlippedDocView: NSView {
    override var isFlipped: Bool { true }
}

private final class AddSheetRefs {
    let note = NSTextField()
    let modeSeg = NSSegmentedControl(labels: ["IP / 域名", "FN ID 远程"], trackingMode: .selectOne, target: nil, action: nil)
    let host = NSTextField()
    let port = NSTextField(string: "5667")
    let colon = NSTextField(labelWithString: ":")
    let user = NSTextField()
    let pass = NSSecureTextField()
    let mountName = NSTextField()
    let copyParams = NSButton(checkboxWithTitle: "沿用当前账号的分片/上传/缩略图参数", target: nil, action: nil)
    let status = NSTextField(wrappingLabelWithString: "提交前会先测试登录，成功后自动注册本账号 Finder 域。")
    var mountEditedManually = false
}

final class SettingsWindowController: NSObject, NSWindowDelegate {
    private enum NavPage {
        case accountTab, accountsManage, global
    }

    private unowned let app: AppDelegate
    private(set) var window: NSWindow!
    private(set) var selectedAccountID: String = AccountStore.defaultAccountID
    private var accounts: [AccountInfo] = []
    private var accountConfig: FnOSConfig?
    private var settings: ProviderSettings
    private var mountEntries: [MountMapEntry] = []
    private var page: NavPage = .accountTab

    private var sidebarStack: NSStackView!
    private var manageNavItem: SidebarNavItem?
    private var globalNavItem: SidebarNavItem?
    private var scrollView: NSScrollView!
    private var docStack: NSStackView!
    private var docView: NSView!
    private var currentTab = 0

    private var labelField: NSTextField?
    private var displayNameField: NSTextField?

    private var brandDisplayName: String {
        (Bundle.main.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String)
            ?? (Bundle.main.object(forInfoDictionaryKey: "CFBundleName") as? String)
            ?? "飞牛NAS"
    }
    private var addSheetRefs: AddSheetRefs?
    private var hostModeIsFnId = false
    private var savedHostText = ""
    private var savedFnIdText = ""
    private weak var accountColonLabel: NSTextField?
    private weak var addSheetWindow: NSWindow?

    private let tabTitles = ["账户与连接", "Finder 与挂载", "传输与流式", "缩略图与预览", "高级与维护"]
    private let tabSymbols = ["person.circle", "folder", "bolt", "photo", "gearshape"]

    private let intKeys: [String: WritableKeyPath<ProviderSettings, Int>] = [
        "requestTimeoutSec": \.requestTimeoutSec, "partialMinMB": \.partialMinMB,
        "partialMaxMB": \.partialMaxMB, "partialTimeoutSec": \.partialTimeoutSec,
        "uploadChunkMB": \.uploadChunkMB, "healThresholdKB": \.healThresholdKB,
        "healCooldownSec": \.healCooldownSec, "localThumbMaxMB": \.localThumbMaxMB,
        "dlConcurrency": \.dlConcurrency,
        "dirRefreshSec": \.dirRefreshSec, "manualRefreshCooldownSec": \.manualRefreshCooldownSec,
    ]
    private let strKeys: [String: WritableKeyPath<ProviderSettings, String>] = [
        "thumbQualityOrder": \.thumbQualityOrder,
    ]
    private let boolKeys: [String: WritableKeyPath<ProviderSettings, Bool>] = [
        "moveToTrash": \.moveToTrash, "disambiguateEnabled": \.disambiguateEnabled,
        "inPlacePlayback": \.inPlacePlayback,
    ]
    private var intOptionValues: [String: [Int]] = [:]
    private var strOptionValues: [String: [String]] = [:]

    init(app: AppDelegate) {
        self.app = app
        AccountStore.ensureLegacyMigration()
        let list = AccountStore.loadAccounts()
        let firstID = list.first?.id ?? AccountStore.defaultAccountID
        self.selectedAccountID = firstID
        self.settings = SharedConfig.load(accountID: firstID)?.settings
            ?? (firstID == "default" ? SharedConfig.load()?.settings : nil) ?? .defaults
        super.init()
        reloadAccountContext()
        applySpotlightDefaults()
        buildWindow()
    }

    func show() {
        window.center()
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    private func buildWindow() {
        let win = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1080, height: 740),
                           styleMask: [.titled, .closable, .miniaturizable, .resizable],
                           backing: .buffered, defer: false)
        win.title = "飞牛 NAS 设置"
        win.minSize = NSSize(width: 980, height: 620)
        win.delegate = self
        win.isReleasedWhenClosed = false
        let root = NSView()
        win.contentView = root

        let sidebar = NSVisualEffectView()
        sidebar.material = .sidebar
        sidebar.blendingMode = .behindWindow
        sidebar.state = .active
        sidebar.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(sidebar)
        let sideSep = NSBox()
        sideSep.boxType = .separator
        sideSep.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(sideSep)

        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = false
        scroll.scrollerStyle = .overlay
        scroll.autohidesScrollers = true
        scroll.drawsBackground = true
        scroll.wantsLayer = true
        scroll.contentView.clipsToBounds = true
        scroll.backgroundColor = .windowBackgroundColor
        scroll.borderType = .noBorder
        scroll.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(scroll)
        scrollView = scroll

        let bottomBar = WindowBarView()
        bottomBar.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(bottomBar)
        let sep = NSBox()
        sep.boxType = .separator
        sep.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(sep)

        app.statusLabel = NSTextField(labelWithString: "参数修改后自动保存并热同步到对应账号扩展实例（约 2 秒生效）")
        app.statusLabel.font = .systemFont(ofSize: 11)
        app.statusLabel.textColor = .secondaryLabelColor
        app.statusLabel.lineBreakMode = .byTruncatingTail
        app.statusLabel.translatesAutoresizingMaskIntoConstraints = false
        bottomBar.addSubview(app.statusLabel)

        // 侧边栏底部固定区
        let bottomSep = NSBox()
        bottomSep.boxType = .separator
        bottomSep.translatesAutoresizingMaskIntoConstraints = false
        sidebar.addSubview(bottomSep)

        let m1 = SidebarNavItem(title: "账号管理", symbol: "person.2") { [weak self] in
            guard let self else { return }
            self.page = .accountsManage
            self.renderCurrentPage()
        }
        let m2 = SidebarNavItem(title: "通用设置", symbol: "slider.horizontal.3") { [weak self] in
            guard let self else { return }
            self.page = .global
            self.renderCurrentPage()
        }
        manageNavItem = m1
        globalNavItem = m2

        let bottomNavStack = NSStackView(views: [m1, m2])
        bottomNavStack.orientation = .vertical
        bottomNavStack.alignment = .leading
        bottomNavStack.spacing = 2
        bottomNavStack.edgeInsets = NSEdgeInsets(top: 4, left: 10, bottom: 4, right: 10)
        bottomNavStack.translatesAutoresizingMaskIntoConstraints = false
        sidebar.addSubview(bottomNavStack)
        m1.widthAnchor.constraint(equalTo: bottomNavStack.widthAnchor, constant: -20).isActive = true
        m2.widthAnchor.constraint(equalTo: bottomNavStack.widthAnchor, constant: -20).isActive = true

        let addBottomBtn = NSButton(title: "＋ 添加账号", target: self, action: #selector(addAccountClicked))
        addBottomBtn.bezelStyle = .rounded
        addBottomBtn.font = .systemFont(ofSize: 12.5, weight: .medium)
        addBottomBtn.translatesAutoresizingMaskIntoConstraints = false
        sidebar.addSubview(addBottomBtn)

        let iconView = NSImageView()
        iconView.translatesAutoresizingMaskIntoConstraints = false
        if let p = Bundle.main.path(forResource: "AppIcon", ofType: "icns"), let img = NSImage(contentsOfFile: p) {
            iconView.image = img
        } else {
            iconView.image = NSImage(named: NSImage.applicationIconName)
        }
        let nameLabel = NSTextField(labelWithString: "飞牛 NAS")
        nameLabel.font = .systemFont(ofSize: 14, weight: .bold)
        let verLabel = NSTextField(labelWithString: "多账号 File Provider")
        verLabel.font = .systemFont(ofSize: 11)
        verLabel.textColor = .secondaryLabelColor
        iconView.widthAnchor.constraint(equalToConstant: 32).isActive = true
        iconView.heightAnchor.constraint(equalToConstant: 32).isActive = true
        nameLabel.translatesAutoresizingMaskIntoConstraints = false
        verLabel.translatesAutoresizingMaskIntoConstraints = false
        sidebar.addSubview(iconView)
        sidebar.addSubview(nameLabel)
        sidebar.addSubview(verLabel)

        let sideScroll = NSScrollView()
        sideScroll.hasVerticalScroller = true
        sideScroll.hasHorizontalScroller = false
        sideScroll.scrollerStyle = .overlay
        sideScroll.autohidesScrollers = true
        sideScroll.drawsBackground = false
        sideScroll.borderType = .noBorder
        sideScroll.translatesAutoresizingMaskIntoConstraints = false
        sidebar.addSubview(sideScroll)

        let sideDoc = FlippedDocView()
        sideDoc.translatesAutoresizingMaskIntoConstraints = false
        let sStack = NSStackView()
        sStack.orientation = .vertical
        sStack.alignment = .leading
        sStack.spacing = 2
        sStack.edgeInsets = NSEdgeInsets(top: 4, left: 10, bottom: 8, right: 10)
        sStack.translatesAutoresizingMaskIntoConstraints = false
        sideDoc.addSubview(sStack)
        sideScroll.documentView = sideDoc
        sidebarStack = sStack

        NSLayoutConstraint.activate([
            sidebar.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            sidebar.topAnchor.constraint(equalTo: root.topAnchor),
            sidebar.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            sidebar.widthAnchor.constraint(equalToConstant: 228),

            bottomBar.leadingAnchor.constraint(equalTo: sidebar.trailingAnchor),
            bottomBar.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            bottomBar.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            bottomBar.heightAnchor.constraint(equalToConstant: 30),

            sep.leadingAnchor.constraint(equalTo: bottomBar.leadingAnchor),
            sep.trailingAnchor.constraint(equalTo: bottomBar.trailingAnchor),
            sep.topAnchor.constraint(equalTo: bottomBar.topAnchor),

            scroll.leadingAnchor.constraint(equalTo: sidebar.trailingAnchor),
            scroll.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            scroll.topAnchor.constraint(equalTo: root.topAnchor),
            scroll.bottomAnchor.constraint(equalTo: sep.topAnchor),

            sideSep.leadingAnchor.constraint(equalTo: sidebar.trailingAnchor),
            sideSep.trailingAnchor.constraint(equalTo: sidebar.trailingAnchor),
            sideSep.topAnchor.constraint(equalTo: root.topAnchor),
            sideSep.bottomAnchor.constraint(equalTo: root.bottomAnchor),

            app.statusLabel.leadingAnchor.constraint(equalTo: bottomBar.leadingAnchor, constant: 28),
            app.statusLabel.trailingAnchor.constraint(equalTo: bottomBar.trailingAnchor, constant: -16),
            app.statusLabel.centerYAnchor.constraint(equalTo: bottomBar.centerYAnchor),

            iconView.leadingAnchor.constraint(equalTo: sidebar.leadingAnchor, constant: 16),
            iconView.topAnchor.constraint(equalTo: sidebar.topAnchor, constant: 18),
            nameLabel.leadingAnchor.constraint(equalTo: iconView.trailingAnchor, constant: 10),
            nameLabel.centerYAnchor.constraint(equalTo: iconView.centerYAnchor, constant: -8),
            verLabel.leadingAnchor.constraint(equalTo: nameLabel.leadingAnchor),
            verLabel.topAnchor.constraint(equalTo: nameLabel.bottomAnchor, constant: 2),

            addBottomBtn.leadingAnchor.constraint(equalTo: sidebar.leadingAnchor, constant: 16),
            addBottomBtn.trailingAnchor.constraint(equalTo: sidebar.trailingAnchor, constant: -16),
            addBottomBtn.bottomAnchor.constraint(equalTo: sidebar.bottomAnchor, constant: -12),
            addBottomBtn.heightAnchor.constraint(equalToConstant: 28),

            bottomNavStack.leadingAnchor.constraint(equalTo: sidebar.leadingAnchor),
            bottomNavStack.trailingAnchor.constraint(equalTo: sidebar.trailingAnchor),
            bottomNavStack.bottomAnchor.constraint(equalTo: addBottomBtn.topAnchor, constant: -6),

            bottomSep.leadingAnchor.constraint(equalTo: sidebar.leadingAnchor, constant: 12),
            bottomSep.trailingAnchor.constraint(equalTo: sidebar.trailingAnchor, constant: -12),
            bottomSep.bottomAnchor.constraint(equalTo: bottomNavStack.topAnchor),

            sideScroll.leadingAnchor.constraint(equalTo: sidebar.leadingAnchor),
            sideScroll.trailingAnchor.constraint(equalTo: sidebar.trailingAnchor),
            sideScroll.topAnchor.constraint(equalTo: iconView.bottomAnchor, constant: 12),
            sideScroll.bottomAnchor.constraint(equalTo: bottomSep.topAnchor),

            sStack.leadingAnchor.constraint(equalTo: sideDoc.leadingAnchor),
            sStack.trailingAnchor.constraint(equalTo: sideDoc.trailingAnchor),
            sStack.topAnchor.constraint(equalTo: sideDoc.topAnchor),
            sStack.bottomAnchor.constraint(equalTo: sideDoc.bottomAnchor),
            sideDoc.widthAnchor.constraint(equalTo: sideScroll.contentView.widthAnchor),
        ])

        let d = FlippedDocView()
        d.translatesAutoresizingMaskIntoConstraints = false
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 0
        stack.translatesAutoresizingMaskIntoConstraints = false
        d.addSubview(stack)
        scroll.documentView = d
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: d.leadingAnchor, constant: 28),
            stack.trailingAnchor.constraint(equalTo: d.trailingAnchor, constant: -28),
            stack.topAnchor.constraint(equalTo: d.topAnchor, constant: 22),
            stack.bottomAnchor.constraint(equalTo: d.bottomAnchor, constant: -28),
            d.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor),
        ])
        docView = d
        docStack = stack
        window = win
        window.isRestorable = false
        renderCurrentPage()
    }

    func windowWillClose(_ notification: Notification) {
        // 窗口与控制器常驻复用，避免在 AppKit close 回调栈内释放 self
        app.windowCreated = false
    }

    // MARK: - 导航与数据重载

    private func reloadAccountContext() {
        accounts = AccountStore.loadAccounts()
        if !accounts.contains(where: { $0.id == selectedAccountID }) {
            selectedAccountID = accounts.first?.id ?? AccountStore.defaultAccountID
        }
        accountConfig = SharedConfig.load(accountID: selectedAccountID)
            ?? (selectedAccountID == AccountStore.defaultAccountID ? SharedConfig.load() : nil)
        settings = ProviderSettings.effective(accountConfig?.settings)
        mountEntries = AccountStore.loadMountMap()
    }

    func reloadAccountsAndRender() {
        reloadAccountContext()
        renderCurrentPage()
    }

    private func rebuildSidebar() {
        for v in sidebarStack.arrangedSubviews { sidebarStack.removeArrangedSubview(v); v.removeFromSuperview() }

        let groupLabel = NSTextField(labelWithString: "账号")
        groupLabel.font = .systemFont(ofSize: 11, weight: .semibold)
        groupLabel.textColor = .secondaryLabelColor
        let labelWrap = NSView()
        labelWrap.translatesAutoresizingMaskIntoConstraints = false
        groupLabel.translatesAutoresizingMaskIntoConstraints = false
        labelWrap.addSubview(groupLabel)
        NSLayoutConstraint.activate([
            groupLabel.leadingAnchor.constraint(equalTo: labelWrap.leadingAnchor, constant: 12),
            groupLabel.topAnchor.constraint(equalTo: labelWrap.topAnchor, constant: 2),
            groupLabel.bottomAnchor.constraint(equalTo: labelWrap.bottomAnchor, constant: -4),
        ])
        sidebarStack.addArrangedSubview(labelWrap)
        labelWrap.widthAnchor.constraint(equalTo: sidebarStack.widthAnchor, constant: -20).isActive = true
        sidebarStack.setCustomSpacing(4, after: labelWrap)

        for acc in accounts {
            let title = acc.label.isEmpty ? acc.displayName : acc.label
            let item = SidebarNavItem(
                title: title,
                symbol: "externaldrive",
                dotColor: acc.enabled ? .systemGreen : NSColor.gray.withAlphaComponent(0.6),
                toolTipText: "\(acc.displayName) · \(acc.domainID)" + (acc.enabled ? "" : "（未挂载）")
            ) { [weak self] in
                guard let self else { return }
                self.selectedAccountID = acc.id
                self.page = .accountTab
                self.reloadAccountContext()
                self.renderCurrentPage()
            }
            let isCurrent = acc.id == selectedAccountID
            item.parentActive = isCurrent && page == .accountTab
            sidebarStack.addArrangedSubview(item)
            item.widthAnchor.constraint(equalTo: sidebarStack.widthAnchor, constant: -20).isActive = true

            if isCurrent {
                sidebarStack.setCustomSpacing(2, after: item)
                for (idx, title) in tabTitles.enumerated() {
                    let child = SidebarNavItem(title: title, symbol: tabSymbols[idx], indent: 26) { [weak self] in
                        guard let self else { return }
                        self.selectedAccountID = acc.id
                        self.reloadAccountContext()
                        self.renderTab(idx)
                    }
                    child.leafSelected = page == .accountTab && currentTab == idx
                    sidebarStack.addArrangedSubview(child)
                    child.widthAnchor.constraint(equalTo: sidebarStack.widthAnchor, constant: -20).isActive = true
                }
            }
        }
        if accounts.isEmpty {
            let empty = NSTextField(wrappingLabelWithString: "尚未添加账号，点击下方「＋ 添加账号」开始。")
            empty.font = .systemFont(ofSize: 11.5)
            empty.textColor = .secondaryLabelColor
            sidebarStack.addArrangedSubview(empty)
            empty.widthAnchor.constraint(equalTo: sidebarStack.widthAnchor, constant: -44).isActive = true
        }

        manageNavItem?.leafSelected = page == .accountsManage
        globalNavItem?.leafSelected = page == .global
    }

    func selectTabForSnapshot(_ index: Int) { renderTab(index) }

    func snapshotAllTabs(to dir: String) {
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        window.appearance = NSAppearance(named: .darkAqua)
        window.setFrameOrigin(NSPoint(x: -6000, y: -6000))
        window.orderBack(nil)
        for i in 0..<5 {
            selectTabForSnapshot(i)
            resetScrollToTop()
            captureWindow(window, to: URL(fileURLWithPath: "\(dir)/tab\(i).png"))
        }
        page = .accountsManage
        renderCurrentPage()
        resetScrollToTop()
        captureWindow(window, to: URL(fileURLWithPath: "\(dir)/accounts-manage.png"))

        page = .global
        renderCurrentPage()
        resetScrollToTop()
        captureWindow(window, to: URL(fileURLWithPath: "\(dir)/global.png"))

        window.appearance = NSAppearance(named: .aqua)
        page = .accountTab
        currentTab = 0
        renderCurrentPage()
        resetScrollToTop()
        captureWindow(window, to: URL(fileURLWithPath: "\(dir)/tab0-light.png"))
        window.appearance = NSAppearance(named: .darkAqua)

        // 离屏渲染添加账号弹窗（不进入 runModal，不触碰系统域状态）
        let prevAppAppearance = NSApp.appearance
        NSApp.appearance = NSAppearance(named: .darkAqua)
        let sheet = makeAddAccountWindow()
        sheet.appearance = NSAppearance(named: .darkAqua)
        sheet.setFrameOrigin(NSPoint(x: -6000, y: -6000))
        sheet.orderBack(nil)
        sheet.layoutIfNeeded()
        captureWindow(sheet, to: URL(fileURLWithPath: "\(dir)/add-account-sheet.png"))
        sheet.orderOut(nil)
        NSApp.appearance = prevAppAppearance
        window.orderOut(nil)
    }

    private func captureWindow(_ win: NSWindow, to url: URL) {
        win.layoutIfNeeded()
        win.contentView?.layoutSubtreeIfNeeded()
        guard let content = win.contentView,
              let rep = content.bitmapImageRepForCachingDisplay(in: content.bounds) else { return }
        content.cacheDisplay(in: content.bounds, to: rep)
        if let data = rep.representation(using: .png, properties: [:]) {
            try? data.write(to: url)
        }
    }

    private func renderCurrentPage() {
        reloadAccountContext()
        rebuildSidebar()
        for v in docStack.arrangedSubviews { docStack.removeArrangedSubview(v); v.removeFromSuperview() }
        intOptionValues.removeAll()
        strOptionValues.removeAll()

        switch page {
        case .accountTab:
            renderAccountTab(currentTab)
            window.title = "飞牛 NAS — \(accounts.first(where: { $0.id == selectedAccountID })?.label ?? "账号") · \(tabTitles[min(4, max(0, currentTab))])"
        case .accountsManage:
            renderAccountsManage()
            window.title = "飞牛 NAS — 账号管理"
        case .global:
            renderGlobal()
            window.title = "飞牛 NAS — 通用设置"
        }
        window.layoutIfNeeded()
        resetScrollToTop()
    }

    private func resetScrollToTop() {
        guard let scrollView else { return }
        scrollView.contentView.scroll(to: NSPoint(x: 0, y: 0))
        scrollView.reflectScrolledClipView(scrollView.contentView)
    }

    private func renderTab(_ index: Int) {
        currentTab = min(4, max(0, index))
        page = .accountTab
        renderCurrentPage()
    }

    // MARK: - 账号级页面

    private func currentAccountRecord() -> AccountInfo? {
        accounts.first { $0.id == selectedAccountID } ?? accountRecord(for: selectedAccountID)
    }

    private func currentMountPath() -> String {
        if let m = mountEntries.first(where: { $0.accountID == selectedAccountID && !$0.mountPath.isEmpty }) {
            return m.mountPath
        }
        if let acc = currentAccountRecord() {
            return NSHomeDirectory() + "/Library/CloudStorage/飞牛NAS-" + acc.displayName
        }
        return NSHomeDirectory() + "/Library/CloudStorage"
    }

    private func currentDomainForSignal() -> NSFileProviderDomain? {
        guard let acc = currentAccountRecord() else { return nil }
        let d = domainFor(account: acc)
        return NSFileProviderManager(for: d) != nil ? d : nil
    }

    private func renderAccountTab(_ index: Int) {
        let acc = currentAccountRecord()
        let context = acc.map { "\($0.label)  ·  \($0.domainID)" } ?? selectedAccountID
        let mountBadge: (String, NSColor) = (acc?.enabled == true) ? ("已启用挂载", .systemGreen) : ("未启用挂载", .secondaryLabelColor)

        switch index {
        case 0:
            addHeader("账户与连接", "配置当前账号的服务器地址与登录凭证，不影响其他已挂载账号。",
                      context: context, badge: mountBadge)
            if let acc {
                let lField = NSTextField(string: acc.label)
                let dField = NSTextField(string: acc.displayName)
                lField.font = .systemFont(ofSize: 12.5)
                dField.font = .systemFont(ofSize: 12.5)
                lField.translatesAutoresizingMaskIntoConstraints = false
                dField.translatesAutoresizingMaskIntoConstraints = false
                lField.widthAnchor.constraint(equalToConstant: 280).isActive = true
                dField.widthAnchor.constraint(equalToConstant: 280).isActive = true
                dField.toolTip = "对应 NSFileProviderDomain.displayName；不可含 / 或 :，各账号须唯一；保存或连接后原地更新（不卸载重建）"
                labelField = lField
                displayNameField = dField

                let brand = brandDisplayName
                let namingNote = "单账号时 Finder 侧边栏显示品牌名「\(brand)」，多账号时系统拼为「\(brand) — 域显示名」。"
                addCard("名称与 Finder 显示", [
                    fieldRow("账号备注名", "显示在左侧账号列表中，便于区分", lField),
                    infoRow("Finder 品牌名", brand),
                    fieldRow("域显示名", "目录名后缀；多账号时也作侧边栏后缀，各账号唯一", dField),
                    infoRow("挂载目录", currentMountPath()),
                ], note: namingNote + (selectedAccountID == AccountStore.defaultAccountID ? "默认域保留原域标识与原文件视图。" : ""))

                hostModeIsFnId = accountConfig?.effectiveFnId != nil
                savedHostText = accountConfig?.host ?? ""
                savedFnIdText = accountConfig?.fnId ?? ""
                let hostF = makeText(nil, key: "host", width: 220,
                                     initial: hostModeIsFnId ? savedFnIdText : savedHostText)
                let portF = makeText(nil, key: "port", width: 84, initial: String(accountConfig?.port ?? 5667))
                let userF = makeText(nil, key: "user", width: 280, initial: accountConfig?.username ?? "")
                let passF = makeSecure(nil, width: 280, initial: accountConfig?.password ?? "")
                hostF.placeholderString = hostModeIsFnId ? "输入 FN ID（如 photon）" : "192.168.x.x 或域名"
                portF.isHidden = hostModeIsFnId

                let modeSeg = NSSegmentedControl(labels: ["IP / 域名", "FN ID 远程"], trackingMode: .selectOne,
                                                 target: self, action: #selector(connModeChanged(_:)))
                modeSeg.font = .systemFont(ofSize: 12)
                modeSeg.selectedSegment = hostModeIsFnId ? 1 : 0
                modeSeg.translatesAutoresizingMaskIntoConstraints = false

                let colonLbl = NSTextField(labelWithString: ":")
                colonLbl.font = .systemFont(ofSize: 13, weight: .medium)
                colonLbl.textColor = .secondaryLabelColor
                colonLbl.isHidden = hostModeIsFnId
                accountColonLabel = colonLbl
                let hostPortStack = NSStackView(views: [hostF, colonLbl, portF])
                hostPortStack.orientation = .horizontal
                hostPortStack.spacing = 6
                hostPortStack.alignment = .centerY

                let connStack = NSStackView(views: [modeSeg, hostPortStack])
                connStack.orientation = .vertical
                connStack.alignment = .leading
                connStack.spacing = 8
                connStack.translatesAutoresizingMaskIntoConstraints = false

                let channelText: String = {
                    guard let cfg = accountConfig else { return "—" }
                    if cfg.effectiveFnId != nil {
                        if let st = SharedConfig.loadChannelStatus(accountID: selectedAccountID) {
                            return "\(st.channel) (\(st.endpoint))"
                        }
                        return "尚未连接（启用后自动显示当前通道）"
                    }
                    return "手动直连 (\(cfg.host):\(cfg.port))"
                }()

                addCard("服务器与登录凭证", [
                    fieldRow("连接方式与地址", "FN ID 优先局域网/公网直连，不可达时走中转并自动回切", connStack),
                    fieldRow("用户名", "决定挂载可访问的存储目录", userF),
                    fieldRow("密码", "留空则沿用已保存密码", passF),
                    infoRow("当前通道", channelText),
                ], note: "凭证仅写入 accounts/\(selectedAccountID)/config.json（0600）；回车静默保存，保存后约 2 秒热生效。",
                   footerLeft: [makeButton("卸载本账号挂载", #selector(disconnectPressed), destructive: true)],
                   footerRight: [
                       makeButton("仅保存凭证", #selector(saveOnlyPressed)),
                       makeButton("连接并启用该账号", #selector(connectPressed), primary: true),
                   ])
            } else {
                addCard("尚未添加账号", [
                    buttonRow("添加第一个 NAS 账号", "自动生成独立 domainID 与 accounts/<id>/ 隔离目录", [
                        makeButton("添加 NAS 账号", #selector(addAccountClicked), primary: true),
                    ]),
                ])
            }

        case 1:
            addHeader("Finder 与挂载", "管理跨卷命名、回收站保护、目录自动刷新与挂载入口。",
                      context: context, badge: mountBadge)
            addCard("文件与挂载行为", [
                toggleRow("跨卷同名目录自动消歧", "同名文件夹自动附加卷号后缀（如 Videos (vol1)）", key: "disambiguateEnabled", value: settings.disambiguateEnabled),
                toggleRow("删除时移入 NAS 回收站", "关闭后 Finder 删除将直接物理删除 NAS 文件", key: "moveToTrash", value: settings.moveToTrash),
            ])
            addCard("远端目录自动刷新", [
                popupRow("轮询刷新间隔", "后台轮询最近浏览的目录，自动刷新外部增删改", key: "dirRefreshSec", options: [("30 秒", 30), ("60 秒（默认）", 60), ("2 分钟", 120), ("5 分钟", 300), ("10 分钟", 600), ("关闭自动刷新", 0)], current: settings.dirRefreshSec),
                popupRow("增量刷新对账间隔", "enumerateChanges 时先查远端的最小间隔", key: "manualRefreshCooldownSec", options: [("1 秒", 1), ("3 秒（默认）", 3), ("5 秒", 5), ("10 秒", 10), ("关闭增量远端对账", 0)], current: settings.manualRefreshCooldownSec),
            ], footerRight: [makeButton("刷新本账号目录", #selector(refreshNowPressed))])
            addCard("挂载管理", [
                infoRow("挂载目录", currentMountPath()),
                infoRow("域显示名", acc?.displayName ?? "—"),
            ], note: "「唤醒同步」仅发送轻量 workingSet 信号，不触发全量重新导入，不影响其他账号。",
               footerRight: [
                   makeButton("在 Finder 中打开", #selector(openMountPressed)),
                   makeButton("唤醒同步", #selector(signalDomainPressed)),
               ])

        case 2:
            addHeader("传输与流式", "在线播放分片拉取、上传分块与网络请求超时，约 2 秒热生效。",
                      context: context, badge: mountBadge)
            addCard("按需分片拉取", [
                popupRow("最小预取块大小", "读取小段数据时最少拉取的字节数", key: "partialMinMB", options: [("1 MB", 1), ("2 MB（默认）", 2), ("4 MB", 4), ("8 MB", 8)], current: settings.partialMinMB),
                popupRow("单次拉取上限", "单次 HTTP Range 请求的最大跨度", key: "partialMaxMB", options: [("16 MB", 16), ("32 MB", 32), ("64 MB（默认）", 64), ("128 MB", 128)], current: settings.partialMaxMB),
                popupRow("分片下载超时", "单次 Range 请求超时后交还系统重试", key: "partialTimeoutSec", options: [("20 秒", 20), ("30 秒（默认）", 30), ("60 秒", 60)], current: settings.partialTimeoutSec),
            ])
            addCard("上传与网络请求", [
                popupRow("上传分块大小", "临时路径首块 + 最终路径续传的分块大小", key: "uploadChunkMB", options: [("4 MB", 4), ("8 MB", 8), ("10 MB（默认）", 10), ("16 MB", 16), ("32 MB", 32)], current: settings.uploadChunkMB),
                popupRow("API 接口请求超时", "file.ls / 登录等 HTTP 接口的超时时间", key: "requestTimeoutSec", options: [("30 秒", 30), ("60 秒（默认）", 60), ("120 秒", 120)], current: settings.requestTimeoutSec),
            ])

        case 3:
            addHeader("缩略图与预览", "NAS 缩略图档位回退策略与本地文档封面大小上限。",
                      context: context, badge: mountBadge)
            addCard("缩略图与预览", [
                popupRow("清晰度优先顺序", "按序自动回退并记住成功档位（按账号独立记忆）", key: "thumbQualityOrder", options: [("清晰优先（big→medium→small→list）", "clear"), ("均衡（medium→small→big→list）", "balanced"), ("省流优先（list→small→medium→big）", "save")], current: settings.thumbQualityOrder),
                popupRow("本地文档缩略图上限", "无封面文档本地生成缩略图的大小上限", key: "localThumbMaxMB", options: [("32 MB", 32), ("64 MB（默认）", 64), ("128 MB", 128), ("关闭本地生成", 0)], current: settings.localThumbMaxMB),
            ], note: "多账号共用扩展进程，「重新加载配置」通过刷新 mtime 与唤醒工作集触发热重载，无需结束扩展进程。",
               footerRight: [makeButton("重新加载配置", #selector(restartExtensionPressed))])

        default:
            addHeader("高级与维护", "异常尺寸自愈、数据目录与诊断导出。",
                      context: context, badge: mountBadge)
            addCard("异常尺寸自愈", [
                popupRow("异常小文件预检阈值", "小于该尺寸拉取前查真实大小，防错误页污染大小", key: "healThresholdKB", options: [("1 KB（默认）", 1), ("4 KB", 4), ("关闭自动预检", 0)], current: settings.healThresholdKB),
                popupRow("尺寸预检节流间隔", "同一路径两次尺寸查询的最小间隔", key: "healCooldownSec", options: [("30 秒", 30), ("60 秒（默认）", 60), ("300 秒", 300)], current: settings.healCooldownSec),
            ])
            addCard("数据与诊断", [
                infoRow("数据目录", SharedConfig.accountDir(selectedAccountID)),
            ], note: "诊断导出自动屏蔽所有密码字段。Spotlight 免物化、后台空闲退出等全局项在左侧「通用设置」配置。",
               footerRight: [
                   makeButton("导出诊断信息", #selector(exportDiagnosticsPressed)),
                   makeButton("打开数据目录", #selector(openAccountDataDirPressed)),
               ])
        }
    }

    private func renderAccountsManage() {
        addHeader("账号管理", "每个 NAS 账号对应独立的域标识与本地配置目录，可在同一扩展进程中并存。",
                  badge: ("\(accounts.count) 个账号", .controlAccentColor))
        addCard("添加与检测", [
            buttonRow("多账号挂载", "停用只卸载该账号自己的挂载，不影响其他账号", [
                makeButton("＋ 添加 NAS 账号", #selector(addAccountClicked), primary: true),
                makeButton("全部测试连接", #selector(testAllAccountsPressed)),
            ]),
        ])

        for acc in accounts {
            let cfg = SharedConfig.load(accountID: acc.id) ?? (acc.id == AccountStore.defaultAccountID ? SharedConfig.load() : nil)
            let mp = mountEntries.first { $0.accountID == acc.id }?.mountPath
                ?? (NSHomeDirectory() + "/Library/CloudStorage/飞牛NAS-" + acc.displayName)
            let sw = NSSwitch()
            sw.state = acc.enabled ? .on : .off
            sw.target = self
            sw.action = #selector(accountEnabledSwitchChanged(_:))
            sw.identifier = NSUserInterfaceItemIdentifier(acc.id)

            let editB = makeAccountButton("编辑设置", #selector(editAccountPressed), accountID: acc.id)
            let openB = makeAccountButton("在 Finder 中显示", #selector(openAccountMountPressed), accountID: acc.id)
            let removeB = makeAccountButton("移除账号…", #selector(removeAccountPressed), accountID: acc.id, destructive: true)

            let serverText = cfg.map { c -> String in
                if let fnId = c.effectiveFnId { return "\(c.username) @ FN ID: \(fnId)" }
                return "\(c.username) @ \(c.host):\(c.port)"
            } ?? "（尚未保存凭证）"
            let channelText: String = {
                guard let c = cfg else { return "—" }
                if c.effectiveFnId == nil { return "手动直连" }
                if let st = SharedConfig.loadChannelStatus(accountID: acc.id) {
                    return "\(st.channel) (\(st.endpoint))"
                }
                return "尚未连接"
            }()
            addCard(acc.label, [
                infoRow("服务器", serverText),
                infoRow("当前通道", channelText),
                infoRow("挂载目录", mp),
                infoRow("域标识", acc.domainID),
            ], note: (acc.id == AccountStore.defaultAccountID ? "默认域平滑迁移账号 · " : "") + "域显示名：\(acc.displayName)",
               footerLeft: [labeledSwitchControl(sw, label: "启用挂载")],
               footerRight: [editB, openB, removeB])
        }

        addCard("隔离与共存说明", [
            noteRow("域隔离", "独立 domainID、displayName 与 NSFileProviderManager 信号目标。"),
            noteRow("文件与进程内隔离", "配置、目录缓存、下载状态与 ItemPathMap 均按账号 / 域隔离；移除账号仅备份本地目录，绝不触碰 NAS 文件。"),
        ])
    }

    private func renderGlobal() {
        let g = GlobalSettingsStore.current
        addHeader("通用设置", "跨账号共享的全局参数保存在 global-settings.json 中，所有账号自动合并生效。")
        addCard("后台与系统", [
            toggleRow("阻止 Spotlight 索引拉取文件", "免物化 mdworker 进程，防止索引触发整文件下载", key: "global_spotlightNoMat", value: g.spotlightNoMat),
            popupRow("后台服务空闲自动退出", "右键服务静默拉起宿主后，空闲多久自动退出", key: "global_idleExitMinutes", options: [("1 分钟", 1), ("5 分钟（默认）", 5), ("15 分钟", 15), ("30 分钟", 30), ("永不自动退出", 0)], current: g.idleExitMinutes),
            popupRow("播放器顺序偏好", "全局播放器偏好，合并进各账号有效设置", key: "global_playerOrder", options: [("自动（auto）", "auto"), ("系统默认（default）", "default")], current: g.playerOrder),
        ])
        addCard("跨账号参数同步", [
            infoRow("当前源账号", accounts.first(where: { $0.id == selectedAccountID })?.label ?? selectedAccountID),
        ], note: "将源账号的分片、上传与缩略图参数复制到其他全部账号；不改动各账号凭证与删除/刷新策略。",
           footerRight: [makeButton("同步到全部其他账号", #selector(syncTransferToAllPressed))])
        addCard("数据与诊断", [
            infoRow("扩展数据目录", SharedConfig.appSupportDir),
        ], footerRight: [
            makeButton("导出诊断信息", #selector(exportDiagnosticsPressed)),
            makeButton("打开数据目录", #selector(openDataDirPressed)),
        ])
    }

    // MARK: - 控件动作

    @objc private func popupChanged(_ sender: NSPopUpButton) {
        guard let key = sender.identifier?.rawValue else { return }
        let idx = sender.indexOfSelectedItem
        if key.hasPrefix("global_") {
            let subKey = String(key.dropFirst("global_".count))
            GlobalSettingsStore.update { g in
                if subKey == "idleExitMinutes", let vals = intOptionValues[key], idx >= 0, idx < vals.count {
                    g.idleExitMinutes = vals[idx]
                } else if subKey == "playerOrder", let vals = strOptionValues[key], idx >= 0, idx < vals.count {
                    g.playerOrder = vals[idx]
                }
            }
            if subKey == "idleExitMinutes" { app.resetIdleExitTimer() }
            app.setStatus("已保存通用设置（约 2 秒内同步至所有账号）", .systemGreen)
            return
        }
        if let kp = intKeys[key], idx >= 0, idx < (intOptionValues[key]?.count ?? 0) {
            settings[keyPath: kp] = intOptionValues[key]![idx]
        } else if let kp = strKeys[key], idx >= 0, idx < (strOptionValues[key]?.count ?? 0) {
            settings[keyPath: kp] = strOptionValues[key]![idx]
        } else { return }
        saveSettings()
    }

    @objc private func toggleChanged(_ sender: NSSwitch) {
        guard let key = sender.identifier?.rawValue else { return }
        let on = sender.state == .on
        if key == "global_spotlightNoMat" {
            GlobalSettingsStore.update { $0.spotlightNoMat = on }
            applySpotlightDefaults()
            app.setStatus("已更新全局 Spotlight 免物化设置", .systemGreen)
            return
        }
        guard let kp = boolKeys[key] else { return }
        if key == "moveToTrash" && !on {
            let alert = NSAlert()
            alert.messageText = "关闭回收站保护？"
            alert.informativeText = "关闭后，在 Finder 中删除本账号 NAS 上的文件将直接执行远端物理删除，无法从回收站恢复。"
            alert.addButton(withTitle: "保持回收站保护")
            alert.addButton(withTitle: "确认关闭保护")
            alert.buttons.last?.hasDestructiveAction = true
            if alert.runModal() != .alertSecondButtonReturn {
                sender.state = .on
                return
            }
        }
        settings[keyPath: kp] = on
        saveSettings()
    }

    @objc private func accountEnabledSwitchChanged(_ sender: NSSwitch) {
        let accountID = sender.identifier?.rawValue ?? ""
        guard !accountID.isEmpty else { return }
        if sender.state == .on {
            enableAccountDomain(accountID: accountID) { [weak self] error in
                DispatchQueue.main.async {
                    guard let self else { return }
                    self.app.setStatus(error == nil ? "✅ 已启用该账号挂载" : "启用失败: \(error!.localizedDescription)", error == nil ? .systemGreen : .systemRed)
                    self.reloadAccountsAndRender()
                }
            }
        } else {
            disableAccountDomain(accountID: accountID) { [weak self] _ in
                DispatchQueue.main.async {
                    guard let self else { return }
                    self.app.setStatus("已停用该账号挂载（保留凭证与本地目录）", .systemGreen)
                    self.reloadAccountsAndRender()
                }
            }
        }
    }

    private func makeAccountButton(_ title: String, _ action: Selector, accountID: String, primary: Bool = false, destructive: Bool = false) -> NSButton {
        if primary {
            return FnAccentButton(title: title, target: self, action: action)
        }
        let b = AccountButton(title: title, target: self, action: action)
        b.accountID = accountID
        b.bezelStyle = .rounded
        b.font = .systemFont(ofSize: 12.5)
        if destructive {
            b.attributedTitle = NSAttributedString(string: title, attributes: [
                .foregroundColor: NSColor.systemRed,
                .font: NSFont.systemFont(ofSize: 12.5),
            ])
        }
        return b
    }

    func connectSelectedAccount() {
        saveOrConnectFromFields(reconnect: true)
    }

    @objc private func connectPressed() {
        saveOrConnectFromFields(reconnect: true)
    }

    @objc private func connModeChanged(_ sender: NSSegmentedControl) {
        let toFnId = sender.selectedSegment == 1
        guard toFnId != hostModeIsFnId else { return }
        if hostModeIsFnId {
            savedFnIdText = app.hostField.stringValue
            app.hostField.stringValue = savedHostText
            app.hostField.placeholderString = "192.168.x.x 或域名"
        } else {
            savedHostText = app.hostField.stringValue
            app.hostField.stringValue = savedFnIdText
            app.hostField.placeholderString = "输入 FN ID（如 photon）"
        }
        hostModeIsFnId = toFnId
        app.portField?.isHidden = toFnId
        accountColonLabel?.isHidden = toFnId
    }

    private func currentConnectionInput() -> (host: String, port: Int, fnId: String?) {
        let raw = app.hostField?.stringValue.trimmingCharacters(in: .whitespaces) ?? ""
        if hostModeIsFnId {
            let p = Int(app.portField?.stringValue ?? "") ?? 5667
            return ("", p, raw.isEmpty ? nil : raw)
        }
        let port = Int(app.portField?.stringValue ?? "") ?? -1
        return (raw, port, nil)
    }

    private func saveOrConnectFromFields(reconnect: Bool) {
        let input = currentConnectionInput()
        if input.fnId == nil, input.port <= 0 {
            app.setStatus("端口无效，未保存", .red); return
        }
        let fallbackLabel = input.fnId ?? input.host
        let label = labelField?.stringValue ?? currentAccountRecord()?.label ?? fallbackLabel
        let displayName = displayNameField?.stringValue ?? currentAccountRecord()?.displayName ?? ""
        app.setStatus(reconnect ? "正在测试登录并启用本账号…" : "正在保存本账号配置…", .secondaryLabelColor)
        app.saveOrConnectAccount(accountID: selectedAccountID, host: input.host, port: input.port,
                                 username: app.userField.stringValue, password: app.passField.stringValue,
                                 fnId: input.fnId,
                                 label: label, displayName: displayName, reconnect: reconnect) { [weak self] ok, msg in
            guard let self else { return }
            self.app.setStatus(msg, ok ? .systemGreen : .systemRed)
            self.reloadAccountsAndRender()
        }
    }

    @objc private func disconnectPressed() { app.disconnect(nil) }

    @objc private func saveOnlyPressed() {
        saveOrConnectFromFields(reconnect: false)
    }

    @objc private func openMountPressed() {
        openMountFolder(forAccountID: selectedAccountID)
    }

    private func openMountFolder(forAccountID accountID: String) {
        let fm = FileManager.default
        if let mp = AccountStore.loadMountMap().first(where: { $0.accountID == accountID })?.mountPath,
           fm.fileExists(atPath: mp) {
            NSWorkspace.shared.open(URL(fileURLWithPath: mp))
            return
        }
        if let acc = accounts.first(where: { $0.id == accountID }) {
            for name in ["飞牛NAS-" + acc.displayName, "FnNAS-" + acc.displayName, acc.displayName] {
                let candidate = NSHomeDirectory() + "/Library/CloudStorage/" + name
                if fm.fileExists(atPath: candidate) {
                    NSWorkspace.shared.open(URL(fileURLWithPath: candidate))
                    return
                }
            }
        }
        NSWorkspace.shared.open(URL(fileURLWithPath: NSHomeDirectory() + "/Library/CloudStorage"))
    }

    @objc private func signalDomainPressed() {
        guard let domain = currentDomainForSignal(), let mgr = NSFileProviderManager(for: domain) else {
            app.setStatus("本账号域未注册，请先点击「连接并启用该账号」", .systemOrange)
            return
        }
        mgr.signalEnumerator(for: .workingSet) { [weak self] error in
            DispatchQueue.main.async {
                self?.app.setStatus(error == nil ? "✅ 已向本账号域发送枚举唤醒信号" : "信号失败: \(error!.localizedDescription)",
                                    error == nil ? .systemGreen : .systemRed)
            }
        }
    }

    @objc private func refreshNowPressed() {
        let accountID = selectedAccountID
        app.setStatus("正在从 NAS 拉取本账号目录并刷新 Finder…", .systemBlue)
        DispatchQueue.global().async { [weak self] in
            let resp = performRemoteRefresh(target: nil, accountID: accountID)
            DispatchQueue.main.async {
                guard let self else { return }
                if let resp {
                    self.app.setStatus((resp.ok ? "✅ " : "❌ ") + resp.summary, resp.ok ? .systemGreen : .systemRed)
                } else {
                    self.app.setStatus("刷新超时：请确认已启用本账号 Finder 集成（可先打开一次挂载目录）", .systemOrange)
                }
            }
        }
    }

    @objc private func restartExtensionPressed() {
        // 不杀共享扩展进程：重写本账号 config.json 更新 mtime 触发 ensureClient 热重载，并唤醒本域
        saveSettings()
        signalDomainPressed()
        app.setStatus("✅ 已刷新本账号配置修改时间并唤醒本账号枚举（热重载 ≤2 秒）", .systemGreen)
    }

    @objc private func openAccountDataDirPressed() {
        let p = SharedConfig.accountDir(selectedAccountID)
        try? FileManager.default.createDirectory(atPath: p, withIntermediateDirectories: true)
        NSWorkspace.shared.open(URL(fileURLWithPath: p))
    }

    @objc private func openDataDirPressed() {
        let p = SharedConfig.appSupportDir
        try? FileManager.default.createDirectory(atPath: p, withIntermediateDirectories: true)
        NSWorkspace.shared.open(URL(fileURLWithPath: p))
    }

    // MARK: - 账号管理动作

    @objc private func editAccountPressed(_ sender: NSButton) {
        guard let id = (sender as? AccountButton)?.accountID else { return }
        selectedAccountID = id
        page = .accountTab
        currentTab = 0
        reloadAccountContext()
        renderCurrentPage()
    }

    @objc private func openAccountMountPressed(_ sender: NSButton) {
        guard let id = (sender as? AccountButton)?.accountID else { return }
        openMountFolder(forAccountID: id)
    }

    @objc private func removeAccountPressed(_ sender: NSButton) {
        guard let id = (sender as? AccountButton)?.accountID else { return }
        let label = accounts.first { $0.id == id }?.label ?? id
        let alert = NSAlert()
        alert.messageText = "移除账号「\(label)」？"
        alert.informativeText = "仅会卸载该账号自己的 Finder 域并从 accounts.json 移除，本地配置目录会移动到 RemovedAccounts/ 备份（可恢复）。不会触碰 NAS 远端任何文件，也不会影响其他账号的挂载与数据。"
        alert.addButton(withTitle: "取消")
        alert.addButton(withTitle: "移除并备份本地配置")
        alert.buttons.last?.hasDestructiveAction = true
        guard alert.runModal() == .alertSecondButtonReturn else { return }
        removeAccountCompletely(accountID: id) { [weak self] _ in
            DispatchQueue.main.async {
                guard let self else { return }
                self.app.setStatus("已移除账号 \(label)，本地目录已备份到 RemovedAccounts", .systemGreen)
                self.reloadAccountsAndRender()
            }
        }
    }

    @objc private func testAllAccountsPressed() {
        let list = accounts
        app.setStatus("正在逐个测试 \(list.count) 个账号连接（只读登录）…", .systemBlue)
        Task {
            var ok = 0
            var failed: [String] = []
            for acc in list {
                guard let cfg = loadConfigForAccount(acc.id) else {
                    failed.append("\(acc.label)(无配置)")
                    continue
                }
                do {
                    let c = FnOSClient(config: cfg)
                    try await c.login()
                    ok += 1
                } catch {
                    failed.append("\(acc.label)(失败)")
                }
            }
            await MainActor.run {
                let summary = "连接测试完成：成功 \(ok)/\(list.count)" + (failed.isEmpty ? "" : "；失败：" + failed.joined(separator: ", "))
                self.app.setStatus(summary, failed.isEmpty ? .systemGreen : .systemOrange)
            }
        }
    }

    @objc private func syncTransferToAllPressed() {
        let source = settings
        let others = accounts.filter { $0.id != selectedAccountID }
        var updated = 0
        for acc in others {
            guard var cfg = loadConfigForAccount(acc.id) else { continue }
            var s = cfg.settings ?? .defaults
            s.partialMinMB = source.partialMinMB
            s.partialMaxMB = source.partialMaxMB
            s.partialTimeoutSec = source.partialTimeoutSec
            s.uploadChunkMB = source.uploadChunkMB
            s.thumbQualityOrder = source.thumbQualityOrder
            s.localThumbMaxMB = source.localThumbMaxMB
            s.thumbDirCacheTTLMin = source.thumbDirCacheTTLMin
            s.dlConcurrency = source.dlConcurrency
            s.dlChunkMB = source.dlChunkMB
            cfg.settings = s
            try? SharedConfig.save(cfg, accountID: acc.id)
            updated += 1
        }
        app.setStatus(updated == 0 ? "没有其他可同步的账号（参数未变更）" : "✅ 已将分片/上传/缩略图参数同步到 \(updated) 个其他账号", .systemGreen)
    }

    @objc private func exportDiagnosticsPressed() {
        let export: [[String: Any]] = accounts.map { acc in
            let cfg = loadConfigForAccount(acc.id)
            return [
                "id": acc.id,
                "label": acc.label,
                "domainID": acc.domainID,
                "displayName": acc.displayName,
                "enabled": acc.enabled,
                "host": cfg?.host ?? "",
                "port": cfg?.port ?? 0,
                "fnId": cfg?.effectiveFnId ?? "",
                "channel": SharedConfig.loadChannelStatus(accountID: acc.id).map { "\($0.channel) (\($0.endpoint))" } ?? "",
                "username": cfg?.username ?? "",
                "password": cfg == nil ? "" : "***",
                "mountPath": AccountStore.mountPath(forAccountID: acc.id) ?? "",
                "settings": (try? JSONSerialization.jsonObject(with: JSONEncoder().encode(cfg?.settings ?? .defaults))) as Any? ?? [:],
            ] as [String: Any]
        }
        let root: [String: Any] = [
            "exportedAt": ISO8601DateFormatter().string(from: Date()),
            "globalSettings": (try? JSONSerialization.jsonObject(with: JSONEncoder().encode(GlobalSettingsStore.current))) as Any? ?? [:],
            "accounts": export,
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: root, options: [.prettyPrinted, .sortedKeys]) else { return }
        let url = URL(fileURLWithPath: SharedConfig.appSupportDir + "/diagnostics.json")
        do {
            try FileManager.default.createDirectory(atPath: SharedConfig.appSupportDir, withIntermediateDirectories: true)
            try data.write(to: url, options: .atomic)
            NSWorkspace.shared.activateFileViewerSelecting([url])
            app.setStatus("✅ 诊断信息已导出（密码已脱敏）", .systemGreen)
        } catch {
            app.setStatus("导出失败: \(error.localizedDescription)", .systemRed)
        }
    }

    // MARK: - 添加账号弹窗

    private func makeAddAccountWindow() -> NSWindow {
        let refs = AddSheetRefs()
        addSheetRefs = refs
        refs.copyParams.state = .on
        refs.copyParams.target = self
        refs.copyParams.font = .systemFont(ofSize: 12.5)

        let contentW: CGFloat = 600
        let pad: CGFloat = 24
        let innerW = contentW - pad * 2
        let win = NSWindow(contentRect: NSRect(x: 0, y: 0, width: contentW, height: 480),
                           styleMask: [.titled], backing: .buffered, defer: false)
        win.title = "添加 NAS 账号"
        let root = NSView()
        root.wantsLayer = true
        root.layer?.backgroundColor = NSColor.windowBackgroundColor.cgColor
        win.backgroundColor = .windowBackgroundColor
        win.contentView = root

        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 0
        stack.edgeInsets = NSEdgeInsets(top: 22, left: pad, bottom: 22, right: pad)
        stack.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(stack)

        func fieldWidth(_ f: NSTextField, _ w: CGFloat) {
            f.font = .systemFont(ofSize: 12.5)
            f.translatesAutoresizingMaskIntoConstraints = false
            f.widthAnchor.constraint(equalToConstant: w).isActive = true
        }
        fieldWidth(refs.note, 280)
        fieldWidth(refs.host, 190)
        fieldWidth(refs.port, 80)
        fieldWidth(refs.user, 280)
        fieldWidth(refs.pass, 280)
        fieldWidth(refs.mountName, 280)

        refs.note.target = self
        refs.note.action = #selector(sheetNoteEdited)
        refs.mountName.target = self
        refs.mountName.action = #selector(sheetMountEdited)

        func sheetRow(_ title: String, _ sub: String, _ ctrl: NSView) -> NSView {
            let r = wrapRow(title, sub, ctrl)
            r.widthAnchor.constraint(equalToConstant: innerW).isActive = true
            return r
        }

        let titleLabel = NSTextField(labelWithString: "新建独立域挂载的 fnOS 账号")
        titleLabel.font = .systemFont(ofSize: 19, weight: .bold)
        titleLabel.textColor = .labelColor
        let subLabel = NSTextField(labelWithString: "登录通过后自动注册独立 Finder 域，域显示名各账号唯一。")
        subLabel.font = .systemFont(ofSize: 12)
        subLabel.textColor = .secondaryLabelColor

        refs.modeSeg.font = .systemFont(ofSize: 12)
        refs.modeSeg.selectedSegment = 0
        refs.modeSeg.target = self
        refs.modeSeg.action = #selector(addSheetModeChanged(_:))
        refs.modeSeg.translatesAutoresizingMaskIntoConstraints = false

        refs.colon.font = .systemFont(ofSize: 13, weight: .medium)
        refs.colon.textColor = .secondaryLabelColor
        let hostPort = NSStackView(views: [refs.host, refs.colon, refs.port])
        hostPort.orientation = .horizontal
        hostPort.spacing = 6
        hostPort.alignment = .centerY

        let connStack = NSStackView(views: [refs.modeSeg, hostPort])
        connStack.orientation = .vertical
        connStack.alignment = .leading
        connStack.spacing = 8

        let card = SettingsCardView()
        let cardStack = NSStackView()
        cardStack.orientation = .vertical
        cardStack.alignment = .leading
        cardStack.spacing = 0
        cardStack.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(cardStack)
        NSLayoutConstraint.activate([
            card.widthAnchor.constraint(equalToConstant: innerW),
            cardStack.leadingAnchor.constraint(equalTo: card.leadingAnchor),
            cardStack.trailingAnchor.constraint(equalTo: card.trailingAnchor),
            cardStack.topAnchor.constraint(equalTo: card.topAnchor),
            cardStack.bottomAnchor.constraint(equalTo: card.bottomAnchor),
        ])
        let formRows: [NSView] = [
            sheetRow("账号备注名", "显示在左侧账号列表中", refs.note),
            sheetRow("连接地址", "IP 模式填主机端口；FN ID 模式填 FN ID 即可", connStack),
            sheetRow("用户名", "决定可访问的存储目录", refs.user),
            sheetRow("密码", "仅写入本账号 config.json（0600）", refs.pass),
            sheetRow("域显示名", "目录后缀与多账号侧边栏后缀（勿含 / :）", refs.mountName),
        ]
        for (i, r) in formRows.enumerated() {
            cardStack.addArrangedSubview(r)
            r.widthAnchor.constraint(equalTo: cardStack.widthAnchor).isActive = true
            if i < formRows.count - 1 {
                let sep = makeSeparator(inset: 18)
                cardStack.addArrangedSubview(sep)
                sep.widthAnchor.constraint(equalTo: cardStack.widthAnchor).isActive = true
            }
        }

        let checkWrap = NSView()
        checkWrap.translatesAutoresizingMaskIntoConstraints = false
        checkWrap.heightAnchor.constraint(equalToConstant: 30).isActive = true
        refs.copyParams.translatesAutoresizingMaskIntoConstraints = false
        checkWrap.addSubview(refs.copyParams)
        NSLayoutConstraint.activate([
            refs.copyParams.leadingAnchor.constraint(equalTo: checkWrap.leadingAnchor),
            refs.copyParams.centerYAnchor.constraint(equalTo: checkWrap.centerYAnchor),
        ])

        refs.status.font = .systemFont(ofSize: 11.5)
        refs.status.textColor = .secondaryLabelColor
        refs.status.preferredMaxLayoutWidth = innerW
        refs.status.maximumNumberOfLines = 1
        refs.status.lineBreakMode = .byTruncatingTail

        let cancelB = makeButton("取消", #selector(cancelAddSheet))
        let okB = makeButton("测试登录并添加", #selector(submitAddSheet), primary: true)
        okB.keyEquivalent = "\r"
        let btnStack = NSStackView(views: [cancelB, okB])
        btnStack.orientation = .horizontal
        btnStack.spacing = 8

        let btnWrap = NSView()
        btnWrap.translatesAutoresizingMaskIntoConstraints = false
        btnWrap.heightAnchor.constraint(equalToConstant: 30).isActive = true
        btnStack.translatesAutoresizingMaskIntoConstraints = false
        btnWrap.addSubview(btnStack)
        NSLayoutConstraint.activate([
            btnStack.trailingAnchor.constraint(equalTo: btnWrap.trailingAnchor),
            btnStack.centerYAnchor.constraint(equalTo: btnWrap.centerYAnchor),
        ])

        let items: [NSView] = [titleLabel, subLabel, card, checkWrap, refs.status, btnWrap]
        for v in items {
            stack.addArrangedSubview(v)
            v.widthAnchor.constraint(equalToConstant: innerW).isActive = true
        }
        stack.setCustomSpacing(5, after: titleLabel)
        stack.setCustomSpacing(14, after: subLabel)
        stack.setCustomSpacing(8, after: card)
        stack.setCustomSpacing(10, after: checkWrap)
        stack.setCustomSpacing(8, after: refs.status)

        root.layoutSubtreeIfNeeded()
        let totalH = ceil(stack.fittingSize.height)
        win.setContentSize(NSSize(width: contentW, height: totalH))
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            stack.topAnchor.constraint(equalTo: root.topAnchor),
        ])
        win.center()
        return win
    }

    @objc private func addAccountClicked() {
        let sheet = makeAddAccountWindow()
        addSheetWindow = sheet
        NSApp.runModal(for: sheet)
        sheet.orderOut(nil)
        addSheetWindow = nil
    }

    @objc private func sheetNoteEdited() {
        guard let refs = addSheetRefs, !refs.mountEditedManually else { return }
        let note = refs.note.stringValue.trimmingCharacters(in: .whitespaces)
        if !note.isEmpty { refs.mountName.stringValue = "飞牛NAS - \(note)" }
    }

    @objc private func addSheetModeChanged(_ sender: NSSegmentedControl) {
        guard let refs = addSheetRefs else { return }
        let fnIdMode = sender.selectedSegment == 1
        refs.port.isHidden = fnIdMode
        refs.colon.isHidden = fnIdMode
        refs.host.placeholderString = fnIdMode ? "输入 FN ID（如 photon）" : "192.168.x.x 或域名"
    }

    @objc private func sheetMountEdited() {
        addSheetRefs?.mountEditedManually = true
    }

    @objc private func cancelAddSheet() {
        NSApp.stopModal(withCode: .cancel)
        addSheetWindow?.orderOut(nil)
        addSheetWindow = nil
    }

    @objc private func submitAddSheet() {
        guard let refs = addSheetRefs else { return }
        let label = refs.note.stringValue.trimmingCharacters(in: .whitespaces)
        let isFnId = refs.modeSeg.selectedSegment == 1
        let host = refs.host.stringValue.trimmingCharacters(in: .whitespaces)
        let user = refs.user.stringValue.trimmingCharacters(in: .whitespaces)
        let pass = refs.pass.stringValue
        let displayName = refs.mountName.stringValue.trimmingCharacters(in: .whitespaces)
        let mountAuto = label.isEmpty ? "飞牛NAS - \(host)" : "飞牛NAS - \(label)"
        let finalDisplay = displayName.isEmpty ? mountAuto : displayName

        let port = Int(refs.port.stringValue) ?? 5667
        guard !host.isEmpty, !user.isEmpty, !pass.isEmpty, (isFnId || (port > 0 && port <= 65535)) else {
            refs.status.stringValue = isFnId ? "请完整填写 FN ID、用户名和密码。" : "请完整填写主机、有效端口、用户名和密码。"
            refs.status.textColor = .systemRed
            return
        }
        let id = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        let domainID = "com.guobin.fnnas.acct.\(id)"
        let finalLabel = label.isEmpty ? host : label
        if let err = AccountStore.validateNewAccount(label: finalLabel, domainID: domainID, displayName: finalDisplay) {
            refs.status.stringValue = err
            refs.status.textColor = .systemRed
            return
        }

        refs.status.stringValue = isFnId ? "正在通过 FN ID 定位并登录 \(host)…" : "正在测试登录 \(host):\(port)…"
        refs.status.textColor = .secondaryLabelColor
        var cfg = FnOSConfig(host: isFnId ? "" : host, port: isFnId ? 5667 : port,
                             username: user, password: pass, fnId: isFnId ? host : nil)
        cfg.settings = refs.copyParams.state == .on ? settings : .defaults

        Task {
            do {
                let client = FnOSClient(config: cfg, accountID: id)
                try await client.login()
                let acc = AccountInfo(id: id, label: finalLabel, domainID: domainID,
                                      displayName: finalDisplay, enabled: true)
                try SharedConfig.save(cfg, accountID: id)
                AccountStore.mutateAccounts { $0.append(acc) }
                NSFileProviderManager.add(domainFor(account: acc)) { error in
                    DispatchQueue.main.async {
                        NSApp.stopModal(withCode: .OK)
                        self.addSheetWindow?.orderOut(nil)
                        self.addSheetWindow = nil
                        AccountStore.mutateAccounts { list in
                            if let i = list.firstIndex(where: { $0.id == id }) { list[i].enabled = (error == nil) }
                        }
                        if let error {
                            self.app.setStatus("账号配置已保存，但域注册失败: \(error.localizedDescription)", .systemOrange)
                        } else {
                            self.app.setStatus("✅ 已添加并启用账号「\(acc.label)」", .systemGreen)
                        }
                        DispatchQueue.global().async { AccountStore.refreshMountMap() }
                        self.selectedAccountID = id
                        self.page = .accountTab
                        self.currentTab = 0
                        self.reloadAccountsAndRender()
                    }
                }
            } catch {
                DispatchQueue.main.async {
                    refs.status.stringValue = "登录失败：\(error.localizedDescription)"
                    refs.status.textColor = .systemRed
                    let alert = NSAlert()
                    alert.messageText = "添加账号失败：无法登录 NAS"
                    alert.informativeText = error.localizedDescription
                    alert.addButton(withTitle: "好")
                    alert.runModal()
                }
            }
        }
    }

    // MARK: - 保存与工具

    private func saveSettings() {
        var cfg = accountConfig ?? loadConfigForAccount(selectedAccountID) ?? FnOSConfig(host: "", port: 5667, username: "", password: "")
        // 若凭证输入框已有新内容则一并更新，但不因下拉框改动覆盖其他账号字段
        if page == .accountTab, currentTab == 0, app.hostField != nil {
            let input = currentConnectionInput()
            if input.fnId != nil || !input.host.isEmpty {
                cfg.host = input.host
                cfg.port = input.fnId != nil ? 5667 : input.port
                cfg.fnId = input.fnId
            }
        }
        if let hf = app.userField, !hf.stringValue.isEmpty { cfg.username = hf.stringValue.trimmingCharacters(in: .whitespaces) }
        if let pf = app.passField, !pf.stringValue.isEmpty { cfg.password = pf.stringValue }
        cfg.settings = settings
        do {
            try SharedConfig.save(cfg, accountID: selectedAccountID)
            accountConfig = cfg
            app.setStatus("已自动保存到当前账号 · 热生效参数约 2 秒内应用", .systemGreen)
        } catch {
            app.setStatus("保存失败: \(error.localizedDescription)", .red)
        }
    }

    private func applySpotlightDefaults() {
        if CommandLine.arguments.contains("--snapshot-settings") { return }
        if let d = UserDefaults(suiteName: "com.guobin.fnnas.fileprovider") {
            d.set(GlobalSettingsStore.current.spotlightNoMat ? ["mdworker_shared", "mdworker", "mds"] : [], forKey: "NSFileProviderExtensionNonMaterializingProcessNames")
            d.synchronize()
        }
    }

    // MARK: - 布局构建器

    private func addHeader(_ title: String, _ sub: String, context: String? = nil, badge: (String, NSColor)? = nil) {
        let titleRow = NSView()
        titleRow.translatesAutoresizingMaskIntoConstraints = false
        let t = NSTextField(labelWithString: title)
        t.font = .systemFont(ofSize: 21, weight: .bold)
        t.translatesAutoresizingMaskIntoConstraints = false
        titleRow.addSubview(t)
        NSLayoutConstraint.activate([
            t.leadingAnchor.constraint(equalTo: titleRow.leadingAnchor),
            t.topAnchor.constraint(equalTo: titleRow.topAnchor),
            t.bottomAnchor.constraint(equalTo: titleRow.bottomAnchor),
        ])
        if let badge {
            let pill = makeStatusPill(badge.0, color: badge.1)
            titleRow.addSubview(pill)
            NSLayoutConstraint.activate([
                pill.leadingAnchor.constraint(greaterThanOrEqualTo: t.trailingAnchor, constant: 12),
                pill.trailingAnchor.constraint(equalTo: titleRow.trailingAnchor),
                pill.centerYAnchor.constraint(equalTo: t.centerYAnchor),
            ])
        }
        docStack.addArrangedSubview(titleRow)
        titleRow.widthAnchor.constraint(equalTo: docStack.widthAnchor).isActive = true
        docStack.setCustomSpacing(context != nil ? 4 : 5, after: titleRow)

        if let context, !context.isEmpty {
            let c = NSTextField(labelWithString: context)
            c.font = .monospacedDigitSystemFont(ofSize: 11.5, weight: .regular)
            c.textColor = .secondaryLabelColor
            c.lineBreakMode = .byTruncatingTail
            docStack.addArrangedSubview(c)
            docStack.setCustomSpacing(3, after: c)
        }
        let s = NSTextField(wrappingLabelWithString: sub)
        s.font = .systemFont(ofSize: 12)
        s.textColor = .secondaryLabelColor
        s.translatesAutoresizingMaskIntoConstraints = false
        docStack.addArrangedSubview(s)
        s.widthAnchor.constraint(equalTo: docStack.widthAnchor).isActive = true
        docStack.setCustomSpacing(18, after: s)
    }

    private func makeStatusPill(_ text: String, color: NSColor) -> NSView {
        let pill = NSView()
        pill.wantsLayer = true
        pill.layer?.cornerRadius = 11
        pill.layer?.backgroundColor = color.withAlphaComponent(0.14).cgColor
        pill.setContentHuggingPriority(.required, for: .horizontal)
        pill.translatesAutoresizingMaskIntoConstraints = false
        let dot = NSView()
        dot.wantsLayer = true
        dot.layer?.cornerRadius = 3
        dot.layer?.backgroundColor = color.cgColor
        dot.translatesAutoresizingMaskIntoConstraints = false
        let l = NSTextField(labelWithString: text)
        l.font = .systemFont(ofSize: 11, weight: .medium)
        l.textColor = .labelColor
        l.translatesAutoresizingMaskIntoConstraints = false
        pill.addSubview(dot)
        pill.addSubview(l)
        NSLayoutConstraint.activate([
            pill.heightAnchor.constraint(equalToConstant: 22),
            dot.leadingAnchor.constraint(equalTo: pill.leadingAnchor, constant: 9),
            dot.centerYAnchor.constraint(equalTo: pill.centerYAnchor),
            dot.widthAnchor.constraint(equalToConstant: 6),
            dot.heightAnchor.constraint(equalToConstant: 6),
            l.leadingAnchor.constraint(equalTo: dot.trailingAnchor, constant: 5),
            l.trailingAnchor.constraint(equalTo: pill.trailingAnchor, constant: -9),
            l.centerYAnchor.constraint(equalTo: pill.centerYAnchor),
        ])
        return pill
    }

    private func makeSeparator(inset: CGFloat) -> NSView {
        let sepWrap = NSView()
        sepWrap.translatesAutoresizingMaskIntoConstraints = false
        sepWrap.heightAnchor.constraint(equalToConstant: 1).isActive = true
        let s = NSBox()
        s.boxType = .separator
        s.translatesAutoresizingMaskIntoConstraints = false
        sepWrap.addSubview(s)
        NSLayoutConstraint.activate([
            s.leadingAnchor.constraint(equalTo: sepWrap.leadingAnchor, constant: inset),
            s.trailingAnchor.constraint(equalTo: sepWrap.trailingAnchor, constant: -inset),
            s.topAnchor.constraint(equalTo: sepWrap.topAnchor),
            s.bottomAnchor.constraint(equalTo: sepWrap.bottomAnchor),
        ])
        return sepWrap
    }

    private func addCard(_ title: String, _ rows: [NSView], note: String? = nil,
                         footerLeft: [NSView] = [], footerRight: [NSView] = []) {
        if let last = docStack.arrangedSubviews.last { docStack.setCustomSpacing(18, after: last) }
        let lbl = NSTextField(labelWithString: title)
        lbl.font = .systemFont(ofSize: 12.5, weight: .semibold)
        lbl.textColor = .labelColor
        lbl.translatesAutoresizingMaskIntoConstraints = false
        docStack.addArrangedSubview(lbl)
        docStack.setCustomSpacing(7, after: lbl)

        let box = SettingsCardView()
        let v = NSStackView()
        v.orientation = .vertical
        v.alignment = .leading
        v.spacing = 0
        v.translatesAutoresizingMaskIntoConstraints = false
        box.addSubview(v)
        NSLayoutConstraint.activate([
            v.leadingAnchor.constraint(equalTo: box.leadingAnchor),
            v.trailingAnchor.constraint(equalTo: box.trailingAnchor),
            v.topAnchor.constraint(equalTo: box.topAnchor),
            v.bottomAnchor.constraint(equalTo: box.bottomAnchor),
        ])
        for (i, r) in rows.enumerated() {
            v.addArrangedSubview(r)
            r.widthAnchor.constraint(equalTo: v.widthAnchor).isActive = true
            if i < rows.count - 1 || !footerLeft.isEmpty || !footerRight.isEmpty {
                let sepWrap = makeSeparator(inset: (i == rows.count - 1) ? 0 : 18)
                v.addArrangedSubview(sepWrap)
                sepWrap.widthAnchor.constraint(equalTo: v.widthAnchor).isActive = true
            }
        }

        if !footerLeft.isEmpty || !footerRight.isEmpty {
            let f = NSView()
            f.translatesAutoresizingMaskIntoConstraints = false
            f.heightAnchor.constraint(greaterThanOrEqualToConstant: 50).isActive = true
            if !footerLeft.isEmpty {
                let ls = NSStackView(views: footerLeft)
                ls.orientation = .horizontal
                ls.spacing = 10
                ls.alignment = .centerY
                ls.translatesAutoresizingMaskIntoConstraints = false
                f.addSubview(ls)
                NSLayoutConstraint.activate([
                    ls.leadingAnchor.constraint(equalTo: f.leadingAnchor, constant: 18),
                    ls.centerYAnchor.constraint(equalTo: f.centerYAnchor),
                    ls.trailingAnchor.constraint(lessThanOrEqualTo: f.trailingAnchor, constant: -260),
                ])
            }
            if !footerRight.isEmpty {
                let rs = NSStackView(views: footerRight)
                rs.orientation = .horizontal
                rs.spacing = 8
                rs.alignment = .centerY
                rs.translatesAutoresizingMaskIntoConstraints = false
                f.addSubview(rs)
                NSLayoutConstraint.activate([
                    rs.trailingAnchor.constraint(equalTo: f.trailingAnchor, constant: -18),
                    rs.centerYAnchor.constraint(equalTo: f.centerYAnchor),
                    rs.leadingAnchor.constraint(greaterThanOrEqualTo: f.leadingAnchor, constant: 140),
                ])
            }
            v.addArrangedSubview(f)
            f.widthAnchor.constraint(equalTo: v.widthAnchor).isActive = true
        }

        docStack.addArrangedSubview(box)
        box.widthAnchor.constraint(equalTo: docStack.widthAnchor).isActive = true
        docStack.setCustomSpacing(note != nil ? 6 : 18, after: box)
        if let note {
            let n = NSTextField(wrappingLabelWithString: note)
            n.font = .systemFont(ofSize: 11)
            n.textColor = .secondaryLabelColor
            n.translatesAutoresizingMaskIntoConstraints = false
            docStack.addArrangedSubview(n)
            n.widthAnchor.constraint(equalTo: docStack.widthAnchor).isActive = true
            docStack.setCustomSpacing(18, after: n)
        }
    }

    private func noteRow(_ title: String, _ body: String) -> NSView {
        let r = NSView()
        r.translatesAutoresizingMaskIntoConstraints = false
        let t = NSTextField(labelWithString: title)
        t.font = .systemFont(ofSize: 12, weight: .medium)
        t.textColor = .labelColor
        let b = NSTextField(wrappingLabelWithString: body)
        b.font = .systemFont(ofSize: 11.5)
        b.textColor = .secondaryLabelColor
        t.translatesAutoresizingMaskIntoConstraints = false
        b.translatesAutoresizingMaskIntoConstraints = false
        r.addSubview(t)
        r.addSubview(b)
        NSLayoutConstraint.activate([
            t.leadingAnchor.constraint(equalTo: r.leadingAnchor, constant: 18),
            t.topAnchor.constraint(equalTo: r.topAnchor, constant: 9),
            t.trailingAnchor.constraint(equalTo: r.trailingAnchor, constant: -18),
            b.leadingAnchor.constraint(equalTo: t.leadingAnchor),
            b.trailingAnchor.constraint(equalTo: t.trailingAnchor),
            b.topAnchor.constraint(equalTo: t.bottomAnchor, constant: 2),
            b.bottomAnchor.constraint(equalTo: r.bottomAnchor, constant: -9),
        ])
        return r
    }

    private func infoRow(_ label: String, _ value: String) -> NSView {
        let l = NSTextField(labelWithString: value)
        l.font = .systemFont(ofSize: 12)
        l.textColor = .labelColor
        l.alignment = .right
        l.isSelectable = true
        l.lineBreakMode = .byTruncatingMiddle
        l.toolTip = value
        l.translatesAutoresizingMaskIntoConstraints = false
        l.setContentHuggingPriority(.defaultHigh, for: .horizontal)
        l.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        l.widthAnchor.constraint(lessThanOrEqualToConstant: 520).isActive = true
        return wrapRow(label, "", l)
    }

    private func wrapRow(_ label: String, _ sub: String, _ ctrl: NSView) -> NSView {
        let r = NSView()
        r.translatesAutoresizingMaskIntoConstraints = false
        r.setContentCompressionResistancePriority(.defaultHigh, for: .vertical)
        r.setContentHuggingPriority(.defaultHigh, for: .vertical)
        let l = NSTextField(labelWithString: label)
        l.font = .systemFont(ofSize: 13, weight: .medium)
        l.textColor = .labelColor
        l.translatesAutoresizingMaskIntoConstraints = false
        ctrl.translatesAutoresizingMaskIntoConstraints = false
        ctrl.setContentHuggingPriority(.defaultHigh, for: .horizontal)
        r.addSubview(l)
        r.addSubview(ctrl)
        NSLayoutConstraint.activate([
            l.leadingAnchor.constraint(equalTo: r.leadingAnchor, constant: 18),
            l.trailingAnchor.constraint(lessThanOrEqualTo: ctrl.leadingAnchor, constant: -18),
            ctrl.trailingAnchor.constraint(equalTo: r.trailingAnchor, constant: -18),
            ctrl.centerYAnchor.constraint(equalTo: r.centerYAnchor),
            ctrl.topAnchor.constraint(greaterThanOrEqualTo: r.topAnchor, constant: 8),
            ctrl.bottomAnchor.constraint(lessThanOrEqualTo: r.bottomAnchor, constant: -8),
        ])
        if sub.isEmpty {
            NSLayoutConstraint.activate([
                l.centerYAnchor.constraint(equalTo: r.centerYAnchor),
                r.heightAnchor.constraint(greaterThanOrEqualToConstant: 40),
            ])
        } else {
            let s = NSTextField(wrappingLabelWithString: sub)
            s.font = .systemFont(ofSize: 11.5)
            s.textColor = .secondaryLabelColor
            s.translatesAutoresizingMaskIntoConstraints = false
            r.addSubview(s)
            NSLayoutConstraint.activate([
                l.topAnchor.constraint(equalTo: r.topAnchor, constant: 10),
                s.leadingAnchor.constraint(equalTo: l.leadingAnchor),
                s.topAnchor.constraint(equalTo: l.bottomAnchor, constant: 3),
                s.trailingAnchor.constraint(equalTo: ctrl.leadingAnchor, constant: -18),
                s.bottomAnchor.constraint(equalTo: r.bottomAnchor, constant: -10),
                r.heightAnchor.constraint(greaterThanOrEqualToConstant: 50),
            ])
        }
        return r
    }

    private func fieldRow(_ label: String, _ sub: String, _ ctrl: NSView) -> NSView {
        wrapRow(label, sub, ctrl)
    }

    private func toggleRow(_ label: String, _ sub: String, key: String, value: Bool) -> NSView {
        let sw = NSSwitch()
        sw.state = value ? .on : .off
        sw.target = self
        sw.action = #selector(toggleChanged(_:))
        sw.identifier = NSUserInterfaceItemIdentifier(key)
        return wrapRow(label, sub, sw)
    }

    private func labeledSwitchControl(_ sw: NSSwitch, label: String) -> NSView {
        let l = NSTextField(labelWithString: label)
        l.font = .systemFont(ofSize: 12.5, weight: .medium)
        l.textColor = .labelColor
        let stack = NSStackView(views: [sw, l])
        stack.orientation = .horizontal
        stack.spacing = 8
        stack.alignment = .centerY
        return stack
    }

    private func popupRow(_ label: String, _ sub: String, key: String, options: [(String, Any)], current: Any) -> NSView {
        let p = NSPopUpButton()
        p.font = .systemFont(ofSize: 12.5)
        p.translatesAutoresizingMaskIntoConstraints = false
        p.widthAnchor.constraint(equalToConstant: 280).isActive = true
        p.identifier = NSUserInterfaceItemIdentifier(key)
        p.target = self
        p.action = #selector(popupChanged(_:))
        var sel = 0
        var ints: [Int] = []
        var strs: [String] = []
        for (i, (title, val)) in options.enumerated() {
            p.addItem(withTitle: title)
            if let iv = val as? Int { ints.append(iv); if String(describing: current) == String(describing: iv) { sel = i } }
            if let sv = val as? String { strs.append(sv); if let cs = current as? String, cs == sv { sel = i } }
        }
        p.selectItem(at: sel)
        if !ints.isEmpty { intOptionValues[key] = ints }
        if !strs.isEmpty { strOptionValues[key] = strs }
        return wrapRow(label, sub, p)
    }

    private func buttonRow(_ label: String, _ sub: String, _ buttons: [NSButton], note: String? = nil) -> NSView {
        let stack = NSStackView(views: buttons)
        stack.orientation = .horizontal
        stack.spacing = 8
        stack.translatesAutoresizingMaskIntoConstraints = false
        return wrapRow(label, sub, stack)
    }

    private func makeButton(_ title: String, _ action: Selector, primary: Bool = false, destructive: Bool = false) -> NSButton {
        if primary {
            let b = FnAccentButton(title: title, target: self, action: action)
            return b
        }
        let b = NSButton(title: title, target: self, action: action)
        b.bezelStyle = .rounded
        b.font = .systemFont(ofSize: 12.5)
        if destructive {
            b.attributedTitle = NSAttributedString(string: title, attributes: [
                .foregroundColor: NSColor.systemRed,
                .font: NSFont.systemFont(ofSize: 12.5),
            ])
        }
        return b
    }

    private func makeText(_ field: NSTextField?, key: String, width: CGFloat, initial: String = "") -> NSTextField {
        let f = field ?? NSTextField()
        f.stringValue = initial
        f.font = .systemFont(ofSize: 13)
        f.translatesAutoresizingMaskIntoConstraints = false
        f.widthAnchor.constraint(equalToConstant: width).isActive = true
        f.target = self
        f.action = #selector(textEdited(_:))
        f.identifier = NSUserInterfaceItemIdentifier(key)
        switch key {
        case "host": app.hostField = f
        case "port": app.portField = f
        case "user": app.userField = f
        default: break
        }
        return f
    }

    private func makeSecure(_ field: NSSecureTextField?, width: CGFloat, initial: String = "") -> NSTextField {
        let f = field ?? NSSecureTextField()
        f.stringValue = initial
        f.font = .systemFont(ofSize: 13)
        f.translatesAutoresizingMaskIntoConstraints = false
        f.widthAnchor.constraint(equalToConstant: width).isActive = true
        f.target = self
        f.action = #selector(textEdited(_:))
        f.identifier = NSUserInterfaceItemIdentifier("password")
        app.passField = f as? NSSecureTextField
        return f
    }

    @objc private func textEdited(_ sender: NSTextField) {
        // 仅凭证输入框回车时静默保存；备注名与显示名由按钮统一保存
        guard let key = sender.identifier?.rawValue, ["host", "port", "user", "password"].contains(key) else { return }
        let input = currentConnectionInput()
        guard input.fnId != nil || (!input.host.isEmpty && input.port > 0) else { return }
        var cfg = loadConfigForAccount(selectedAccountID) ?? FnOSConfig(host: input.host, port: input.port, username: "", password: "")
        cfg.host = input.host
        cfg.port = input.fnId != nil ? 5667 : input.port
        cfg.fnId = input.fnId
        cfg.username = app.userField.stringValue.trimmingCharacters(in: .whitespaces)
        if !app.passField.stringValue.isEmpty { cfg.password = app.passField.stringValue }
        cfg.settings = settings
        try? SharedConfig.save(cfg, accountID: selectedAccountID)
        accountConfig = cfg
        app.setStatus("本账号凭证已保存（约 2 秒内热生效）", .secondaryLabelColor)
    }
}

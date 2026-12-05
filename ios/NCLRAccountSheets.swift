import SwiftUI
import UIKit

@objc(NCLRAccountPalette)
final class NCLRAccountPalette: NSObject {
    let canvasColor: UIColor
    let surface: Color
    let accent: Color
    let foreground: Color
    let secondary: Color

    var canvas: Color { Color(uiColor: canvasColor) }

    @objc(initWithCanvas:surface:accent:foreground:secondary:)
    init(canvas: UIColor, surface: UIColor, accent: UIColor, foreground: UIColor, secondary: UIColor) {
        canvasColor = canvas
        self.surface = Color(uiColor: surface)
        self.accent = Color(uiColor: accent)
        self.foreground = Color(uiColor: foreground)
        self.secondary = Color(uiColor: secondary)
        super.init()
    }
}

@objc(NCLRAccountWardrobeController)
final class NCLRAccountWardrobeController: UIViewController {
    private let model = AccountWardrobeModel()
    private let palette: NCLRAccountPalette
    private let handler: (String, NSDictionary) -> Void

    @objc(initWithPalette:actionHandler:)
    init(palette: NCLRAccountPalette, actionHandler: @escaping (String, NSDictionary) -> Void) {
        self.palette = palette
        handler = actionHandler
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("Use the account wardrobe initializer") }

    override func viewDidLoad() {
        super.viewDidLoad()
        hostAccountContent(AccountWardrobeView(model: model, palette: palette, send: handler), canvas: palette.canvasColor)
    }

    @objc(showAccounts:revealKey:)
    func show(accounts: [[String: Any]], revealKey: String?) {
        model.accounts = accounts.compactMap(AccountWardrobeEntry.init)
        model.avatars = [:]
        if let revealKey {
            model.revealRequest = AccountRevealRequest(key: revealKey)
        }
    }

    @objc(showAvatar:forAccountKey:preview:)
    func show(avatar: UIImage, forAccountKey key: String, preview: UIView) {
        guard model.accounts.contains(where: { $0.id == key && $0.preview === preview }) else { return }
        model.avatars[key] = avatar
    }

    @objc(setShowsReturnToLauncher:)
    func setShowsReturnToLauncher(_ showsReturn: Bool) {
        if model.showsReturnToLauncher != showsReturn {
            model.showsReturnToLauncher = showsReturn
        }
    }
}

@objc(NCLRAccountSheetController)
final class NCLRAccountSheetController: UIViewController {
    private let model = AccountSheetModel()
    private let palette: NCLRAccountPalette
    private let handler: (String, NSDictionary) -> Void

    @objc(initWithPalette:actionHandler:)
    init(palette: NCLRAccountPalette, actionHandler: @escaping (String, NSDictionary) -> Void) {
        self.palette = palette
        handler = actionHandler
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("Use the account sheet initializer") }

    override func viewDidLoad() {
        super.viewDidLoad()
        if #unavailable(iOS 16) {
            UITableView.appearance(whenContainedInInstancesOf: [NCLRAccountSheetController.self])
                .backgroundColor = palette.canvasColor
        }
        hostAccountContent(AccountSheetView(model: model, palette: palette, send: handler), canvas: palette.canvasColor)
    }

    @objc(showPage:values:)
    func show(page: String, values: NSDictionary) {
        guard let page = AccountSheetPage(rawValue: page) else { return }
        model.show(page, values: (values as? [String: Any]) ?? [:])
    }

    @objc(showMessage:error:)
    func show(message: String?, error: Bool) {
        model.error = error
        model.message = message
    }

    @objc(showProgress:status:)
    func show(progress: Double, status: String?) {
        model.progress = progress
        model.progressText = status
        if status != nil && model.pages.last == .community { model.password = "" }
    }
}

private extension UIViewController {
    func hostAccountContent<Content: View>(_ content: Content, canvas: UIColor) {
        view.backgroundColor = canvas
        let host = UIHostingController(rootView: content)
        addChild(host)
        host.view.backgroundColor = canvas
        host.view.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(host.view)
        NSLayoutConstraint.activate([
            host.view.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            host.view.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            host.view.topAnchor.constraint(equalTo: view.topAnchor),
            host.view.bottomAnchor.constraint(equalTo: view.bottomAnchor)
        ])
        host.didMove(toParent: self)
    }
}

private struct AccountWardrobeEntry: Identifiable {
    let id: String
    let name: String
    let kind: String
    let status: String
    let inUse: Bool
    let preview: UIView

    init?(_ account: [String: Any]) {
        guard let key = account["key"] as? String, let name = account["name"] as? String,
              let kind = account["kind"] as? String, let status = account["status"] as? String,
              let preview = account["preview"] as? UIView else { return nil }
        id = key
        self.name = name
        self.kind = kind
        self.status = status
        inUse = account["inUse"] as? Bool ?? false
        self.preview = preview
    }
}

private struct AccountRevealRequest: Equatable {
    let key: String
    private let id = UUID()
}

private final class AccountWardrobeModel: ObservableObject {
    @Published var accounts: [AccountWardrobeEntry] = []
    @Published var avatars: [String: UIImage] = [:]
    @Published var revealRequest: AccountRevealRequest?
    @Published var showsReturnToLauncher = false
}

private struct AccountWardrobeView: View {
    @ObservedObject var model: AccountWardrobeModel
    let palette: NCLRAccountPalette
    let send: (String, NSDictionary) -> Void
    @ScaledMetric(relativeTo: .body) private var cardWidth = 158.0
    @AppStorage(NCLRLocalization.defaultsKey) private var languageMode = 0
    private let gridInset: CGFloat = 16

    private func L(_ source: String) -> String {
        NCLRLocalization.string(source, mode: languageMode)
    }

    var body: some View {
        Group {
            if #available(iOS 16, *) {
                NavigationStack { wardrobe }
            } else {
                NavigationView { wardrobe }.navigationViewStyle(.stack)
            }
        }
        .tint(palette.foreground)
    }

    private var wardrobe: some View {
        Group {
            if model.accounts.isEmpty {
                if #available(iOS 17, *) {
                    ContentUnavailableView {
                        Label(L("还没有账号"), systemImage: "person.crop.square")
                    } actions: {
                        loginMenu(L("添加第一个账号"), identifier: "nclr.accounts.add.first")
                    }
                } else {
                    VStack(spacing: 12) {
                        Text(L("还没有账号"))
                        loginMenu(L("添加第一个账号"), identifier: "nclr.accounts.add.first")
                    }
                }
            } else {
                GeometryReader { geometry in
                    let minimum = min(cardWidth, max(1, geometry.size.width - 2 * gridInset))
                    let columns = [GridItem(.adaptive(minimum: minimum, maximum: max(minimum, 236)), alignment: .top)]
                    ScrollViewReader { scroll in
                        ScrollView {
                            LazyVGrid(columns: columns, alignment: .leading) {
                                ForEach(model.accounts) { account in
                                    AccountWardrobeCard(account: account, avatar: model.avatars[account.id],
                                                        palette: palette, send: send)
                                        .id(account.id)
                                }
                            }
                            .padding(gridInset)
                        }
                        .accessibilityIdentifier("nclr.accounts.wardrobe")
                        .onAppear { reveal(model.revealRequest, in: scroll) }
                        .onChange(of: model.revealRequest) { reveal($0, in: scroll) }
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background { palette.canvas.ignoresSafeArea() }
        .navigationTitle(L("角色管理"))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .navigation) {
                if model.showsReturnToLauncher {
                    Button(L("返回")) { send("returnToLauncher", [:]) }
                }
            }
            ToolbarItem(placement: .primaryAction) {
                loginMenu(L("添加账号"), identifier: "nclr.accounts.add")
            }
        }
    }

    private func loginMenu(_ title: String, identifier: String) -> some View {
        Menu {
            loginMethod(L("Microsoft 正版"), icon: "person.crop.circle.badge.checkmark", action: "microsoft")
            loginMethod(L("第三方登录"), icon: "network", action: "community")
            loginMethod(L("离线登录"), icon: "person.crop.square", action: "offline")
        } label: {
            Label(title, systemImage: "plus")
        }
        .accessibilityIdentifier(identifier)
    }

    private func loginMethod(_ title: String, icon: String, action: String) -> some View {
        Button { send(action, [:]) } label: {
            Label(title, systemImage: icon)
        }
        .accessibilityIdentifier("nclr.account.method." + action)
    }

    private func reveal(_ request: AccountRevealRequest?, in scroll: ScrollViewProxy) {
        guard let request, model.accounts.contains(where: { $0.id == request.key }) else { return }
        scroll.scrollTo(request.key)
    }
}

private struct AccountWardrobeCard: View {
    let account: AccountWardrobeEntry
    let avatar: UIImage?
    let palette: NCLRAccountPalette
    let send: (String, NSDictionary) -> Void
    @Environment(\.dynamicTypeSize) private var dynamicType

    var body: some View {
        VStack(alignment: .leading) {
            header
            AccountPlayerPreview(view: account.preview)
                .id(ObjectIdentifier(account.preview))
                .frame(height: 124)
                .accessibilityHidden(true)
                .allowsHitTesting(false)
                .overlay(alignment: .bottomTrailing) {
                    Button { send("settings", ["key": account.id]) } label: {
                        Image(systemName: "gear")
                            .frame(minWidth: 44, minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    .accessibilityLabel(String(format: NCLRLocalization.string("%@的账号设置"), account.name))
                    .accessibilityIdentifier("nclr.accounts.settings." + account.name)
                }
        }
        .padding()
        .background(palette.surface, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .accessibilityIdentifier("nclr.accounts.card." + account.name)
    }

    @ViewBuilder private var header: some View {
        if dynamicType.isAccessibilitySize {
            VStack(alignment: .leading) {
                identity
                status
            }
        } else {
            HStack {
                identity
                Spacer(minLength: 0)
                status
            }
        }
    }

    private var identity: some View {
        HStack {
            if let avatar {
                Image(uiImage: avatar).resizable().interpolation(.none).scaledToFit()
                    .frame(width: 26, height: 26)
                    .accessibilityHidden(true)
            }
            VStack(alignment: .leading) {
                Text(account.name).font(.headline).foregroundStyle(palette.foreground)
                Text(account.kind).font(.caption).foregroundStyle(palette.secondary)
            }
            .lineLimit(dynamicType.isAccessibilitySize ? nil : 1)
        }
    }

    @ViewBuilder private var status: some View {
        if account.inUse {
            Text(account.status).font(.subheadline).foregroundStyle(palette.foreground)
                .accessibilityAddTraits(.isSelected)
        } else {
            Button(account.status) { send("use", ["key": account.id]) }
                .font(.subheadline)
                .fixedSize()
                .accessibilityLabel("\(account.name)，\(account.status)")
        }
    }
}

private enum AccountSheetPage: String {
    case settings, offline, community, microsoft, required, roles
}

private final class AccountSheetModel: ObservableObject {
    @Published private(set) var pages: [AccountSheetPage] = []
    @Published private(set) var values: [AccountSheetPage: [String: Any]] = [:]
    @Published var message: String?
    @Published var error = false
    @Published var progress = 0.0
    @Published var progressText: String?
    @Published var player = ""
    @Published var api = ""
    @Published var user = ""
    @Published var password = ""
    @Published var confirmingRemoval = false

    var busy: Bool { progressText != nil }

    func show(_ page: AccountSheetPage, values nextValues: [String: Any]) {
        let previous = pages.last
        values[page] = nextValues
        guard previous != page else { return }

        message = nil
        if previous == .community { password = "" }
        if page == .offline && previous != .required { player = "" }
        if page == .community {
            let address = nextValues["api"] as? String ?? ""
            if previous != .required || !address.isEmpty { api = address }
            if previous != .required && previous != .roles { user = "" }
            password = ""
        }
        if let index = pages.firstIndex(of: page) {
            pages = Array(pages.prefix(through: index))
        } else if previous == .required {
            pages = Array(pages.dropLast()) + [page]
        } else {
            pages.append(page)
        }
    }

    func pop(to count: Int) -> AccountSheetPage? {
        guard !busy, count > 0, count < pages.count else { return nil }
        password = ""
        message = nil
        pages = Array(pages.prefix(count))
        return pages.last
    }

    func text(_ key: String, on page: AccountSheetPage) -> String { values[page]?[key] as? String ?? "" }
    func flag(_ key: String, on page: AccountSheetPage) -> Bool { values[page]?[key] as? Bool ?? false }
}

private struct AccountSheetView: View {
    @ObservedObject var model: AccountSheetModel
    let palette: NCLRAccountPalette
    let send: (String, NSDictionary) -> Void

    var body: some View {
        Group {
            if let root = model.pages.first {
                if #available(iOS 16, *) {
                    NavigationStack(path: path) {
                        page(root, isRoot: true)
                            .navigationDestination(for: AccountSheetPage.self) { destination in
                                page(destination, isRoot: false)
                            }
                    }
                } else {
                    NavigationView {
                        LegacyAccountDestination(model: model, depth: 0, content: page, pop: pop)
                    }
                    .navigationViewStyle(.stack)
                }
            }
        }
        .tint(palette.foreground)
    }

    private var path: Binding<[AccountSheetPage]> {
        Binding(
            get: { Array(model.pages.dropFirst()) },
            set: { next in
                guard model.pages.dropFirst().starts(with: next) else { return }
                pop(next.count + 1)
            }
        )
    }

    private func pop(_ count: Int) {
        if let page = model.pop(to: count) { send("returned", ["page": page.rawValue]) }
    }

    private func page(_ page: AccountSheetPage, isRoot: Bool) -> AccountSheetContent {
        AccountSheetContent(model: model, page: page, isRoot: isRoot, palette: palette, send: send)
    }
}

private struct LegacyAccountDestination: View {
    @ObservedObject var model: AccountSheetModel
    let depth: Int
    let content: (AccountSheetPage, Bool) -> AccountSheetContent
    let pop: (Int) -> Void

    var body: some View {
        if model.pages.indices.contains(depth) {
            content(model.pages[depth], depth == 0)
                .background {
                    NavigationLink(isActive: Binding(
                        get: { model.pages.indices.contains(depth + 1) },
                        set: { if !$0 { pop(depth + 1) } }
                    )) {
                        AnyView(LegacyAccountDestination(model: model, depth: depth + 1, content: content, pop: pop))
                    } label: {
                        EmptyView()
                    }
                }
        }
    }
}

private struct AccountSheetContent: View {
    @ObservedObject var model: AccountSheetModel
    let page: AccountSheetPage
    let isRoot: Bool
    let palette: NCLRAccountPalette
    let send: (String, NSDictionary) -> Void
    @AppStorage(NCLRLocalization.defaultsKey) private var languageMode = 0

    private func L(_ source: String) -> String {
        NCLRLocalization.string(source, mode: languageMode)
    }

    var body: some View {
        Group {
            switch page {
            case .settings:
                appearanceForm
                    .alert(L("移除账号？"), isPresented: $model.confirmingRemoval) {
                        Button(L("移除账号"), role: .destructive) { send("removeConfirmed", [:]) }
                        Button(L("取消"), role: .cancel) {}
                    } message: {
                        Text(text("title"))
                    }
            case .offline:
                appearanceForm
            case .community:
                accountForm {
                    feedback
                    Section {
                        TextField(L("认证地址"), text: $model.api,
                                  prompt: Text(L("https://社区域名/api/yggdrasil")).foregroundColor(palette.secondary))
                            .keyboardType(.URL)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .listRowBackground(palette.surface)
                        TextField(L("账号或邮箱"), text: $model.user)
                            .textContentType(.username)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .listRowBackground(palette.surface)
                        SecureField(L("密码"), text: $model.password)
                            .textContentType(.password)
                            .accessibilityIdentifier("nclr.account.community.password")
                            .listRowBackground(palette.surface)
                    }
                }
            case .microsoft, .required:
                accountForm {
                    feedback
                    Text(page == .required ? text("detail") : L("使用拥有 Minecraft: Java Edition 的 Microsoft 账号继续。"))
                        .foregroundStyle(palette.foreground)
                        .listRowBackground(palette.surface)
                }
            case .roles:
                accountScrollContent(List {
                    feedback
                    ForEach(Array((model.values[page]?["roles"] as? [String] ?? []).enumerated()), id: \.offset) { role in
                        Button(role.element) { send("role", ["index": role.offset]) }
                            .listRowBackground(palette.surface)
                    }
                })
            }
        }
        .background { palette.canvas.ignoresSafeArea() }
        .disabled(model.busy)
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .navigationBarBackButtonHidden(model.busy)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                if isRoot {
                    Group {
                        if #available(iOS 26, *) {
                            Button(role: .close) { send("close", [:]) }
                        } else {
                            Button(L("关闭"), role: .cancel) { send("close", [:]) }
                        }
                    }
                    .accessibilityIdentifier("nclr.account.sheet.close")
                    .disabled(model.busy)
                }
            }
            ToolbarItem(placement: .confirmationAction) {
                if let confirmation {
                    Group {
                        if #available(iOS 26, *) {
                            Button(confirmation.title, role: .confirm, action: confirmation.action)
                        } else {
                            Button(confirmation.title, action: confirmation.action)
                        }
                    }
                    .tint(palette.accent)
                    .disabled(model.busy)
                }
            }
        }
    }

    private var title: String {
        switch page {
        case .settings: return text("title")
        case .offline: return L("创建离线账号")
        case .community: return L("第三方登录")
        case .microsoft: return L("Microsoft 正版登录")
        case .required: return L("先登录正版账号")
        case .roles: return L("选择游戏角色")
        }
    }

    private var confirmation: (title: String, action: () -> Void)? {
        switch page {
        case .offline: return (L("创建并使用"), { send("create", ["player": model.player]) })
        case .community: return (L("登录并使用"), {
            send("communityStart", ["api": model.api, "user": model.user, "password": model.password])
        })
        case .microsoft: return (L("继续登录"), { send("microsoftStart", [:]) })
        case .required: return (L("去登录"), { send("microsoftStart", [:]) })
        case .settings, .roles: return nil
        }
    }

    @ViewBuilder private var feedback: some View {
        if model.progressText != nil || model.message != nil {
            Section {
                if let status = model.progressText {
                    ProgressView(value: model.progress) { Text(status) }
                        .tint(palette.accent)
                        .accessibilityIdentifier("nclr.account.progress")
                        .listRowBackground(palette.surface)
                }
                if let message = model.message {
                    Label(message, systemImage: model.error ? "exclamationmark.circle" : "checkmark.circle")
                        .foregroundStyle(model.error ? Color.red : palette.foreground)
                        .listRowBackground(palette.surface)
                }
            }
        }
    }

    private var appearanceForm: some View {
        accountForm {
            feedback
            appearanceSections
        }
    }

    private func accountForm<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        accountScrollContent(Form(content: content))
    }

    @ViewBuilder private func accountScrollContent<Content: View>(_ content: Content) -> some View {
        if #available(iOS 16, *) {
            content.scrollContentBackground(.hidden)
        } else {
            content
        }
    }

    @ViewBuilder private var appearanceSections: some View {
        if page == .offline {
            Section {
                TextField(L("玩家名"), text: $model.player,
                          prompt: Text(L("1–16 个字母、数字或下划线")).foregroundColor(palette.secondary))
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .listRowBackground(palette.surface)
            }
        }
        if page == .offline || flag("editableSkin") {
            Section(L("皮肤")) {
                texture(L("皮肤"), value: text("skin"), pick: "pickSkin", clear: flag("hasSkin") ? "clearSkin" : nil)
                    .disabled(page == .settings && !flag("canEdit"))
                Picker(L("手臂模型"), selection: Binding(
                    get: { flag("slim") },
                    set: { send("model", ["slim": $0]) }
                )) {
                    Text(L("经典")).tag(false)
                    Text(L("细手臂")).tag(true)
                }
                .disabled(!flag("canEditModel"))
                .listRowBackground(palette.surface)
            }
        } else {
            Section {
                Text(L("皮肤和披风由该社区认证服务管理。"))
                    .foregroundStyle(palette.secondary)
                    .listRowBackground(palette.surface)
            }
        }
        if page == .offline || flag("offline") {
            Section(page == .offline ? L("披风（可选）") : L("披风")) {
                texture(L("披风"), value: text("cape"), pick: "pickCape", clear: flag("hasCape") ? "clearCape" : nil)
                    .disabled(page == .settings && !flag("canEdit"))
            }
        }
        if page == .settings {
            Section {
                if !flag("offline") {
                    Button { send("relogin", [:]) } label: {
                        Label(L("重新登录"), systemImage: "arrow.clockwise")
                    }
                    .listRowBackground(palette.surface)
                }
                Button(role: .destructive) { model.confirmingRemoval = true } label: {
                    Label(L("移除账号"), systemImage: "trash").foregroundStyle(.red)
                }
                .listRowBackground(palette.surface)
            } header: {
                Text(text("detail"))
            }
        }
    }

    @ViewBuilder private func texture(_ name: String, value: String, pick: String, clear: String?) -> some View {
        Button { send(pick, [:]) } label: {
            Label {
                VStack(alignment: .leading) {
                    Text(L("选择 PNG"))
                    Text(value).font(.caption).foregroundStyle(palette.secondary)
                }
            } icon: {
                Image(systemName: "photo")
            }
        }
        .accessibilityLabel(String(format: L("选择 %@ PNG，当前：%@"), name, value))
        .listRowBackground(palette.surface)
        if let clear {
            Button(String(format: L("清除 %@"), name), role: .destructive) { send(clear, [:]) }
                .listRowBackground(palette.surface)
        }
    }

    private func text(_ key: String) -> String { model.text(key, on: page) }
    private func flag(_ key: String) -> Bool { model.flag(key, on: page) }
}

private struct AccountPlayerPreview: UIViewRepresentable {
    let view: UIView

    func makeUIView(context: Context) -> UIView {
        let container = UIView()
        updateUIView(container, context: context)
        return container
    }

    func updateUIView(_ container: UIView, context: Context) {
        guard view.superview !== container else { return }
        container.subviews.forEach { $0.removeFromSuperview() }
        view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.frame = container.bounds
        container.addSubview(view)
    }
}

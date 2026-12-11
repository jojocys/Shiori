import AppKit
import SwiftUI

/// Shiori 设置页：逐项说明每个兼容设置的作用、影响范围和预期效果。
struct SettingsView: View {
    @ObservedObject var store: AppStore
    @AppStorage(AppLanguage.preferenceKey) private var languageRaw = AppLanguage.defaultLanguage.rawValue

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                header
                statusCard
                masterCard
                if store.wineSteamCompat.enabled {
                    vcRuntimeCard
                    graphicsCard
                    videoCard
                    perGameCard
                }
                diagnosticsCard
            }
            .padding(24)
            .frame(maxWidth: 820, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .environment(\.locale, (AppLanguage(rawValue: languageRaw) ?? .defaultLanguage).locale)
        .onChange(of: languageRaw) { _ in
            if !store.isManagingWineSteamCompat { store.refreshWineSteamCompatStatus() }
        }
        .onAppear {
            store.refreshWineSteamCompatStatus()
            if !store.hasSeenWineSteamCompatNotice { store.hasSeenWineSteamCompatNotice = true }
        }
    }

    // MARK: Sections

    private var header: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("设置")
                .font(.system(size: 28, weight: .bold))
            Text("以下设置作用于通过 Shiori 打开的 Wine Steam 及其中的所有游戏。修改后会在下次启动 Wine Steam 时自动应用；Shiori 只回滚自己写入的内容，不会修改存档。")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var statusCard: some View {
        settingsCard {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: store.wineSteamCompatRecord == nil ? "circle.dashed" : "checkmark.seal.fill")
                    .font(.title2)
                    .foregroundStyle(store.wineSteamCompatRecord == nil ? Color.secondary : Color.green)
                VStack(alignment: .leading, spacing: 6) {
                    Text("Wine Steam 兼容层状态")
                        .font(.headline)
                    Text(LocalizedStringKey(store.wineSteamCompatStatusText))
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    if let preserved = store.wineSteamCompatRecord?.preserved, !preserved.isEmpty {
                        DisclosureGroup(AppLanguage.text("查看保留的用户设置（{1}）", "\(preserved.count)")) {
                            VStack(alignment: .leading, spacing: 2) {
                                ForEach(preserved, id: \.self) { item in
                                    Text(item).font(.caption.monospaced()).textSelection(.enabled)
                                }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .font(.caption)
                    }
                    HStack(spacing: 10) {
                        Button("立即重新应用") { store.reapplyWineSteamCompatibility() }
                            .disabled(store.isManagingWineSteamCompat || !store.wineSteamCompat.enabled)
                        Button("还原全部兼容设置", role: .destructive) { store.restoreWineSteamCompatibility() }
                            .disabled(store.isManagingWineSteamCompat || store.wineSteamCompatRecord == nil)
                        if store.isManagingWineSteamCompat { ProgressView().controlSize(.small) }
                    }
                    .padding(.top, 4)
                    Text("“立即重新应用”和“还原”需要先关闭 Wine Steam。还原后会关闭自动应用，可随时重新开启。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
            }
        }
    }

    private var masterCard: some View {
        settingRow(
            title: "启用 Wine Steam 兼容层",
            control: AnyView(Toggle("", isOn: binding(\.enabled)).labelsHidden().toggleStyle(.switch)),
            purpose: "一次性开启下列全部兼容措施，让更多 Windows 游戏在 Wine Steam 中直接运行，无需逐个游戏手工配置。",
            scope: "只影响 Shiori 打开的 Wine Steam Prefix；不影响“我的游戏”中的独立配置，不修改存档。",
            effect: "关闭后，下次启动 Wine Steam 时会撤销 Shiori 写入的全部兼容设置，恢复到原始 Wine 行为。"
        )
    }

    private var vcRuntimeCard: some View {
        settingRow(
            title: "优先使用微软 VC++ 运行库",
            control: AnyView(Toggle("", isOn: binding(\.vcRuntimeNativeFirst)).labelsHidden().toggleStyle(.switch)),
            purpose: "让游戏优先加载 Steam 安装的微软 Visual C++ 运行库，而不是 Wine 内置的替代实现。",
            scope: "Wine Steam Prefix 中所有使用 msvcp140、vcruntime140 等运行库的程序（常见于虚幻、Unity 等引擎）。",
            effect: "减少“缺少 Microsoft Visual C++ Redistributable”的误报。未安装微软运行库时自动退回 Wine 内置版本，不会因此无法启动。"
        )
    }

    private var graphicsCard: some View {
        let control = Picker("", selection: binding(\.d3d11Backend)) {
            ForEach(WineGraphicsBackend.allCases) { backend in
                Text(LocalizedStringKey(backend.title)).tag(backend)
            }
        }
        .labelsHidden()
        .frame(width: 230)
        return settingRow(
            title: "D3D10/11 图形转换",
            control: AnyView(control),
            purpose: "把游戏的 Direct3D 10/11 调用转换为 macOS 的 Metal（DXMT）或经 MoltenVK 的 Vulkan（DXVK）。原版 Wine 的 WineD3D 无法满足许多新游戏的要求。",
            scope: "只影响使用 D3D10/11 的游戏；D3D9、DirectDraw、OpenGL 游戏（包括大多数视觉小说）不受影响。Steam 客户端自身已排除。",
            effect: "解决“初始化图形失败”“不支持的显卡功能级别”等启动问题。个别游戏若出现渲染异常，可在下方为该游戏单独切换。",
            warning: graphicsFallbackWarning
        )
    }

    private var graphicsFallbackWarning: String? {
        let requested = store.wineSteamCompat.d3d11Backend
        switch store.effectiveCompatBackend(for: requested) {
        case requested: return nil
        case .wined3d: return "当前版本的 Shiori 未包含可用的转换组件，将暂时使用 WineD3D。"
        case .dxvk: return "所选的 DXMT 不可用，将自动改用 DXVK。"
        case .dxmt: return "所选的 DXVK 不可用，将自动改用 DXMT。"
        }
    }

    private var videoCard: some View {
        settingRow(
            title: "视频改用 CPU 解码输出",
            control: AnyView(Toggle("", isOn: binding(\.cpuVideoOutput)).labelsHidden().toggleStyle(.switch)),
            purpose: "让游戏内视频（开场动画、过场 PV）的解码结果经由内存传给游戏，不走在 Wine 下有缺陷的 D3D11 视频纹理路径。",
            scope: "所有通过 Media Foundation 播放视频的游戏。",
            effect: "修复视频只显示全绿或全黑画面的问题。CPU 占用会略有增加。需要配套更新的内置 Wine 才会生效。"
        )
    }

    private var perGameCard: some View {
        settingsCard {
            VStack(alignment: .leading, spacing: 10) {
                Text("单个游戏的图形后端")
                    .font(.headline)
                Text("自动模式优先使用该游戏的已知配置。你也可以单独选择渲染模式和图形后端。启动后，请在这里确认游戏能正常进入。")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                let games = store.wineSteamGamesForCompatibility
                if games.isEmpty {
                    Text("尚未发现已安装的 Wine Steam 游戏。")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(games) { game in
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(game.name).font(.body.weight(.medium)).lineLimit(1)
                                Text(AppLanguage.text("AppID {1}", "\(game.appID)")).font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer()
                            Picker("", selection: Binding<WineGraphicsBackend?>(
                                get: { store.perGameBackend(for: game) },
                                set: { store.setPerGameBackend($0, for: game) }
                            )) {
                                Text("自动选择图形后端").tag(WineGraphicsBackend?.none)
                                ForEach(WineGraphicsBackend.allCases) { backend in
                                    Text(LocalizedStringKey(backend.title)).tag(Optional(backend))
                                }
                            }
                            .labelsHidden()
                            .frame(width: 230)
                        }
                        HStack {
                            Picker("启动渲染模式", selection: Binding<WineSteamGameRenderer?>(
                                get: { store.wineSteamGameRenderer(game) },
                                set: { store.setWineSteamGameRenderer($0, for: game) }
                            )) {
                                Text("自动").tag(WineSteamGameRenderer?.none)
                                Text("游戏默认").tag(Optional(WineSteamGameRenderer.gameDefault))
                                Text("DX11").tag(Optional(WineSteamGameRenderer.directX11))
                            }
                            .disabled(store.isLaunchingWineSteamGame(game))
                            Spacer()
                            if store.canConfirmWineSteamGameProfile(game) {
                                Button("确认启动正常") { store.confirmWineSteamGameProfile(game) }
                            } else if store.wineSteamGameProfileIsConfirmed(game) {
                                Label("启动配置已验证", systemImage: "checkmark.circle")
                                    .foregroundStyle(.secondary)
                                Button("重新检测") { store.resetWineSteamGameConfirmation(game) }
                            }
                        }
                        if let diagnostic = store.wineSteamGameDiagnostic(game) {
                            Text(LocalizedStringKey(diagnostic.messageKey))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Divider()
                    }
                }
            }
        }
    }

    private var diagnosticsCard: some View {
        settingsCard {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text("诊断日志")
                        .font(.headline)
                    Spacer()
                    Toggle("", isOn: binding(\.diagnosticLogging)).labelsHidden().toggleStyle(.switch)
                }
                Text("Wine Steam 及由它启动的游戏输出始终写入日志目录。开启后额外记录 Wine 错误信息，便于排查问题，日志会明显变大；平时建议关闭。重新启动 Wine Steam 后生效。")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Button("打开日志目录") {
                    NSWorkspace.shared.open(store.wineSteamLogsDirectory)
                }
            }
        }
    }

    // MARK: Helpers

    private func binding<Value: Equatable>(_ keyPath: WritableKeyPath<WineSteamCompatSettings, Value>) -> Binding<Value> {
        Binding(
            get: { store.wineSteamCompat[keyPath: keyPath] },
            set: { newValue in
                guard store.wineSteamCompat[keyPath: keyPath] != newValue else { return }
                store.wineSteamCompat[keyPath: keyPath] = newValue
                store.announceWineSteamCompatChange()
            }
        )
    }

    private func settingRow(
        title: String,
        control: AnyView,
        purpose: String,
        scope: String,
        effect: String,
        warning: String? = nil
    ) -> some View {
        settingsCard {
            VStack(alignment: .leading, spacing: 8) {
                HStack(alignment: .center) {
                    Text(LocalizedStringKey(title)).font(.headline)
                    Spacer()
                    control
                }
                explanation("作用", purpose)
                explanation("影响范围", scope)
                explanation("预期效果", effect)
                if let warning {
                    Label(LocalizedStringKey(warning), systemImage: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
            }
        }
    }

    private func explanation(_ label: String, _ text: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(LocalizedStringKey(label))
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
                .frame(width: 64, alignment: .leading)
            Text(LocalizedStringKey(text))
                .font(.callout)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func settingsCard<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        content()
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(Color(nsColor: .controlBackgroundColor))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.06))
            )
    }
}

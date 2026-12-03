import SwiftUI
import CoreImage
import CoreImage.CIFilterBuiltins
import SwiftData

struct ContentView: View {
    @Environment(\.modelContext) private var context
    @State private var manager = ImportManager()
    @State private var bridge = MiBridge.shared
    @AppStorage("bridge.manualHrMax") private var manualHrMax: Double = 0
    @State private var showingFileImporter = false
    @State private var fileToImport: URL?

    // 直连拉取状态
    @State private var pullStart = Calendar.current.date(byAdding: .day, value: -30, to: Date()) ?? Date()
    @State private var pullEnd = Date()
    @State private var busy = false
    @State private var showSignIn = false
    @State private var showSettings = false
    /// 待写入列表的勾选 ID（批量导入用）。
    @State private var selectedIDs: Set<String> = []
    @State private var qrLoginUrl = ""
    @State private var qrPayload = ""
    @State private var qrImageCache: [String: Image] = [:]
    /// 写入阶段的轻量反馈：写入完成后短暂显示。
    @State private var writeFeedback: String?
    /// 健康库诊断输出（临时排查用）。
    @State private var diagLines: [String]?
    /// 扫码弹窗自动流程阶段：申请二维码 → 展示并等待批准 → 自动同步 → 完成。
    enum SignInPhase: Equatable {
        case applying       // 正在申请二维码
        case waitingScan    // 展示二维码，后台长轮询等待批准
        case syncing        // 已批准，正在拉取记录
        case failed(String)
    }
    @State private var signInPhase: SignInPhase = .applying

    var body: some View {
        NavigationStack {
            List(selection: $selectedIDs) {
                if let error = manager.errorMessage {
                    Section {
                        Label(error, systemImage: "exclamationmark.triangle.fill")
                            .font(.footnote)
                            .foregroundStyle(.red)
                    }
                }

                statusSection
                actionSection
                draftsSection

                if let feedback = writeFeedback {
                    Section {
                        Label(feedback, systemImage: "checkmark.circle.fill")
                            .font(.footnote)
                            .foregroundStyle(.green)
                    }
                }
            }
            .navigationTitle("健康回填")
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    if !manager.drafts.isEmpty {
                        EditButton()
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        showSettings = true
                    } label: {
                        Label("设置", systemImage: "gearshape")
                    }
                }
            }
            .sheet(isPresented: $showSettings) {
                settingsSheet
            }
            .fileImporter(isPresented: $showingFileImporter,
                          allowedContentTypes: [.json],
                          allowsMultipleSelection: false) { result in
                handleFile(result)
            }
            .sheet(isPresented: $showSignIn) {
                signInSheet
            }
        }
    }

    // MARK: - 状态与主操作

    /// 顶部状态卡：账号连接情况 + 最近一次同步结果。
    private var statusSection: some View {
        Section {
            HStack(spacing: 14) {
                Image(systemName: bridge.isLoggedIn ? "checkmark.seal.fill" : "person.crop.circle.badge.exclamationmark")
                    .font(.title2)
                    .foregroundStyle(bridge.isLoggedIn ? .green : .secondary)
                    .frame(width: 36, height: 36)
                VStack(alignment: .leading, spacing: 2) {
                    Text(bridge.isLoggedIn ? "小米账号已连接" : "尚未连接小米账号")
                        .font(.headline)
                    Text(bridge.isLoggedIn
                         ? "扫码登录后可随时同步，令牌会自动续期"
                         : "扫码一次即可，之后无需重复登录")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                Spacer()
            }
            .padding(.vertical, 4)
        }
    }

    private var actionSection: some View {
        Section {
            if !bridge.isLoggedIn {
                Button {
                    Task { await beginSignIn() }
                } label: {
                    Label("连接小米账号（扫码）", systemImage: "person.badge.key")
                        .font(.headline)
                }
            } else {
                NavigationLink {
                    syncView
                } label: {
                    Label("从小米同步游泳记录", systemImage: "arrow.triangle.2.circlepath")
                        .font(.headline)
                }
                if !manager.drafts.isEmpty {
                    Button {
                        Task { await writeAll() }
                    } label: {
                        Label(writeButtonTitle, systemImage: "heart.text.square")
                            .font(.headline)
                    }
                    .disabled(isWriting || manager.drafts.isEmpty)

                    if !selectedDrafts.isEmpty {
                        Button {
                            Task { await writeSelected() }
                        } label: {
                            Label("导入所选 \(selectedDrafts.count) 条", systemImage: "checkmark.circle")
                                .font(.headline)
                        }
                        .disabled(isWriting)
                    }
                }
            }
        } footer: {
            if !manager.drafts.isEmpty {
                Text("待写入 \(manager.drafts.count) 条，已写入 \(doneCount) 条。")
            }
        }
    }

    private var writeButtonTitle: String {
        if isWriting { return "正在写入健康…" }
        let pending = manager.drafts.count - doneCount
        return pending > 0 ? "写入 \(pending) 条到健康" : "全部已写入"
    }

    private var doneCount: Int {
        manager.drafts.filter { if case .done = manager.importState[$0.id] ?? .pending { return true } else { return false } }.count
    }

    private var isWriting: Bool {
        manager.importState.values.contains { if case .importing = $0 { return true } else { return false } }
    }

    /// 同步页：选择日期窗口并拉取，带阶段反馈。
    private var syncView: some View {
        List {
            Section("同步范围") {
                DatePicker("开始", selection: $pullStart, displayedComponents: .date)
                DatePicker("结束", selection: $pullEnd, displayedComponents: .date)
            }
            Section {
                Button {
                    Task { await pull() }
                } label: {
                    Label(busy ? "正在从小米拉取…" : "开始同步", systemImage: "arrow.down.circle")
                        .font(.headline)
                }
                .disabled(busy)
                if busy {
                    HStack(spacing: 12) {
                        ProgressView()
                        Text("正在拉取记录与心率…").font(.footnote).foregroundStyle(.secondary)
                    }
                }
            } footer: {
                Text("同步会覆盖当前待写入列表；已写入健康库的记录不受影响。")
            }
        }
        .navigationTitle("从小米同步")
        .navigationBarTitleDisplayMode(.inline)
    }

    /// 设置页：低频项集中放置。
    private var settingsSheet: some View {
        NavigationStack {
            List {
                Section("重复记录策略") {
                    Picker("已存在同源记录时", selection: $manager.selectedPolicy) {
                        ForEach(DedupPolicy.allCases, id: \.self) { policy in
                            Text(policy.label).tag(policy)
                        }
                    }
                }
                Section {
                    Stepper(value: $manualHrMax, in: 100...220, step: 1) {
                        Text(manualHrMax > 0 ? "最大心率 \(Int(manualHrMax)) bpm" : "未设置（优先用 Apple 系统区间）")
                    }
                    if manualHrMax > 0 {
                        Button("清除，改用系统区间") { manualHrMax = 0 }
                    }
                } header: {
                    Text("心率区间阈值")
                } footer: {
                    Text("留空时优先读取 Apple 健康/Watch 的现有区间；系统未配置生日或区间时，才用此最大心率按 60/70/80/90% 分界。")
                }
                Section {
                    Button {
                        showingFileImporter = true
                    } label: {
                        Label("从文件导入 JSON", systemImage: "square.and.arrow.down")
                    }
                } header: {
                    Text("导入文件")
                } footer: {
                    Text("直连不可用时，可导入 Mac 导出的 swim_*.json。")
                }
                Section("诊断") {
                    Button {
                        Task { diagLines = await HealthKitService.shared.diagnoseWorkouts(days: 30) }
                    } label: {
                        Label("列出健康库近期记录", systemImage: "stethoscope")
                    }
                    if let diagLines {
                        ForEach(diagLines, id: \.self) { line in
                            Text(line)
                                .font(.system(size: 10, design: .monospaced))
                                .foregroundStyle(.secondary)
                                .textSelection(.enabled)
                        }
                    }
                }
                if bridge.isLoggedIn {
                    Section {
                        Button("退出小米账号", role: .destructive) {
                            bridge.signOut()
                        }
                    }
                }
            }
            .navigationTitle("设置")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("完成") { showSettings = false }
                }
            }
        }
    }

    private var signInSheet: some View {
        NavigationStack {
            List {
                Section {
                    switch signInPhase {
                    case .applying:
                        signInStatusView(spinner: true, text: "正在向小米申请二维码…")
                    case .waitingScan:
                        // 二维码编码 loginUrl（`qr` 字段只是该二维码图片的地址，不重新编码）。
                        if let image = qrImage(for: qrLoginUrl) {
                            HStack { Spacer(); image.resizable().frame(width: 220, height: 220); Spacer() }
                                .padding(.vertical, 8)
                        } else {
                            Text(qrLoginUrl).font(.footnote).textSelection(.enabled)
                        }
                    case .syncing:
                        signInStatusView(spinner: true, text: "登录成功，正在从小米同步游泳记录…")
                    case .failed(let message):
                        signInStatusView(spinner: false, text: message, tint: .red)
                    }
                } footer: {
                    Text(phaseFooter)
                }
                if signInPhase != .syncing {
                    Section {
                        Link("打开授权页面", destination: URL(string: qrLoginUrl) ?? URL(string: "https://account.xiaomi.com")!)
                            .disabled(qrLoginUrl.isEmpty)
                        if case .failed = signInPhase {
                            Button {
                                Task { await runAutoSignInAfterQr() }
                            } label: {
                                Label("重试同步", systemImage: "arrow.clockwise")
                            }
                        }
                    }
                }
            }
            .navigationTitle("扫码登录小米")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("取消") {
                        bridge.cancelSignIn()
                        showSignIn = false
                    }
                    .disabled(signInPhase == .syncing)
                }
            }
            .interactiveDismissDisabled(signInPhase == .syncing)
        }
    }

    private var phaseFooter: String {
        switch signInPhase {
        case .applying: return "正在连接小米账号服务。"
        case .waitingScan: return "用小米运动健康 App 扫描上方二维码批准登录；批准后将自动同步，无需再点按钮。"
        case .syncing: return "正在拉取并核对记录，请勿离开此页面。"
        case .failed: return "可点「重试同步」；若二维码已失效，请取消后重新扫码。"
        }
    }

    private func signInStatusView(spinner: Bool, text: String, tint: Color = .secondary) -> some View {
        HStack {
            Spacer()
            VStack(spacing: 12) {
                if spinner {
                    ProgressView()
                } else {
                    Image(systemName: "exclamationmark.triangle")
                        .font(.largeTitle)
                        .foregroundStyle(tint)
                }
                Text(text)
                    .font(.footnote)
                    .foregroundStyle(tint)
                    .multilineTextAlignment(.center)
            }
            .padding(.vertical, spinner ? 56 : 32)
            Spacer()
        }
    }

    // MARK: - 账号动作

    /// 点击后立即弹出弹窗并显示申请进度；二维码就绪后自动进入等待批准 → 自动同步。
    private func beginSignIn() async {
        signInPhase = .applying
        showSignIn = true
        do {
            let (loginUrl, qr) = try await bridge.beginSignIn()
            qrLoginUrl = loginUrl
            qrPayload = qr
            signInPhase = .waitingScan
            await runAutoSignInAfterQr()
        } catch {
            signInPhase = .failed(error.localizedDescription)
        }
    }

    /// 二维码就绪后的自动流程：等待批准 → 自动拉取 → 完成后回主界面。
    private func runAutoSignInAfterQr() async {
        signInPhase = .waitingScan
        do {
            try await bridge.waitForApproval()
        } catch {
            signInPhase = .failed("登录未完成：\(error.localizedDescription)")
            return
        }
        signInPhase = .syncing
        do {
            let workouts = try await bridge.fetchSwimWorkouts(start: pullStart, end: pullEnd)
            manager.load(workouts: workouts)
            selectedIDs = []
            showSignIn = false
        } catch {
            signInPhase = .failed("登录成功，但同步失败：\(error.localizedDescription)")
        }
    }

    private func pull() async {
        busy = true
        defer { busy = false }
        do {
            let workouts = try await bridge.fetchSwimWorkouts(start: pullStart, end: pullEnd)
            manager.load(workouts: workouts)
            selectedIDs = []
            UINotificationFeedbackGenerator().notificationOccurred(.success)
        } catch {
            manager.errorMessage = error.localizedDescription
            UINotificationFeedbackGenerator().notificationOccurred(.error)
        }
    }

    /// 全部写入：完成后给触觉与短暂文字反馈。
    private func writeAll() async {
        await manager.importAll(context: context)
        let failed = manager.drafts.filter { if case .failed = manager.importState[$0.id] ?? .pending { return true } else { return false } }.count
        if failed > 0 {
            writeFeedback = "已写入 \(doneCount) 条，\(failed) 条失败，可进入记录查看原因"
            UINotificationFeedbackGenerator().notificationOccurred(.warning)
        } else {
            writeFeedback = "已写入 \(doneCount) 条到健康"
            UINotificationFeedbackGenerator().notificationOccurred(.success)
        }
        try? await Task.sleep(for: .seconds(3))
        writeFeedback = nil
    }

    /// 勾选的待写入记录。
    private var selectedDrafts: [SwimWorkout] {
        manager.drafts.filter { selectedIDs.contains($0.id) }
    }

    /// 仅导入勾选的记录。
    private func writeSelected() async {
        let targets = selectedDrafts
        await manager.importWorkouts(targets, context: context)
        let done = targets.filter { if case .done = manager.importState[$0.id] ?? .pending { return true } else { return false } }.count
        let failed = targets.filter { if case .failed = manager.importState[$0.id] ?? .pending { return true } else { return false } }.count
        if failed > 0 {
            writeFeedback = "所选已写入 \(done) 条，\(failed) 条失败，可进入记录查看原因"
            UINotificationFeedbackGenerator().notificationOccurred(.warning)
        } else {
            writeFeedback = "已写入所选 \(done) 条到健康"
            UINotificationFeedbackGenerator().notificationOccurred(.success)
        }
        selectedIDs = []
        try? await Task.sleep(for: .seconds(3))
        writeFeedback = nil
    }

    private var draftsSection: some View {
        Section {
            if manager.drafts.isEmpty {
                emptyState
            } else {
                ForEach(manager.drafts) { workout in
                    NavigationLink {
                        RecordDetailView(workout: workout,
                                         state: manager.importState[workout.id] ?? .pending,
                                         manager: manager)
                    } label: {
                        row(for: workout)
                    }
                }
            }
        } header: {
            if !manager.drafts.isEmpty { Text("待写入记录") }
        }
    }

    private var emptyState: some View {
        VStack(alignment: .leading, spacing: 10) {
            Image(systemName: "figure.pool.swim")
                .font(.system(size: 34))
                .foregroundStyle(.secondary)
            Text(bridge.isLoggedIn ? "还没有待写入的记录" : "连接小米账号后自动同步")
                .font(.headline)
            Text(bridge.isLoggedIn
                 ? "进入「从小米同步游泳记录」选择日期范围拉取。"
                 : "点上方「连接小米账号」扫码，批准后会自动同步近 30 天的游泳记录。")
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func row(for workout: SwimWorkout) -> some View {
        let s = workout.workout
        let state = manager.importState[workout.id] ?? .pending
        return HStack(alignment: .top, spacing: 12) {
            Image(systemName: s.mainStroke?.symbolName ?? "figure.pool.swim")
                .font(.title3)
                .foregroundStyle(.tint)
                .frame(width: 34, height: 34)
                .background(Color.accentColor.opacity(0.12), in: Circle())

            VStack(alignment: .leading, spacing: 6) {
                HStack(alignment: .firstTextBaseline) {
                    Text(shortDate(s.startAt))
                        .font(.subheadline.weight(.semibold))
                    Spacer()
                    Text("\(Int(s.distanceM ?? 0)) 米")
                        .font(.title3.weight(.bold).monospacedDigit())
                }
                HStack(spacing: 10) {
                    metric("时长", duration(s.durationS))
                    metric("配速", pace(s.avgPaceSPer100m))
                    metric("心率", bpm(s.avgHeartRateBpm))
                    metric("趟数", s.laps.map { "\($0)" })
                }
                HStack(spacing: 6) {
                    stateDot(state)
                    Text(state.label)
                    Spacer()
                    Text(s.mainStroke?.label ?? "游泳")
                        .foregroundStyle(.secondary)
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 4)
    }

    private func metric(_ title: String, _ value: String?) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(title)
                .font(.caption2)
                .foregroundStyle(.secondary)
            Text(value ?? "—")
                .font(.caption.weight(.medium).monospacedDigit())
                .foregroundStyle(.primary)
        }
    }

    @ViewBuilder
    private func stateDot(_ state: ImportManager.ImportState) -> some View {
        Circle()
            .fill(state.tint)
            .frame(width: 7, height: 7)
    }

    private func duration(_ s: Double?) -> String {
        guard let s else { return "—" }
        let total = Int(s.rounded())
        let h = total / 3600, m = (total % 3600) / 60, sec = total % 60
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, sec) : String(format: "%d:%02d", m, sec)
    }

    private func pace(_ s: Double?) -> String {
        guard let s else { return "—" }
        let total = Int(s.rounded())
        return String(format: "%d'%02d\"/100m", total / 60, total % 60)
    }

    private func bpm(_ v: Int?) -> String {
        v.map { "\($0)" } ?? "—"
    }

    private func handleFile(_ result: Result<[URL], Error>) {
        guard let urls = try? result.get(), let url = urls.first else { return }
        fileToImport = url
        let accessed = url.startAccessingSecurityScopedResource()
        defer { if accessed { url.stopAccessingSecurityScopedResource() } }
        do {
            let data = try Data(contentsOf: url)
            manager.load(filename: url.lastPathComponent, data: data)
            selectedIDs = []
        } catch {
            manager.errorMessage = BridgeError.decode(error.localizedDescription).errorDescription
            manager.drafts = []
        }
    }

    private func shortDate(_ iso: String) -> String {
        String(iso.prefix(16).replacingOccurrences(of: "T", with: " "))
    }

    // MARK: - 二维码

    private func qrImage(for string: String) -> Image? {
        guard !string.isEmpty else { return nil }
        if let cached = qrImageCache[string] { return cached }
        guard let data = string.data(using: .utf8) else { return nil }
        let filter = CIFilter.qrCodeGenerator()
        filter.setValue(data, forKey: "inputMessage")
        filter.setValue("Q", forKey: "inputCorrectionLevel")
        guard let output = filter.outputImage else { return nil }
        let scaled = output.transformed(by: CGAffineTransform(scaleX: 12, y: 12))
        guard let cgImage = Self.qrContext.createCGImage(scaled, from: scaled.extent) else { return nil }
        let image = Image(uiImage: UIImage(cgImage: cgImage))
        qrImageCache[string] = image
        return image
    }

    /// 复用同一个 CIContext：冷启动时每次新建 Context 首帧渲染可能失败，导致弹窗空白。
    private static let qrContext = CIContext(options: [.useSoftwareRenderer: false])
}

extension DedupPolicy {
    var label: String {
        switch self {
        case .skip: return "跳过已有记录"
        case .overwrite: return "覆盖旧记录"
        case .keepBoth: return "并存（调试）"
        }
    }
}

extension ImportManager.ImportState {
    var label: String {
        switch self {
        case .pending: return "待写入"
        case .importing: return "写入中…"
        case .done(let o): return "已写入：\(o)"
        case .failed(let e): return "失败：\(e)"
        }
    }
    var tint: Color {
        switch self {
        case .pending: return .secondary
        case .importing: return .blue
        case .done: return .green
        case .failed: return .red
        }
    }
}

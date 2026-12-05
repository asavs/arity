import ArityCore
import Foundation
import Observation

@MainActor
@Observable
final class AppStore {
    let client: ArityClient?
    var initError: String?

    var threads: [UiThreadSummary] = []
    var selectedThreadId: String? {
        didSet {
            if selectedThreadId != oldValue {
                selectedDetail = nil
                currentDiff = nil
                diffError = nil
                applyMessage = nil
                if let id = selectedThreadId {
                    if let summary = threads.first(where: { $0.id == id }) {
                        selectedModelOverride[id] = nil
                        lastUsedModel = summary.model
                    }
                    Task { await self.refreshSelectedDetail(threadId: id) }
                }
            }
        }
    }
    var selectedDetail: UiThreadDetail?

    var accounts: [UiAccountCard] = []
    var canonicalModels: [UiCanonicalModel] = []
    var models: [UiModelOption] = []
    var quotaWindows: [UiQuotaWindow] = []
    var dailyUsage: [UiDailyUsage] = []
    var signingInAccountId: String?
    var refreshingAccountIds: Set<String> = []
    var replayCheckResult: UiReplayCheck?

    // Composer & per-thread drafts
    var drafts: [String: String] = [:]
    var deliveryMode: String = "steer"
    var selectedModelOverride: [String: String] = [:]
    var lastUsedModel: String = "mlx:mlx-community/Qwen3.5-4B-MLX-4bit"

    // Sheets & transient banners
    var showNewThreadSheet = false
    var showSettingsSheet = false
    var showDiffSheet = false

    var currentDiff: UiWorkspaceDiff?
    var diffLoading = false
    var diffError: String?
    var applyingChanges = false
    var applyMessage: String?

    var errorBanner: String?
    var statusBanner: String?

    private var pollingTask: Task<Void, Never>?
    private var lastIntentDate: Date = .distantPast
    private var started = false

    init() {
        let env = ProcessInfo.processInfo.environment
        let dataDir = Self.parseArg("--data-dir") ?? env["ARITY_HOME"]
        let workerBin = Self.parseArg("--worker-bin") ?? env["ARITY_WORKER_BIN"]
        do {
            let c = try ArityClient(dataDir: dataDir, workerBin: workerBin)
            self.client = c
            self.initError = nil
        } catch {
            self.client = nil
            self.initError = error.localizedDescription
            self.errorBanner = "Failed to initialize Arity client: \(error.localizedDescription)"
        }
    }

    private static func parseArg(_ flag: String) -> String? {
        let args = CommandLine.arguments
        for i in args.indices {
            if args[i] == flag, i + 1 < args.count {
                return args[i + 1]
            }
            if args[i].hasPrefix(flag + "=") {
                return String(args[i].dropFirst(flag.count + 1))
            }
        }
        return nil
    }

    var dataDirPath: String {
        client?.dataDir() ?? ""
    }

    var selectedSummary: UiThreadSummary? {
        if let detail = selectedDetail, detail.summary.id == selectedThreadId {
            return detail.summary
        }
        guard let id = selectedThreadId else { return nil }
        return threads.first { $0.id == id }
    }

    var activeModelForSelectedThread: String {
        guard let id = selectedThreadId else { return defaultModelSpec }
        if let override = selectedModelOverride[id], !override.isEmpty {
            return override
        }
        return selectedSummary?.model ?? defaultModelSpec
    }

    var hasAnyReadyModel: Bool {
        canonicalModels.contains(where: { $0.ready })
    }

    var allPlansOrdered: [UiPlanInfo] {
        accounts
            .flatMap(\.plans)
            .sorted { lhs, rhs in
                if lhs.priority != rhs.priority {
                    return lhs.priority < rhs.priority
                }
                return lhs.name < rhs.name
            }
    }

    var allEnabledPlans: [UiPlanInfo] {
        allPlansOrdered.filter(\.enabled)
    }

    var defaultModelSpec: String {
        if let readyLocal = canonicalModels.first(where: { $0.ready && $0.local }) {
            return readyLocal.defaultSpec
        }
        if let ready = canonicalModels.first(where: { $0.ready }) {
            return ready.defaultSpec
        }
        if let first = canonicalModels.first {
            return first.defaultSpec
        }
        return models.first?.spec ?? lastUsedModel
    }

    func canonicalModel(forSpec spec: String) -> UiCanonicalModel? {
        if let exact = canonicalModels.first(where: { m in
            m.routes.contains(where: { $0.spec == spec })
        }) {
            return exact
        }
        guard let colon = spec.firstIndex(of: ":") else { return nil }
        let rawModel = String(spec[spec.index(after: colon)...]).lowercased()
        return canonicalModels.first(where: { m in
            m.canonicalId == rawModel
                || m.routes.contains(where: { $0.wireModelId.lowercased() == rawModel })
        })
    }

    func route(forSpec spec: String) -> UiModelRoute? {
        for m in canonicalModels {
            if let r = m.routes.first(where: { $0.spec == spec }) {
                return r
            }
        }
        return nil
    }

    func displayModelLabel(forSpec spec: String) -> String {
        if let cm = canonicalModel(forSpec: spec) {
            return cm.displayName
        }
        return shortModelName(spec)
    }

    var draftForSelectedThread: String {
        get {
            guard let id = selectedThreadId else { return "" }
            return drafts[id] ?? ""
        }
        set {
            guard let id = selectedThreadId else { return }
            drafts[id] = newValue
        }
    }

    func start() {
        guard !started else { return }
        started = true
        Task {
            await loadInitialData()
            startPollingLoop()
        }
    }

    private func loadInitialData() async {
        guard let client else { return }
        let snapshot = await Task.detached(priority: .userInitiated) {
            () -> ([UiThreadSummary], [UiAccountCard], [UiCanonicalModel], [UiModelOption], [UiQuotaWindow], [UiDailyUsage]) in
            let threads = (try? client.listThreads()) ?? []
            let accounts = (try? client.listAccounts()) ?? []
            let canonical = (try? client.listCanonicalModels()) ?? []
            let models = (try? client.availableModels()) ?? []
            let quotas = (try? client.listQuotaWindows()) ?? []
            let daily = (try? client.listDailyUsage()) ?? []
            return (threads, accounts, canonical, models, quotas, daily)
        }.value

        self.threads = snapshot.0
        self.accounts = snapshot.1
        self.canonicalModels = snapshot.2
        self.models = snapshot.3
        self.quotaWindows = snapshot.4
        self.dailyUsage = snapshot.5

        if self.selectedThreadId == nil, let first = self.threads.first {
            self.selectedThreadId = first.id
        }
        if let sel = self.selectedThreadId {
            await refreshSelectedDetail(threadId: sel)
        }

        // Probe local /v1/models asynchronously with 800ms timeout and persist to SQLite.
        Task { [weak self] in
            let res = await Task.detached(priority: .utility) {
                () -> ([UiModelOption], [UiAccountCard], [UiCanonicalModel])? in
                guard let refreshed = try? client.refreshLocalModels() else { return nil }
                let accounts = (try? client.listAccounts()) ?? []
                let canonical = (try? client.listCanonicalModels()) ?? []
                return (refreshed, accounts, canonical)
            }.value
            guard let self, let res else { return }
            self.models = res.0
            self.accounts = res.1
            self.canonicalModels = res.2
        }
    }

    private func startPollingLoop() {
        pollingTask?.cancel()
        pollingTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                let anyRunning = self.threads.contains(where: { $0.isRunning })
                    || (self.selectedDetail?.summary.isRunning ?? false)
                    || Date().timeIntervalSince(self.lastIntentDate) < 2.0
                let sleepMs: UInt64 = anyRunning ? 120 : 500
                try? await Task.sleep(for: .milliseconds(sleepMs))
                if Task.isCancelled { return }
                await self.pollOnce()
            }
        }
    }

    func pollOnce() async {
        guard let client else { return }
        let targetId = self.selectedThreadId
        let result = await Task.detached(priority: .userInitiated) { () -> ([UiThreadSummary]?, UiThreadDetail?) in
            let list = try? client.listThreads()
            let detail: UiThreadDetail?
            if let tid = targetId {
                detail = try? client.threadDetail(threadId: tid)
            } else {
                detail = nil
            }
            return (list, detail)
        }.value

        if let list = result.0, list != self.threads {
            self.threads = list
        }
        if let tid = targetId, tid == self.selectedThreadId, let detail = result.1 {
            if detail != self.selectedDetail {
                self.selectedDetail = detail
                // Clear model override once the thread actually adopted that model.
                if let pending = self.selectedModelOverride[tid], pending == detail.summary.model {
                    self.selectedModelOverride[tid] = nil
                }
            }
        }
    }

    func refreshSelectedDetail(threadId: String) async {
        guard let client else { return }
        let detail = await Task.detached(priority: .userInitiated) {
            try? client.threadDetail(threadId: threadId)
        }.value
        if self.selectedThreadId == threadId, let detail {
            self.selectedDetail = detail
        }
    }

    // MARK: - Navigation / Sheets

    func openNewThreadSheet() {
        errorBanner = nil
        showNewThreadSheet = true
    }

    func openSettings() {
        errorBanner = nil
        showSettingsSheet = true
        Task { await refreshSettingsData() }
    }

    func openDiffSheet() {
        guard selectedThreadId != nil else { return }
        diffError = nil
        applyMessage = nil
        showDiffSheet = true
        Task { await loadDiffForSelectedThread() }
    }

    // MARK: - Thread Intents

    func setModelOverride(_ spec: String) {
        guard let id = selectedThreadId else { return }
        lastUsedModel = spec
        if selectedSummary?.model == spec {
            selectedModelOverride[id] = nil
        } else {
            selectedModelOverride[id] = spec
        }
    }

    func createThread(name: String?, model: String, sourceDir: String?) async -> Bool {
        guard let client else { return false }
        let trimmedName = name?.trimmingCharacters(in: .whitespacesAndNewlines)
        let finalName = (trimmedName?.isEmpty ?? true) ? nil : trimmedName
        let trimmedDir = sourceDir?.trimmingCharacters(in: .whitespacesAndNewlines)
        let finalDir = (trimmedDir?.isEmpty ?? true) ? nil : trimmedDir
        let trimmedModel = model.trimmingCharacters(in: .whitespacesAndNewlines)

        do {
            let newId = try await Task.detached(priority: .userInitiated) {
                try client.createThread(
                    threadId: finalName,
                    model: trimmedModel,
                    sourceDir: finalDir,
                    requestId: nil
                )
            }.value

            self.lastUsedModel = trimmedModel
            self.lastIntentDate = Date()
            self.errorBanner = nil
            await self.pollOnce()
            self.selectedThreadId = newId
            await self.refreshSelectedDetail(threadId: newId)
            return true
        } catch {
            self.errorBanner = error.localizedDescription
            return false
        }
    }

    func sendDraft(mode overrideMode: String? = nil) {
        guard let client, let threadId = selectedThreadId else { return }
        let raw = drafts[threadId] ?? ""
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }

        let mode = overrideMode ?? deliveryMode
        let modelOverride = selectedModelOverride[threadId]
        let reqId = UUID().uuidString.lowercased()

        drafts[threadId] = ""
        errorBanner = nil
        lastIntentDate = Date()

        Task {
            do {
                _ = try await Task.detached(priority: .userInitiated) {
                    try client.sendMessage(
                        threadId: threadId,
                        text: text,
                        mode: mode,
                        modelOverride: modelOverride,
                        requestId: reqId
                    )
                }.value
                await self.pollOnce()
            } catch {
                self.drafts[threadId] = text
                self.errorBanner = error.localizedDescription
            }
        }
    }

    func stopSelectedThread() {
        guard let client, let threadId = selectedThreadId else { return }
        errorBanner = nil
        lastIntentDate = Date()
        Task {
            do {
                try await Task.detached(priority: .userInitiated) {
                    try client.stopThread(threadId: threadId, requestId: nil)
                }.value
                await self.pollOnce()
            } catch {
                self.errorBanner = error.localizedDescription
            }
        }
    }

    func resumeSelectedThread() {
        guard let client, let threadId = selectedThreadId else { return }
        errorBanner = nil
        lastIntentDate = Date()
        Task {
            do {
                _ = try await Task.detached(priority: .userInitiated) {
                    try client.spawnWorker(threadId: threadId)
                }.value
                await self.pollOnce()
            } catch {
                self.errorBanner = error.localizedDescription
            }
        }
    }

    func forkThread(fromEntryId: Int64, modelOverride: String? = nil) {
        guard let client else { return }
        errorBanner = nil
        lastIntentDate = Date()
        Task {
            do {
                let forkedId = try await Task.detached(priority: .userInitiated) {
                    try client.forkThread(
                        fromEntryId: fromEntryId,
                        newThreadId: nil,
                        modelOverride: modelOverride,
                        requestId: nil
                    )
                }.value
                await self.pollOnce()
                self.selectedThreadId = forkedId
                await self.refreshSelectedDetail(threadId: forkedId)
                self.statusBanner = "Forked into \(forkedId) at entry #\(fromEntryId)"
            } catch {
                self.errorBanner = error.localizedDescription
            }
        }
    }

    // MARK: - Workspace Diff & Apply

    func loadDiffForSelectedThread() async {
        guard let client, let threadId = selectedThreadId else { return }
        diffLoading = true
        diffError = nil
        do {
            let diff = try await Task.detached(priority: .userInitiated) {
                try client.diffThread(threadId: threadId)
            }.value
            self.currentDiff = diff
        } catch {
            self.currentDiff = nil
            self.diffError = error.localizedDescription
        }
        diffLoading = false
    }

    func applySelectedThread() async {
        guard let client, let threadId = selectedThreadId else { return }
        applyingChanges = true
        diffError = nil
        applyMessage = nil
        errorBanner = nil
        do {
            let res = try await Task.detached(priority: .userInitiated) {
                try client.applyThread(threadId: threadId, requestId: nil)
            }.value
            self.applyMessage = res.summary
            self.statusBanner = res.summary
            await self.pollOnce()
        } catch {
            self.diffError = error.localizedDescription
            if !self.showDiffSheet {
                self.errorBanner = error.localizedDescription
            }
        }
        applyingChanges = false
    }

    // MARK: - Settings & Diagnostics

    func refreshSettingsData() async {
        guard let client else { return }
        let res = await Task.detached(priority: .userInitiated) {
            () -> ([UiAccountCard], [UiCanonicalModel], [UiModelOption], [UiQuotaWindow], [UiDailyUsage]) in
            let accounts = (try? client.listAccounts()) ?? []
            let canonical = (try? client.listCanonicalModels()) ?? []
            let models = (try? client.availableModels()) ?? []
            let quotas = (try? client.listQuotaWindows()) ?? []
            let daily = (try? client.listDailyUsage()) ?? []
            return (accounts, canonical, models, quotas, daily)
        }.value
        self.accounts = res.0
        self.canonicalModels = res.1
        self.models = res.2
        self.quotaWindows = res.3
        self.dailyUsage = res.4
    }

    func refreshLocalModels() async {
        guard let client else { return }
        do {
            let refreshed = try await Task.detached(priority: .userInitiated) {
                try client.refreshLocalModels()
            }.value
            self.models = refreshed
            await self.refreshSettingsData()
        } catch {
            self.errorBanner = error.localizedDescription
        }
    }

    func refreshAccountModels(accountId: String) async {
        guard let client else { return }
        refreshingAccountIds.insert(accountId)
        defer { refreshingAccountIds.remove(accountId) }
        do {
            _ = try await Task.detached(priority: .userInitiated) {
                try client.refreshAccountModels(accountId: accountId)
            }.value
            await self.refreshSettingsData()
        } catch {
            self.errorBanner = error.localizedDescription
        }
    }

    func hasKey(_ keyName: String) -> Bool {
        client?.hasKey(keyName: keyName) ?? false
    }

    func setKey(keyName: String, key: String) async {
        guard let client else { return }
        do {
            try await Task.detached(priority: .userInitiated) {
                try client.setKey(keyName: keyName, key: key)
            }.value
            await self.refreshSettingsData()
        } catch {
            self.errorBanner = error.localizedDescription
        }
    }

    func addAccountWithPlan(
        vendor: String,
        label: String,
        authKind: String,
        secretSlot: String?,
        planName: String?,
        planLabel: String?,
        url: String?,
        wire: String?,
        costTier: String?,
        models: [String]
    ) async -> Bool {
        guard let client else { return false }
        do {
            _ = try await Task.detached(priority: .userInitiated) {
                try client.addAccountWithPlan(
                    vendor: vendor,
                    label: label,
                    authKind: authKind,
                    secretSlot: secretSlot,
                    planName: planName,
                    planLabel: planLabel,
                    url: url,
                    wire: wire,
                    costTier: costTier,
                    models: models
                )
            }.value
            await self.refreshSettingsData()
            return true
        } catch {
            self.errorBanner = error.localizedDescription
            return false
        }
    }

    func renameAccount(accountId: String, newLabel: String) async -> Bool {
        guard let client else { return false }
        do {
            try await Task.detached(priority: .userInitiated) {
                try client.renameAccount(accountId: accountId, newLabel: newLabel)
            }.value
            await self.refreshSettingsData()
            return true
        } catch {
            self.errorBanner = error.localizedDescription
            return false
        }
    }

    func deleteAccount(accountId: String) async {
        guard let client else { return }
        do {
            try await Task.detached(priority: .userInitiated) {
                try client.deleteAccount(accountId: accountId)
            }.value
            await self.refreshSettingsData()
        } catch {
            self.errorBanner = error.localizedDescription
        }
    }

    func upsertPlan(
        name: String,
        accountId: String,
        planLabel: String,
        url: String,
        wire: String,
        needsKey: Bool,
        keyName: String,
        sessionHeader: String?,
        models: [String],
        enabled: Bool,
        priority: Int32,
        costTier: String
    ) async -> Bool {
        guard let client else { return false }
        do {
            try await Task.detached(priority: .userInitiated) {
                try client.upsertPlan(
                    name: name,
                    accountId: accountId,
                    planLabel: planLabel,
                    url: url,
                    wire: wire,
                    needsKey: needsKey,
                    keyName: keyName,
                    sessionHeader: sessionHeader,
                    models: models,
                    enabled: enabled,
                    priority: priority,
                    costTier: costTier
                )
            }.value
            await self.refreshSettingsData()
            return true
        } catch {
            self.errorBanner = error.localizedDescription
            return false
        }
    }

    func setPlanEnabled(name: String, enabled: Bool) async {
        guard let client else { return }
        do {
            try await Task.detached(priority: .userInitiated) {
                try client.setPlanEnabled(name: name, enabled: enabled)
            }.value
            await self.refreshSettingsData()
        } catch {
            self.errorBanner = error.localizedDescription
        }
    }

    func deletePlan(name: String) async {
        guard let client else { return }
        do {
            try await Task.detached(priority: .userInitiated) {
                try client.deletePlan(name: name)
            }.value
            await self.refreshSettingsData()
        } catch {
            self.errorBanner = error.localizedDescription
        }
    }

    func setPlanPriorities(orderedPlanNames: [String]) async {
        guard let client else { return }
        do {
            try await Task.detached(priority: .userInitiated) {
                try client.setPlanPriorities(orderedPlanNames: orderedPlanNames)
            }.value
            await self.refreshSettingsData()
        } catch {
            self.errorBanner = error.localizedDescription
        }
    }

    func signInCodex(accountId: String, slot: String) {
        guard let client, signingInAccountId == nil else { return }
        signingInAccountId = accountId
        errorBanner = nil
        Task {
            do {
                _ = try await Task.detached(priority: .userInitiated) {
                    try client.codexLoginSlot(slot: slot)
                }.value
                await self.refreshSettingsData()
            } catch {
                self.errorBanner = error.localizedDescription
            }
            self.signingInAccountId = nil
        }
    }

    func cancelCodexLogin() {
        client?.codexCancelLogin()
    }

    func signOutCodex(slot: String) async {
        guard let client else { return }
        do {
            try await Task.detached(priority: .userInitiated) {
                try client.codexLogoutSlot(slot: slot)
            }.value
            await self.refreshSettingsData()
        } catch {
            self.errorBanner = error.localizedDescription
        }
    }

    func runReplayCheck() async {
        guard let client else { return }
        do {
            let result = try await Task.detached(priority: .userInitiated) {
                try client.replayCheck()
            }.value
            self.replayCheckResult = result
            await self.pollOnce()
        } catch {
            self.errorBanner = error.localizedDescription
        }
    }
}

// MARK: - Formatting helpers

/// "mlx:mlx-community/Qwen3.5-4B-MLX-4bit" -> "Qwen3.5-4B-MLX-4bit · mlx"
func shortModelName(_ spec: String) -> String {
    guard let colon = spec.firstIndex(of: ":") else { return spec }
    let provider = spec[..<colon]
    let rawModel = spec[spec.index(after: colon)...]
    let modelLeaf = rawModel.split(separator: "/").last.map(String.init) ?? String(rawModel)
    return "\(modelLeaf) · \(provider)"
}

func shortSha(_ sha: String?) -> String {
    guard let sha, !sha.isEmpty else { return "-" }
    return String(sha.prefix(8))
}

func folderDisplayName(_ path: String?) -> String? {
    guard let path, !path.isEmpty else { return nil }
    return URL(fileURLWithPath: path).lastPathComponent
}

func relativeTimestamp(_ ms: Int64) -> String {
    guard ms > 0 else { return "" }
    let date = Date(timeIntervalSince1970: Double(ms) / 1000.0)
    return date.formatted(.relative(presentation: .named))
}

func formatTokenCount(_ count: UInt64) -> String {
    if count >= 1_000_000 {
        return String(format: "%.1fM", Double(count) / 1_000_000.0)
    }
    if count >= 1_000 {
        return String(format: "%.1fk", Double(count) / 1_000.0)
    }
    return "\(count)"
}

func formatCountdown(_ seconds: UInt64) -> String {
    if seconds >= 3600 {
        let h = seconds / 3600
        let m = (seconds % 3600) / 60
        return "\(h)h \(m)m"
    }
    if seconds >= 60 {
        let m = seconds / 60
        let s = seconds % 60
        return "\(m)m \(s)s"
    }
    return "\(seconds)s"
}

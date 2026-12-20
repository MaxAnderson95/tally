import Foundation

public actor TallyOwner {
    private var inventorySource: @Sendable () throws -> InventoryRead
    private var identifySource: (@Sendable () throws -> DatabaseFileIdentity)?
    private let collections: @Sendable (StoredCredential) -> [CollectionJob]
    private var scanActivity: @Sendable (Date) async throws -> ActivityScan
    private let timezone: @Sendable () -> TimeZone
    private let clock: @Sendable () -> Date
    private let appBuild: String
    private var databaseIdentity: String?
    private var store: AccountIdentityStore
    private var storageError: Fault?
    private var inventory = Group<Inventory>()
    private var credentials: [String: StoredCredential] = [:]
    private var accounts: [Account] = []
    private struct JobKey: Hashable { var account: String; var job: String }
    private var tasks: [JobKey: Task<Void, Never>] = [:]
    private var attempts: [String: [String: AttemptPolicy]] = [:]
    private var activityViews: [String: Group<ActivityData>] = [:]
    private var activity = Group<ActivityData>()
    private var activityTask: Task<Void, Never>?
    private var nextInventoryAt: Date?
    private var stopping = false
    private var redemptions: RedemptionJournal
    private let resetProvider: OpenAIRedemption
    private var redemptionTasks: [String: Task<Void, Never>] = [:]
    private let quitWait: Duration
    private var databasePath = ""
    private let warmupRunner = ProviderWarmup()
    private var warmupTask: Task<Void, Never>?
    private var warmingAccount: String?
    private var switchingAccount = false
    private var activateCredential: @Sendable (StoredCredential, String) async throws -> Void = { credential, path in
        try await OpenCodeSelection().activate(credential, databasePath: path)
    }
    var warmupSend: (@Sendable (WarmupRequest) async throws -> Void)?
    private var warmupModelList: (@Sendable (StoredCredential) async throws -> [WarmupModel])?
    var warmupJitter: @Sendable () -> TimeInterval = { Double.random(in: 1...1200) }
    // API-equivalent pricing follows models.dev: read at startup, then every six hours. The last good catalog survives restarts;
    // the reviewed bundle prices activity until models.dev has been read once.
    private var prices: ActivityPrices?
    private let priceCacheURL: URL?
    private let fetchPriceCatalog: @Sendable () async throws -> Data
    private var nextPriceFetchAt = Date.distantPast
    private var priceTask: Task<Void, Never>?

    public init(databasePath: String, appBuild: String, storageURL: URL? = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/Tally/accounts.json")) {
        let source = OpenCodeInventory(path: databasePath)
        self.databasePath = databasePath
        inventorySource = { try source.read() }
        identifySource = { try source.databaseFileIdentity() }
        store = AccountIdentityStore(url: storageURL)
        let usage = GoUsage()
        let anthropic = AnthropicUsage()
        let openai = OpenAIUsage()
        let grok = GrokUsage()
        redemptions = RedemptionJournal(storage: storageURL.map { .disk($0.deletingLastPathComponent().appendingPathComponent("redemptions.sqlite")) } ?? .unavailable, now: Date())
        resetProvider = OpenAIRedemption()
        quitWait = .seconds(15)
        collections = { credential in
            switch credential.provider {
            case "opencode-go": [.go { try await usage.collect(key: credential.key) }]
            case "anthropic": [anthropic.job(access: credential.key), anthropic.planJob(access: credential.key)]
            case "openai": openai.jobs(access: credential.key, workspace: credential.workspace)
            case "xai": grok.jobs(access: credential.key)
            default: []
            }
        }
        scanActivity = { cutoff in try await OpenCodeActivity(path: databasePath).scan(cutoff: cutoff) }
        timezone = { TimeZone.current }
        clock = { Date() }
        self.appBuild = appBuild
        priceCacheURL = storageURL?.deletingLastPathComponent().appendingPathComponent("prices.json")
        prices = Self.cachedPrices(at: priceCacheURL) ?? .bundled
        fetchPriceCatalog = {
            var request = URLRequest(url: URL(string: "https://models.dev/api.json")!, timeoutInterval: 30)
            request.cachePolicy = .reloadIgnoringLocalCacheData
            let (data, response) = try await URLSession.shared.data(for: request)
            guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw Fault("pricing_catalog_unavailable", "models.dev did not return its catalog.") }
            return data
        }
    }

    init(appBuild: String = "test", clock: @escaping @Sendable () -> Date,
         storageURL: URL? = nil,
         redemptionStorage: RedemptionStorage = .unavailable,
         resetProvider: OpenAIRedemption = OpenAIRedemption(transport: { _ in throw Fault("unexpected", "No test reset transport configured.") }),
         warmupSend: @escaping @Sendable (WarmupRequest) async throws -> Void = { _ in throw Fault("unexpected", "No test warm-up transport configured.") },
          warmupJitter: @escaping @Sendable () -> TimeInterval = { 600 },
          warmupModels: (@Sendable (StoredCredential) async throws -> [WarmupModel])? = nil,
         activate: @escaping @Sendable (StoredCredential, String) async throws -> Void = { _, _ in throw Fault("unexpected", "No test Account switch configured.") },
         quitWait: Duration = .seconds(15),
         inventory: @escaping @Sendable () throws -> InventoryRead,
         collections: (@Sendable (StoredCredential) -> [CollectionJob])? = nil,
         timezone: @escaping @Sendable () -> TimeZone = { TimeZone.current },
         scanActivity: @escaping @Sendable (Date) async throws -> ActivityScan = { _ in throw Fault("not_implemented", "No test activity source configured.") },
         fetchPriceCatalog: @escaping @Sendable () async throws -> Data = { throw Fault("not_implemented", "No test price catalog configured.") },
         collect: @escaping @Sendable (String) async throws -> GoObservation) {
        self.appBuild = appBuild; self.clock = clock; inventorySource = inventory
        self.collections = collections ?? { credential in
            credential.provider == "opencode-go" ? [.go { try await collect(credential.key) }] : []
        }
        self.scanActivity = scanActivity
        self.timezone = timezone
        store = AccountIdentityStore(url: storageURL)
        redemptions = RedemptionJournal(storage: redemptionStorage, now: clock())
        self.resetProvider = resetProvider
        self.warmupSend = warmupSend
        self.warmupJitter = warmupJitter
        self.warmupModelList = warmupModels
        self.activateCredential = activate
        self.quitWait = quitWait
        self.fetchPriceCatalog = fetchPriceCatalog
        priceCacheURL = storageURL?.deletingLastPathComponent().appendingPathComponent("prices.json")
        prices = Self.cachedPrices(at: priceCacheURL) ?? .bundled
    }

    private static func cachedPrices(at url: URL?) -> ActivityPrices? {
        url.flatMap { try? Data(contentsOf: $0) }.flatMap { try? JSONDecoder().decode(ActivityPrices.self, from: $0) }
    }

    private func refreshPrices() {
        guard priceTask == nil, clock() >= nextPriceFetchAt else { return }
        let fetch = fetchPriceCatalog, started = clock()
        priceTask = Task {
            let book: ActivityPrices?
            do {
                let data = try await fetch()
                book = try await Task.detached { try ActivityPrices.modelsDev(data, fetchedAt: started) }.value
            } catch { book = nil }
            guard !Task.isCancelled else { return }
            priceTask = nil
            nextPriceFetchAt = clock().addingTimeInterval(book == nil ? 900 : 6 * 3600)
            guard let book, book.digest != prices?.digest else { return }
            prices = book
            if let priceCacheURL, let data = try? JSONEncoder().encode(book) {
                try? FileManager.default.createDirectory(at: priceCacheURL.deletingLastPathComponent(), withIntermediateDirectories: true)
                try? data.write(to: priceCacheURL, options: .atomic)
            }
            _ = scheduleActivity(at: clock(), automatic: false)
        }
    }

    public func snapshot() -> AccountsResponse {
        let now = clock()
        var inventory = inventory; inventory.age(at: now)
        let display = accounts.map { original in
            var account = original
            if inventory.stale { account.active = nil }
            if let block = redemptions.block(accountID: account.id, target: credentials[account.id]?.evidence) {
                account.command = CommandSummary(blockingOperationId: block.result.operationId, state: block.result.state.rawValue,
                                                 acknowledgementRequired: block.result.acknowledgementRequired)
            } else { account.command = CommandSummary() }
            account.groups.plan.age(at: now); account.groups.quotas.age(at: now)
            account.groups.extraUsage.age(at: now); account.groups.balances.age(at: now)
            account.groups.resetSummary.age(at: now); account.groups.resetDetails.age(at: now)
            if account.provider == "openai" { account.groups.selectResetSummary() }
            if var quotas = account.groups.quotas.data {
                for index in quotas.windows.indices {
                    quotas.windows[index].derive(at: now, groupStale: account.groups.quotas.stale)
                }
                account.groups.quotas.data = quotas
            }
            account.derivePresentation()
            return account
        }
        let unpinnedOrder = databaseIdentity.flatMap { store.state.namespaces[$0]?.unpinnedOrder } ?? []
        let sorted = display.sorted { lhs, rhs in
            if !lhs.pinned && !rhs.pinned {
                let left = credentials[lhs.id].flatMap { unpinnedOrder.firstIndex(of: $0.preferenceKey) } ?? Int.max
                let right = credentials[rhs.id].flatMap { unpinnedOrder.firstIndex(of: $0.preferenceKey) } ?? Int.max
                if left != right { return left < right }
            }
            return accountOrder(lhs, rhs)
        }
        return AccountsResponse(status: Status(appBuild: appBuild, serverTime: now, timezone: TimeZone.current.identifier,
                                               owner: stopping ? "shutting_down" : "ready", inventory: inventory,
                                               recoveryStorage: RecoveryStorage(available: redemptions.error == nil, error: redemptions.error)), accounts: sorted)
    }

    public func account(id: String) throws -> AccountResponse {
        let current = snapshot()
        guard let account = current.accounts.first(where: { $0.id == id }) else {
            throw Fault("account_not_found", "Account not found.")
        }
        return AccountResponse(status: current.status, account: account)
    }

    public func settingsError() -> Fault? { storageError }

    public func activate(accountID: String) async throws -> AccountsResponse {
        guard !stopping, !switchingAccount else {
            throw Fault("account_switch_busy", "An Account switch is already running or Tally is shutting down.")
        }
        guard let selected = credentials[accountID] else { throw Fault("account_not_found", "Account not found. Refresh the inventory.") }
        let namespace = databaseIdentity
        inventory.stale = true
        let current = try readInventory()
        guard current.databaseIdentity == namespace,
              let credential = current.credentials.first(where: { $0.storedID == selected.storedID && $0.provider == selected.provider }),
              credential.evidence.relation(to: selected.evidence) == .same else {
            throw Fault("account_changed", "The Account changed. Refresh the inventory before switching.")
        }
        reconcile(current)
        if credential.active { return snapshot() }
        switchingAccount = true
        inventory.stale = true
        defer { switchingAccount = false }
        do { try await activateCredential(credential, databasePath) }
        catch {
            // A lost response can follow a successful switch. Refresh state, but never replay the command.
            if databaseIdentity == namespace, let latest = try? readInventory(), latest.databaseIdentity == namespace { reconcile(latest) }
            throw error
        }
        guard databaseIdentity == namespace else { throw Fault("account_changed", "Tally's database changed during the switch. Refresh the inventory.") }
        let latest = try readInventory()
        guard latest.databaseIdentity == namespace else { throw Fault("account_changed", "OpenCode's database changed during the switch. Refresh the inventory.") }
        reconcile(latest)
        guard snapshot().accounts.first(where: { $0.id == accountID })?.active == true else {
            throw Fault("account_switch_unconfirmed", "OpenCode accepted the switch, but the Account is no longer selected. Refresh Accounts before trying again.")
        }
        return snapshot()
    }

    public func warmupStatuses() -> [String: WarmupStatus] {
        guard let databaseIdentity else { return [:] }
        return store.state.namespaces[databaseIdentity]?.warmups ?? [:]
    }

    public func warmupReadings() -> [String: WarmupReading] {
        let statuses = warmupStatuses()
        return Dictionary(uniqueKeysWithValues: accounts.map { account in
            let value = statuses[account.id] ?? WarmupStatus()
            return (account.id, WarmupReading(enabled: value.enabled, model: value.model, startTime: value.startTime,
                nextAt: value.nextAt, lastAttemptAt: value.lastAttemptAt, message: value.message,
                needsAttention: value.needsAttention,
                unavailableReason: WarmupStatus.availability(quotas: account.groups.quotas, model: "", now: clock()).reason))
        })
    }

    func waitForWarmup() async { await warmupTask?.value }

    public func warmupModels(accountID: String) async throws -> [WarmupModel] {
        guard inventory.error == nil, credentials[accountID] != nil else {
            throw Fault("inventory_unavailable", "Refresh Account inventory before loading models.")
        }
        let credential = try warmupCredential(accountID: accountID)
        if let warmupModelList { return try await warmupModelList(credential) }
        return try await warmupRunner.models(credential)
    }

    private func warmupCredential(accountID: String) throws -> StoredCredential {
        guard let selected = credentials[accountID] else { throw Fault("account_not_found", "Account disappeared.") }
        let current = try readInventory()
        guard current.databaseIdentity == databaseIdentity,
              let credential = current.credentials.first(where: { $0.storedID == selected.storedID && $0.provider == selected.provider }),
              credential.workspace == selected.workspace else {
            throw Fault("warmup_credentials", "Account changed before the provider request.")
        }
        return credential
    }

    public func setWarmup(accountID: String, enabled: Bool, model: String) throws {
        try updateWarmup(accountID: accountID, enabled: enabled, model: model, startTime: .none)
    }

    public func setWarmup(accountID: String, enabled: Bool, model: String, startTime: String?) throws {
        try updateWarmup(accountID: accountID, enabled: enabled, model: model, startTime: .some(startTime))
    }

    public func setWarmupStartTime(accountID: String, startTime: String?) throws {
        guard !stopping, let namespace = databaseIdentity, let credential = credentials[accountID] else {
            throw Fault("inventory_unavailable", "Refresh Account inventory before configuring warm-up.")
        }
        if let startTime, WarmupStatus.parseStartTime(startTime) == nil {
            throw Fault("warmup_start_time", "Choose a valid daily start time in HH:MM format.")
        }
        let previous = store.state.namespaces[namespace]?.warmups
        var value = previous?[accountID] ?? WarmupStatus()
        value.startTime = startTime
        if value.enabled && !value.suspended && warmingAccount != accountID {
            value.nextAt = nil; value.resetAt = nil; value.scheduleTimeZone = nil
            prepareWarmupSchedule(&value, accountID: accountID, credential: credential)
        }
        if store.state.namespaces[namespace]?.warmups == nil { store.state.namespaces[namespace]?.warmups = [:] }
        store.state.namespaces[namespace]?.warmups?[accountID] = value
        do { try store.save(); storageError = nil }
        catch { store.state.namespaces[namespace]?.warmups = previous; throw error }
    }

    private func updateWarmup(accountID: String, enabled: Bool, model: String, startTime: String??) throws {
        guard !stopping, let namespace = databaseIdentity, let credential = credentials[accountID] else {
            throw Fault("inventory_unavailable", "Refresh Account inventory before configuring warm-up.")
        }
        guard !enabled || Self.isWarmupModel(model, provider: credential.provider) else {
            throw Fault("warmup_model", "Choose a model belonging to this Account's provider.")
        }
        if case let .some(candidate) = startTime, let candidate, WarmupStatus.parseStartTime(candidate) == nil {
            throw Fault("warmup_start_time", "Choose a valid daily start time in HH:MM format.")
        }
        if enabled, let account = accounts.first(where: { $0.id == accountID }),
           case .unnecessary = WarmupStatus.availability(quotas: account.groups.quotas, model: model, now: clock()) {
            throw Fault("warmup_unnecessary", "This account has no applicable five-hour window.")
        }
        let previous = store.state.namespaces[namespace]?.warmups
        var value = previous?[accountID] ?? WarmupStatus()
        let explicitStartTime: Bool = {
            if case .some = startTime { return true }
            return false
        }()
        let startTimeOnly = value.enabled == enabled && value.model == model && explicitStartTime
        if startTimeOnly, case let .some(nextStartTime) = startTime {
            guard nextStartTime != value.startTime else { return }
            value.startTime = nextStartTime
            if value.enabled && !value.suspended && warmingAccount != accountID {
                value.nextAt = nil; value.resetAt = nil; value.scheduleTimeZone = nil
                prepareWarmupSchedule(&value, accountID: accountID, credential: credential)
            }
        } else {
            if case let .some(nextStartTime) = startTime { value.startTime = nextStartTime }
            value.enabled = enabled; value.model = model
            value.revision = UUID().uuidString
            value.nextAt = nil; value.resetAt = nil; value.scheduleTimeZone = nil; value.suspended = false
            value.message = enabled ? "Waiting for quota information" : "Off"
            if value.enabled {
                prepareWarmupSchedule(&value, accountID: accountID, credential: credential)
            }
        }
        if store.state.namespaces[namespace]?.warmups == nil { store.state.namespaces[namespace]?.warmups = [:] }
        store.state.namespaces[namespace]?.warmups?[accountID] = value
        do { try store.save(); storageError = nil }
        catch { store.state.namespaces[namespace]?.warmups = previous; throw error }
        if !startTimeOnly && warmingAccount == accountID { warmupTask?.cancel() }
    }

    private static func isWarmupModel(_ model: String, provider: String) -> Bool {
        model.hasPrefix(provider + "/") && model.count > provider.count + 1 && !model.contains(where: { $0.isWhitespace })
    }

    /// Sends one warm-up message immediately. Warm-up settings stay unchanged; only the attempt time is recorded.
    public func warmUpNow(accountID: String, model: String) async throws {
        guard !stopping, inventory.error == nil, let namespace = databaseIdentity, let credential = credentials[accountID] else {
            throw Fault("inventory_unavailable", "Refresh Account inventory before sending a warm-up.")
        }
        guard Self.isWarmupModel(model, provider: credential.provider) else {
            throw Fault("warmup_model", "Choose a model belonging to this Account's provider.")
        }
        guard warmupTask == nil else { throw Fault("warmup_busy", "A warm-up message is already sending. Try again shortly.") }
        guard redemptions.block(accountID: accountID, target: credential.evidence) == nil else {
            throw Fault("warmup_busy", "Wait for the pending reset operation to finish.")
        }
        let request = WarmupRequest(credential: try warmupCredential(accountID: accountID), model: model, prompt: WarmupStatus.prompts.randomElement()!)
        let runner = warmupRunner, send = warmupSend
        let sending = Task {
            if let send { try await send(request) } else { try await runner.send(request) }
        }
        // Holding the shared slot keeps the scheduler from sending a second message for the same window.
        warmingAccount = accountID
        warmupTask = Task { await withTaskCancellationHandler { _ = await sending.result } onCancel: { sending.cancel() } }
        let result = await sending.result
        warmupTask = nil; warmingAccount = nil
        if case .success = result, databaseIdentity == namespace, var value = store.state.namespaces[namespace]?.warmups?[accountID] {
            // The scheduler waits five hours after an attempt, so it will not resend before the new quota reading arrives.
            value.lastAttemptAt = clock()
            store.state.namespaces[namespace]?.warmups?[accountID] = value
            persist()
        }
        if case .success = result, databaseIdentity == namespace { requestPostWarmupQuotas(accountID: accountID) }
        if !stopping, databaseIdentity == namespace { _ = try? refresh(accountIDs: [accountID], automatic: false) }
        if case let .failure(error) = result {
            throw error as? Fault ?? Fault("warmup_interrupted", "Warm-up was interrupted before the provider confirmed it.")
        }
    }

    private func prepareWarmupSchedule(_ value: inout WarmupStatus, accountID: String, credential: StoredCredential) {
        guard inventory.error == nil, let account = accounts.first(where: { $0.id == accountID }) else { return }
        if redemptions.block(accountID: accountID, target: credential.evidence) != nil {
            value.message = "Waiting for the pending reset operation"
        } else {
            _ = value.prepare(quotas: account.groups.quotas, now: clock(), timezone: timezone(), jitter: warmupJitter)
        }
    }

    private func scheduleWarmup() {
        guard inventory.error == nil, let namespace = databaseIdentity else { warmupTask?.cancel(); return }
        if let warmingAccount, credentials[warmingAccount] == nil { warmupTask?.cancel() }
        guard warmupTask == nil else { return }
        for account in accounts {
            guard var value = store.state.namespaces[namespace]?.warmups?[account.id], value.enabled,
                  let credential = credentials[account.id] else { continue }
            let before = value
            var ready = false
            if value.suspended { continue }
            if redemptions.block(accountID: account.id, target: credential.evidence) != nil {
                value.message = "Waiting for the pending reset operation"
            } else {
                ready = value.prepare(quotas: account.groups.quotas, now: clock(), timezone: timezone(), jitter: warmupJitter)
            }
            let prompt = ready ? value.claim(at: clock()) : ""
            guard value != before else { continue }
            store.state.namespaces[namespace]?.warmups?[account.id] = value
            do { try store.save(); storageError = nil }
            catch { store.state.namespaces[namespace]?.warmups?[account.id] = before; storageError = error as? Fault; return }
            guard ready else { continue }
            let runner = warmupRunner
            let send = warmupSend
            warmingAccount = account.id
            warmupTask = Task {
                var fault: Fault?
                do {
                    let request = WarmupRequest(credential: try warmupCredential(accountID: account.id), model: value.model, prompt: prompt)
                    if let send { try await send(request) }
                    else { try await runner.send(request) }
                } catch { fault = error as? Fault ?? Fault("warmup_interrupted", "Warm-up was interrupted. Toggle off and on to resume; no automatic retry.") }
                finishWarmup(accountID: account.id, namespace: namespace, revision: value.revision, fault: fault)
            }
            return
        }
    }

    private func finishWarmup(accountID: String, namespace: String, revision: String, fault: Fault?) {
        warmupTask = nil; warmingAccount = nil
        if fault == nil, databaseIdentity == namespace { requestPostWarmupQuotas(accountID: accountID) }
        guard databaseIdentity == namespace,
              var value = store.state.namespaces[namespace]?.warmups?[accountID], value.revision == revision else { return }
        if value.enabled {
            value.suspended = fault != nil
            value.message = fault?.message ?? "Message sent; waiting for the next window"
            if fault?.code == "warmup_model_unavailable" { value.lastAttemptAt = nil }
        }
        store.state.namespaces[namespace]?.warmups?[accountID] = value
        persist()
        if !stopping { _ = try? refresh(accountIDs: [accountID], automatic: false) }
    }

    private func requestPostWarmupQuotas(accountID: String) {
        guard !stopping, let credential = credentials[accountID],
              let index = accounts.firstIndex(where: { $0.id == accountID }) else { return }
        for job in collections(credential) where job.groups.contains(.quotas) {
            var policy = attempts[accountID]?[job.id] ?? AttemptPolicy()
            policy.requestFollowUp(at: clock())
            attempts[accountID, default: [:]][job.id] = policy
            let refreshing = tasks[JobKey(account: accountID, job: job.id)] != nil
            for group in job.groups { group.update(&accounts[index].groups, next: policy.nextAttemptAt, refreshing: refreshing) }
        }
    }

    public func setDatabasePath(_ path: String) throws {
        warmupTask?.cancel()
        databasePath = path
        let source = OpenCodeInventory(path: path)
        inventorySource = { try source.read() }
        identifySource = { try source.databaseFileIdentity() }
        scanActivity = { cutoff in try await OpenCodeActivity(path: path).scan(cutoff: cutoff) }
        if let identity = try? source.databaseFileIdentity() { enterDatabase(identity) }
        else { leaveNamespace() }
        try refresh(accountIDs: [])
    }

    public func setPins(_ orderedIDs: [String]) throws {
        guard Set(orderedIDs).count == orderedIDs.count, Set(orderedIDs).isSubset(of: Set(accounts.map(\.id))) else {
            throw Fault("invalid_request", "Choose each current Account at most once.")
        }
        let previous = accounts
        for index in accounts.indices {
            accounts[index].pinOrder = orderedIDs.firstIndex(of: accounts[index].id)
            accounts[index].pinned = accounts[index].pinOrder != nil
        }
        cacheAccounts()
        do { try store.save(); storageError = nil }
        catch { accounts = previous; cacheAccounts(); throw error }
    }

    public func setUnpinnedOrder(_ orderedIDs: [String]) throws {
        guard Set(orderedIDs).count == orderedIDs.count, Set(orderedIDs) == Set(accounts.filter { !$0.pinned }.map(\.id)) else {
            throw Fault("invalid_request", "Include each current unpinned Account exactly once.")
        }
        guard let databaseIdentity else { throw Fault("inventory_unavailable", "Current Account inventory is unavailable.") }
        let keys = try orderedIDs.map { id in
            guard let credential = credentials[id] else { throw Fault("inventory_unavailable", "Current Account identity is unavailable.") }
            return credential.preferenceKey
        }
        let previous = store.state.namespaces[databaseIdentity]?.unpinnedOrder
        store.state.namespaces[databaseIdentity]?.unpinnedOrder = keys
        do { try store.save(); storageError = nil }
        catch { store.state.namespaces[databaseIdentity]?.unpinnedOrder = previous; throw error }
    }

    public func setIdentityColor(accountID: String, index: Int) throws {
        guard (0..<6).contains(index) else { throw Fault("invalid_request", "Choose one of the six Account colors.") }
        guard let position = accounts.firstIndex(where: { $0.id == accountID }) else {
            throw Fault("account_not_found", "Account not found.")
        }
        let previous = accounts[position].identityColorIndex
        accounts[position].identityColorIndex = index
        cacheAccounts()
        do { try store.save(); storageError = nil }
        catch { accounts[position].identityColorIndex = previous; cacheAccounts(); throw error }
    }

    public func identityEvidence(accountID: String) throws -> IdentityEvidence {
        guard inventory.error == nil, let evidence = credentials[accountID]?.evidence else {
            throw Fault("inventory_unavailable", "Current Account identity is unavailable.")
        }
        return evidence
    }

    private func cacheAccounts() {
        guard let databaseIdentity, var namespace = store.state.namespaces[databaseIdentity] else { return }
        if namespace.colorsByCredential == nil { namespace.colorsByCredential = [:] }
        // Cached Accounts have no row mapping until inventory is read after a restart.
        if accounts.allSatisfy({ credentials[$0.id] != nil }) {
            namespace.pinnedOrder = accounts.filter(\.pinned).sorted(by: accountOrder).compactMap { credentials[$0.id]?.preferenceKey }
        }
        for account in accounts {
            if let credential = credentials[account.id] {
                namespace.colorsByCredential?[credential.preferenceKey] = account.identityColorIndex
            }
        }
        for index in namespace.records.indices {
            if let account = accounts.first(where: { $0.id == namespace.records[index].account.id }) { namespace.records[index].account = account }
            namespace.records[index].attempts = attempts[namespace.records[index].account.id]
        }
        store.state.namespaces[databaseIdentity] = namespace
    }

    private func persist() {
        cacheAccounts()
        do { try store.save(); storageError = nil }
        catch { storageError = error as? Fault }
    }

    private func leaveNamespace() {
        warmupTask?.cancel()
        persist()
        for task in tasks.values { task.cancel() }
        activityTask?.cancel(); activityTask = nil; activity = Group(); activityViews = [:]
        tasks = [:]; attempts = [:]; accounts = []; credentials = [:]; inventory = Group(); databaseIdentity = nil
        nextInventoryAt = nil
    }

    private func namespaceKey(for stableIdentity: String) -> String {
        store.state.namespaces.first { $0.value.databaseFileIdentity == stableIdentity }?.key ?? stableIdentity
    }

    private func enterDatabase(_ identity: DatabaseFileIdentity) {
        var key = namespaceKey(for: identity.stable)
        if store.state.namespaces[key] == nil, let legacy = priorBootNamespace(for: identity) { key = legacy }
        enterNamespace(key)
        // Keep the original namespace key so durable commands retain their original target association.
        store.state.namespaces[key]?.databaseFileIdentity = identity.stable
    }

    private func priorBootNamespace(for identity: DatabaseFileIdentity) -> String? {
        let candidates = store.state.namespaces.filter { $0.value.databaseFileIdentity == nil }.sorted {
            let left = $0.value.observedAt ?? .distantPast, right = $1.value.observedAt ?? .distantPast
            return left != right ? left > right : $0.key < $1.key
        }
        guard let newest = candidates.first?.key else { return nil }
        let keys = Set(candidates.map(\.key))
        var matched: Set<String> = []
        if keys.contains(identity.legacy) {
            if identity.legacy == newest { return newest }
            matched.insert(identity.legacy)
        }
        // Darwin generates filesystem IDs with a 16-bit mount counter. Legacy hashes retain no raw device number;
        // vary that counter only, keeping this file's inode and exact birthtime rather than matching Account credentials.
        for minor in 1...UInt16.max {
            let key = identityDigest("\(identity.legacyDeviceMajor | Int64(minor)):\(identity.legacyFileIdentity)")
            if keys.contains(key) {
                if key == newest { return key }
                matched.insert(key)
            }
        }
        return candidates.first { matched.contains($0.key) }?.key
    }

    private func readInventory() throws -> InventoryRead {
        var incoming = try inventorySource()
        incoming.databaseIdentity = namespaceKey(for: incoming.databaseIdentity)
        return incoming
    }

    private func enterNamespace(_ identity: String) {
        guard databaseIdentity != identity else { return }
        leaveNamespace()
        databaseIdentity = identity
        if var namespace = store.state.namespaces[identity] {
            for index in namespace.records.indices { namespace.records[index].account.groups.restoreStale() }
            store.state.namespaces[identity] = namespace
            accounts = namespace.records.filter(\.present).map(\.account)
            attempts = Dictionary(namespace.records.filter(\.present).map { ($0.account.id, $0.attempts ?? [:]) }, uniquingKeysWith: { _, latest in latest })
            inventory.data = Inventory(count: accounts.count, namespaceId: namespace.id)
            inventory.observedAt = namespace.observedAt
        } else { store.state.namespaces[identity] = InventoryNamespace() }
        activityViews = store.state.namespaces[identity]?.activity ?? [:]
        for key in activityViews.keys { activityViews[key]?.stale = true; activityViews[key]?.refreshing = false }
        activity = activityViews[ActivityRange.today.rawValue] ?? Group()
    }

    private func reconcile(_ incoming: InventoryRead) {
        enterNamespace(incoming.databaseIdentity)
        cacheAccounts()
        var namespace = store.state.namespaces[incoming.databaseIdentity]!
        if namespace.warmupAccountsByCredential == nil { namespace.warmupAccountsByCredential = [:] }
        var nextAccounts: [Account] = []
        var nextCredentials: [String: StoredCredential] = [:]
        let sorted = incoming.credentials.sorted {
            if $0.provider != $1.provider { return providerOrder.firstIndex(of: $0.provider)! < providerOrder.firstIndex(of: $1.provider)! }
            if $0.name.lowercased() != $1.name.lowercased() { return $0.name.lowercased() < $1.name.lowercased() }
            if $0.name != $1.name { return $0.name < $1.name }
            return $0.storedID < $1.storedID
        }
        for credential in sorted {
            let existing = namespace.records.firstIndex { $0.evidence.relation(to: credential.evidence) == .same }
            var account: Account
            if let existing {
                account = namespace.records[existing].account
                namespace.records[existing].evidence = credential.evidence
                namespace.records[existing].present = true
            } else {
                let color = namespace.nextColors[credential.provider, default: 0]
                account = Account(id: UUID().uuidString, provider: credential.provider, service: providerServices[credential.provider]!, name: credential.name,
                                  pinned: !namespace.initialized, pinOrder: namespace.initialized ? nil : nextAccounts.count, identityColorIndex: color % 6)
                namespace.nextColors[credential.provider] = color + 1
                namespace.records.append(IdentityRecord(evidence: credential.evidence, account: account, present: true))
            }
            account.name = credential.name
            account.active = credential.active
            // Token rotation can replace the Account ID. Warm-up follows the stored row and workspace,
            // including its cooldown and interrupted-attempt state so rotation cannot replay a message.
            let warmupKey = identityDigest("\(credential.preferenceKey)\u{0}\(credential.workspace ?? "")")
            if let previousID = namespace.warmupAccountsByCredential?[warmupKey], previousID != account.id,
               let warmup = namespace.warmups?.removeValue(forKey: previousID) {
                namespace.warmups?[account.id] = warmup
            }
            namespace.warmupAccountsByCredential?[warmupKey] = account.id
            // Cosmetic preferences follow the OpenCode row, independently of credential identity.
            account.identityColorIndex = namespace.colorsByCredential?[credential.preferenceKey] ?? account.identityColorIndex
            if let pinnedOrder = namespace.pinnedOrder, namespace.initialized {
                account.pinOrder = pinnedOrder.firstIndex(of: credential.preferenceKey)
                account.pinned = account.pinOrder != nil
            }
            if let previous = credentials[account.id], previous.fingerprint != credential.fingerprint {
                for key in tasks.keys where key.account == account.id { tasks[key]?.cancel(); tasks[key] = nil }
                account.groups.plan.refreshing = false
                account.groups.quotas.refreshing = false
                account.groups.extraUsage.refreshing = false
                account.groups.balances.refreshing = false
                account.groups.resetSummary.refreshing = false
                account.groups.resetDetails.refreshing = false
            }
            // Identity continuity does not make a newly rotated access token the rejected credential.
            for job in attempts[account.id, default: [:]].keys {
                if let blocked = attempts[account.id]?[job]?.blockedCredential, blocked != credential.fingerprint {
                    attempts[account.id]?[job]?.blockedCredential = nil
                }
            }
            nextAccounts.append(account); nextCredentials[account.id] = credential
        }
        for index in namespace.records.indices where nextCredentials[namespace.records[index].account.id] == nil {
            namespace.records[index].present = false
            namespace.records[index].account.groups = AccountGroups()
            namespace.records[index].account.pinned = false
            namespace.records[index].account.pinOrder = nil
            attempts[namespace.records[index].account.id] = nil
        }
        namespace.pruneAbsentRecords()
        if !nextAccounts.isEmpty { namespace.initialized = true }
        namespace.observedAt = clock()
        for key in tasks.keys where nextCredentials[key.account] == nil { tasks[key]?.cancel(); tasks[key] = nil }
        accounts = nextAccounts; credentials = nextCredentials
        let pins = accounts.filter(\.pinned).sorted(by: accountOrder).map(\.id)
        for index in accounts.indices { accounts[index].pinOrder = pins.firstIndex(of: accounts[index].id) }
        store.state.namespaces[incoming.databaseIdentity] = namespace
        inventory.succeed(Inventory(count: accounts.count, namespaceId: namespace.id), at: clock())
        inventory.nextAttemptAt = clock().addingTimeInterval(120)
        nextInventoryAt = inventory.nextAttemptAt
        persist()
    }

    @discardableResult public func refresh(accountIDs: [String]? = nil) throws -> RefreshResponse {
        try refresh(accountIDs: accountIDs, automatic: false, manual: true)
    }

    /// The app calls this while awake; the owner decides which work is due.
    public func tick() {
        guard !stopping else { return }
        refreshPrices()
        redemptions.retryResults()
        if nextInventoryAt.map({ $0 <= clock() }) ?? true {
            _ = try? refresh(accountIDs: nil, automatic: true)
        } else {
            if inventory.error == nil {
                for account in accounts { _ = schedule(id: account.id, at: clock(), automatic: true) }
            }
            _ = scheduleActivity(at: clock(), automatic: true)
        }
        scheduleWarmup()
    }

    public func wake() { _ = try? refresh(accountIDs: nil, automatic: false) }

    func activitySnapshot() -> Group<ActivityData> {
        activityResponse().activity
    }

    public func activityResponse(range: ActivityRange = .today) -> ActivityResponse {
        var value = activityViews[range.rawValue] ?? activity
        value.lastAttemptAt = activity.lastAttemptAt; value.refreshing = activity.refreshing
        value.nextAttemptAt = activity.nextAttemptAt; value.error = activity.error
        value.stale = value.stale || activity.stale
        value.age(at: clock())
        if let data = value.data, data.pricing.revision != ActivityPricing(prices).revision || data.pricing.digest != ActivityPricing(prices).digest {
            value.stale = true
            value.error = value.error ?? Fault("activity_pricing_changed", "API prices changed; cached estimates keep \(data.pricing.revision) until the next successful scan.")
        }
        if let data = value.data, data.timezone != timezone().identifier {
            value.stale = true
            value.error = value.error ?? Fault("activity_timezone_changed", "Mac timezone changed; cached buckets remain in \(data.timezone) until a successful scan.")
        }
        if let data = value.data, let zone = TimeZone(identifier: data.timezone) {
            var calendar = Calendar(identifier: .gregorian); calendar.timeZone = zone
            if data.trend.days.last?.startAt != calendar.startOfDay(for: clock()) {
                value.stale = true
                value.error = value.error ?? Fault("activity_calendar_changed", "A new calendar day is awaiting a scan; the last observed range is retained.")
            }
        }
        return ActivityResponse(status: snapshot().status, activity: value)
    }

    private func refresh(accountIDs: [String]?, automatic: Bool, manual: Bool = false) throws -> RefreshResponse {
        guard !stopping else { throw Fault("shutting_down", "Tally is shutting down.") }
        if let accountIDs, !Set(accountIDs).isSubset(of: Set(accounts.map(\.id))) {
            throw Fault("account_not_found", "One or more Accounts were not found.")
        }
        let now = clock()
        inventory.lastAttemptAt = now
        do {
            if let identifySource { enterDatabase(try identifySource()) }
            reconcile(try readInventory())
        } catch {
            let fault = error as? Fault ?? Fault("inventory_unavailable", "OpenCode inventory could not be read.")
            inventory.fail(fault, at: now)
            nextInventoryAt = now.addingTimeInterval(120)
            inventory.nextAttemptAt = nextInventoryAt
            for index in accounts.indices {
                accounts[index].groups.restoreStale()
                for group in ReadingGroup.allCases {
                    group.update(&accounts[index].groups, next: nil, fault: fault)
                }
            }
            _ = scheduleActivity(at: now, automatic: automatic)
            persist()
            throw fault
        }
        if let accountIDs, !Set(accountIDs).isSubset(of: Set(accounts.map(\.id))) { throw Fault("account_not_found", "Account identity changed during inventory refresh.") }
        let requested = accountIDs.map(Set.init)
        let schedules = accounts.filter { requested?.contains($0.id) ?? true }.map { account in
            AccountSchedule(accountId: account.id, schedule: schedule(id: account.id, at: now, automatic: automatic, manual: manual))
        }
        let activity = scheduleActivity(at: now, automatic: automatic)
        persist()
        return RefreshResponse(accounts: schedules, activity: activity)
    }

    private func schedule(id: String, at now: Date, automatic: Bool, manual: Bool = false) -> Schedule {
        guard let index = accounts.firstIndex(where: { $0.id == id }), let credential = credentials[id] else {
            return Schedule(state: "blocked", reason: Fault("account_not_found", "Account no longer exists."))
        }
        let jobs = collections(credential)
        if credential.expiresAt.map({ $0 <= now }) == true {
            let fault = Fault("credentials_expired", "Waiting for OpenCode to supply a usable access token. Expiry alone does not require reauthentication.")
            var policy = attempts[id]?["credential"] ?? AttemptPolicy()
            let newlyBlocked = policy.blockedCredential != credential.fingerprint
            _ = policy.finish(at: now, fault: fault, credential: credential.fingerprint)
            attempts[id, default: [:]]["credential"] = policy
            for group in ReadingGroup.allCases { group.update(&accounts[index].groups, next: nil, fault: fault) }
            if newlyBlocked { persist() }
            return Schedule(state: "blocked", reason: fault)
        }
        guard !jobs.isEmpty else {
            return Schedule(state: "blocked", reason: Fault("not_implemented", "This provider's collector is not available in this slice."))
        }
        // A rejection applies to the credential across endpoints. Transient failures stay job-local.
        if attempts[id, default: [:]].values.contains(where: { $0.blockedCredential == credential.fingerprint }) {
            let fault = Fault("credentials_rejected", "Waiting for changed usable credentials from OpenCode.")
            for group in ReadingGroup.allCases { group.update(&accounts[index].groups, next: nil, fault: fault) }
            return Schedule(state: "blocked", reason: fault)
        }
        let schedules = jobs.map { job -> Schedule in
            let key = JobKey(account: id, job: job.id)
            if job.id == "reset-credits", redemptionTasks.keys.contains(where: { redemptions.records[$0]?.result.accountId == id }) { return Schedule(state: "joined") }
            if tasks[key] != nil { return Schedule(state: "joined") }
            var policy = attempts[id]?[job.id] ?? AttemptPolicy()
            if !manual, let decision = policy.decision(at: now, automatic: automatic) { return decision }
            policy.start(at: now)
            attempts[id, default: [:]][job.id] = policy
            for group in job.groups { group.update(&accounts[index].groups, attempt: now, next: nil, refreshing: true) }
            let namespace = databaseIdentity
            tasks[key] = Task {
                let result: Result<[GroupObservation], Error>
                do {
                    let observations = try await job.run()
                    guard Set(observations.map(\.group)) == Set(job.groups), observations.count == job.groups.count else {
                        throw Fault("provider_response_invalid", "Collection did not report every expected group.")
                    }
                    result = .success(observations)
                } catch { result = .failure(error) }
                finish(key: key, credential: credential.fingerprint, namespace: namespace, groups: job.groups, result: result)
            }
            return Schedule(state: "started")
        }
        if schedules.contains(where: { $0.state == "started" }) { persist() }
        // The account summary reports active work first; every group retains its own deadline/error.
        for state in ["started", "joined", "deferred", "blocked"] {
            if let schedule = schedules.filter({ $0.state == state }).min(by: { ($0.nextAttemptAt ?? .distantFuture) < ($1.nextAttemptAt ?? .distantFuture) }) { return schedule }
        }
        return Schedule(state: "blocked")
    }

    private func scheduleActivity(at now: Date, automatic: Bool) -> Schedule {
        if activityTask != nil { return Schedule(state: "joined") }
        // Explicit refresh always requests a scan, independently of provider cooldowns.
        if automatic, let next = activity.nextAttemptAt, now < next {
            return Schedule(state: "deferred", nextAttemptAt: next)
        }
        activity.lastAttemptAt = now; activity.refreshing = true; activity.nextAttemptAt = nil
        let scan = scanActivity
        let namespace = databaseIdentity
        let zone = timezone()
        let namespaceID = namespace.flatMap { store.state.namespaces[$0]?.id }
        let book = prices
        activityTask = Task {
            var fault: Fault?
            var views: [String: ActivityData]?
            do {
                let result = try await scan(now)
                guard namespaceKey(for: result.databaseIdentity) == namespace, let namespaceID else { throw Fault("activity_unavailable", "Activity source identity changed; refresh the inventory.") }
                views = await Task.detached { result.derive(namespace: namespaceID, cutoff: now, timezone: zone, prices: book) }.value
            }
            catch { fault = error as? Fault ?? Fault("activity_unavailable", "Recorded activity could not be scanned.") }
            guard !Task.isCancelled, namespace == databaseIdentity else { return }
            if let fault { activity.fail(fault, at: now) }
            else if let views {
                activityViews = views.mapValues { data in
                    var group = Group<ActivityData>(); group.succeed(data, at: now); return group
                }
                activity = activityViews[ActivityRange.today.rawValue]!
                if let namespace { store.state.namespaces[namespace]?.activity = activityViews }
            }
            activity.nextAttemptAt = clock().addingTimeInterval(120)
            activityTask = nil
            persist()
            // Prices that arrived mid-scan apply at once instead of waiting for the next scheduled scan.
            if fault == nil, book?.digest != prices?.digest { _ = scheduleActivity(at: clock(), automatic: false) }
        }
        return Schedule(state: "started")
    }

    private func finish(key: JobKey, credential: String, namespace: String?, groups: [ReadingGroup], result: Result<[GroupObservation], Error>) {
        guard !Task.isCancelled, namespace == databaseIdentity else { return }
        tasks[key] = nil
        guard credentials[key.account]?.fingerprint == credential, let index = accounts.firstIndex(where: { $0.id == key.account }) else { return }
        let now = clock()
        var policy = attempts[key.account]?[key.job] ?? AttemptPolicy()
        switch result {
        case .success(let observations):
            for observation in observations { observation.apply(to: &accounts[index].groups, at: now) }
            let windows = groups.contains(.quotas) ? accounts[index].groups.quotas.data?.windows : nil
            _ = policy.finish(at: now, fault: nil, quotaWindows: windows ?? [])
            for group in groups { group.update(&accounts[index].groups, next: policy.nextAttemptAt) }
        case .failure(let error):
            let fault = policy.finish(at: now, fault: error as? Fault ?? Fault("provider_unavailable", "Provider collection failed."), credential: credential)
            for group in groups { group.update(&accounts[index].groups, next: policy.nextAttemptAt, fault: fault) }
        }
        attempts[key.account, default: [:]][key.job] = policy
        if attempts[key.account, default: [:]].values.contains(where: { $0.blockedCredential == credential }) {
            for group in ReadingGroup.allCases {
                group.update(&accounts[index].groups, next: nil, fault: Fault("credentials_rejected", "Waiting for changed usable credentials from OpenCode."))
            }
        }
        if let fault = inventory.error {
            for group in ReadingGroup.allCases { group.update(&accounts[index].groups, next: nil, fault: fault) }
        }
        persist()
    }

    public func waitForCollection() async {
        await priceTask?.value
        for task in Array(tasks.values) { await task.value }
        var awaited: Task<Void, Never>?
        while let task = activityTask, task != awaited { awaited = task; await task.value }
        persist()
    }
    public func shutdown() async {
        stopping = true
        priceTask?.cancel()
        warmupTask?.cancel()
        await warmupTask?.value
        for task in tasks.values { task.cancel() }
        activityTask?.cancel()
        let deadline = ContinuousClock.now.advanced(by: quitWait)
        while !redemptionTasks.isEmpty && ContinuousClock.now < deadline {
            do { try await Task.sleep(until: min(deadline, ContinuousClock.now.advanced(by: .milliseconds(10))), clock: .continuous) }
            catch { break }
        }
        for task in redemptionTasks.values { task.cancel() }
        // Durable pending/marker records already encode the recovery decision. Do not extend
        // the Quit deadline waiting for cancellation, another disk write, or collection.
        redemptions.interruptPending(at: clock())
        redemptionTasks = [:]
    }

    public func submitRedemption(accountID: String, operationID: String, creditID: String? = nil) throws -> Redemption {
        let id = try operationUUID(operationID)
        guard creditID.map({ !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) ?? true else {
            throw Fault("invalid_request", "creditId must be a nonempty credit ID.")
        }
        if let existing = redemptions.records[id] {
            guard existing.result.accountId == accountID, existing.result.requestedCreditId == creditID else {
                throw Fault("operation_conflict", "This UUID already identifies a different original request.")
            }
            return existing.result
        }
        guard !stopping else { throw Fault("shutting_down", "Tally is shutting down.") }
        guard let account = accounts.first(where: { $0.id == accountID }) else { throw Fault("account_not_found", "Account not found.") }
        guard account.provider == "openai" else { throw Fault("invalid_request", "Banked resets require an OpenAI Account.") }
        guard let target = credentials[accountID]?.evidence, let namespace = databaseIdentity else {
            throw Fault("inventory_unavailable", "Current Account identity is unavailable.")
        }
        if let blocked = redemptions.block(accountID: accountID, target: target) {
            var fault = Fault("account_blocked", "A pending or unacknowledged operation blocks this Account or its uncertain upstream identity.")
            fault.blockingOperationId = blocked.result.operationId
            throw fault
        }
        let now = clock()
        let result = Redemption(operationId: id, accountId: accountID, accountName: account.name, requestedCreditId: creditID,
                                createdAt: now, updatedAt: now, resultUrl: "/api/v1/redemptions/\(id)")
        let record = RedemptionRecord(result: result, namespace: namespace, target: target)
        do { try redemptions.save(record) }
        catch { redemptions.retainUncommitted(record, at: now); throw recoveryFault() }
        // Unstructured owner work survives the submitting browser's task cancellation.
        redemptionTasks[id] = Task { await performRedemption(id) }
        return result
    }

    public func redemption(operationID: String) throws -> Redemption {
        guard let result = redemptions.records[try operationUUID(operationID)]?.result else { throw Fault("operation_not_found", "Operation not found.") }
        return result
    }

    public func acknowledgeRedemption(operationID: String) throws -> Redemption {
        let id = try operationUUID(operationID)
        guard var record = redemptions.records[id] else { throw Fault("operation_not_found", "Operation not found.") }
        guard record.result.state == .unknown else { throw Fault("operation_conflict", "Only an unknown outcome can be acknowledged.") }
        if record.result.acknowledgedAt != nil { return record.result }
        guard !stopping else { throw Fault("shutting_down", "Tally is shutting down.") }
        record.result.acknowledgedAt = clock(); record.result.updatedAt = clock()
        record.result.acknowledgementRequired = false
        try redemptions.save(record)
        return record.result
    }

    private func currentRedemptionCredential(_ record: RedemptionRecord) throws -> StoredCredential {
        inventory.lastAttemptAt = clock()
        do {
            if let identifySource { enterDatabase(try identifySource()) }
            reconcile(try readInventory())
        } catch {
            let fault = Fault("inventory_unavailable", "Current OpenCode inventory could not be verified.")
            inventory.fail(fault, at: clock())
            nextInventoryAt = clock().addingTimeInterval(120)
            inventory.nextAttemptAt = nextInventoryAt
            for index in accounts.indices {
                accounts[index].groups.restoreStale()
                for group in ReadingGroup.allCases { group.update(&accounts[index].groups, next: nil, fault: fault) }
            }
            persist()
            throw fault
        }
        guard record.namespace == databaseIdentity, let credential = credentials[record.result.accountId],
              record.target.relation(to: credential.evidence) == .same else {
            throw Fault("credentials_unavailable", "The original Account target is no longer verified. No substitute Account will be used.")
        }
        guard credential.expiresAt.map({ $0 > clock() }) ?? true, !credential.key.isEmpty,
              credential.workspace.map({ !$0.isEmpty }) == true,
              !attempts[record.result.accountId, default: [:]].values.contains(where: { $0.blockedCredential == credential.fingerprint }) else {
            throw Fault("credentials_unavailable", "Waiting for OpenCode to supply usable credentials and workspace for this Account.")
        }
        return credential
    }

    private func performRedemption(_ id: String) async {
        guard var record = redemptions.records[id] else { return }
        let accountID = record.result.accountId
        var preflightStarted = false
        var preflightFinished = false
        var consumeAttempted = false
        var credential: StoredCredential?
        do {
            try Task.checkCancellation()
            let key = JobKey(account: accountID, job: "reset-credits")
            // Join an existing read, then verify its resulting backoff and current identity.
            await tasks[key]?.value
            try Task.checkCancellation()
            guard redemptions.records[id]?.result.state == .pending else { return }
            let current = try currentRedemptionCredential(record)
            credential = current
            var policy = attempts[accountID]?[key.job] ?? AttemptPolicy()
            if let deadline = policy.cooldownUntil, deadline > clock() {
                var fault = Fault("provider_cooldown", "Credit preflight is deferred. This command will not queue a later spend.")
                fault.retryAt = deadline
                throw fault
            }
            policy.start(at: clock()); attempts[accountID, default: [:]][key.job] = policy
            preflightStarted = true
            if let index = accounts.firstIndex(where: { $0.id == accountID }) {
                ReadingGroup.resetDetails.update(&accounts[index].groups, attempt: clock(), next: nil, refreshing: true)
            }
            persist()
            let details = try await resetProvider.credits(current)
            try Task.checkCancellation()
            guard redemptions.records[id]?.result.state == .pending else { return }
            // Re-read after the network suspension: removal, namespace switch, or credential rotation cannot retarget the command.
            let verified = try currentRedemptionCredential(record)
            guard verified.fingerprint == current.fingerprint else { throw Fault("credentials_unavailable", "Credentials changed during preflight. Request a new operation using current details.") }
            finish(key: key, credential: current.fingerprint, namespace: record.namespace, groups: [.resetDetails], result: .success([.resetDetails(details)]))
            preflightFinished = true
            guard let selected = selectCredit(details, requested: record.result.requestedCreditId, at: clock()) else {
                record.result.state = .no_credit
                record.result.error = Fault("no_credit", "Preflight found no identifiable available credit matching the request.")
                completeRedemption(record)
                return
            }
            record.result.selectedCreditId = selected.id
            record.result.updatedAt = clock()
            record.maySend = true
            try redemptions.save(record)
            consumeAttempted = true
            let verdict = try await resetProvider.consume(verified, credit: selected.id, operation: id)
            try Task.checkCancellation()
            guard redemptions.records[id]?.result.state == .pending else { return }
            record.result.providerResult = verdict
            switch verdict.code {
            case "reset", "already_redeemed": record.result.state = .confirmed
            case "nothing_to_reset": record.result.state = .nothing_to_reset
            default: record.result.state = .no_credit
            }
        } catch {
            guard redemptions.records[id]?.result.state == .pending else { return }
            // A failed marker commit never reaches consume. If retaining that known failure
            // also fails, the journal keeps a conservative block for the possible durable marker.
            if consumeAttempted { record.interrupt(at: clock()) }
            else {
                record.result.state = .failed
                record.result.error = error as? Fault ?? Fault("provider_unavailable", "Credit preflight did not complete. No consume was sent.")
            }
            if consumeAttempted, let credential, record.namespace == databaseIdentity {
                var policy = attempts[accountID]?["reset-credits"] ?? AttemptPolicy()
                let fault = policy.finish(at: clock(), fault: error as? Fault ?? Fault("provider_response_unknown", "The consume response was lost."), credential: credential.fingerprint)
                attempts[accountID, default: [:]]["reset-credits"] = policy
                record.result.error?.retryAt = fault?.retryAt
                persist()
            }
            if preflightStarted && !preflightFinished, let credential {
                finish(key: JobKey(account: accountID, job: "reset-credits"), credential: credential.fingerprint,
                       namespace: record.namespace, groups: [.resetDetails], result: .failure(record.result.error ?? Fault("provider_unavailable", "Credit preflight failed.")))
            }
        }
        completeRedemption(record)
    }

    private func completeRedemption(_ original: RedemptionRecord) {
        var record = original
        record.result.updatedAt = clock()
        do { try redemptions.save(record) }
        catch { redemptions.retainUncommitted(record, at: clock()) }
        redemptionTasks[record.result.operationId] = nil
        if !stopping, inventory.error == nil, record.namespace == databaseIdentity, credentials[record.result.accountId] != nil {
            if record.maySend, let index = accounts.firstIndex(where: { $0.id == record.result.accountId }) {
                accounts[index].groups.quotas.stale = true
                accounts[index].groups.resetDetails.stale = true
                accounts[index].groups.resetSummary.stale = true
            }
            _ = schedule(id: record.result.accountId, at: clock(), automatic: false)
        }
    }

    func waitForRedemptions() async {
        for task in Array(redemptionTasks.values) { await task.value }
    }
}

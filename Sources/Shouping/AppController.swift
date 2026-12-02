import AppKit
import Combine
import CoreGraphics
import ServiceManagement
import ShoupingCore
import SwiftUI
import UniformTypeIdentifiers

enum AuthorizationIntent: String, Identifiable {
    case pause
    case skip

    var id: String { rawValue }
}

@MainActor
final class AppController: ObservableObject {
    static let ownBundleIdentifier = "com.example.shouping"

    @Published private(set) var configuration: AppConfiguration
    @Published private(set) var usage: DailyUsage
    @Published private(set) var activeRestriction: ActiveRestriction?
    @Published private(set) var shieldVisible = false
    @Published private(set) var shieldDetailsVisible = false
    @Published private(set) var systemAudioMuted = false
    @Published private(set) var statusText = "正在启动"
    @Published private(set) var lastError: String?
    @Published private(set) var accessibilityTrusted = false
    @Published private(set) var inputMonitoringTrusted = false
    @Published private(set) var inputGateRunning = false
    @Published private(set) var permissionTestMessage: String?
    @Published private(set) var loginServiceStatusText = "正在检查"
    @Published private(set) var backgroundServiceStatusText = "正在检查"
    @Published private(set) var hasExitPassword = false
    @Published private(set) var authorizationIntent: AuthorizationIntent?
    @Published private(set) var authorizationError: String?
    @Published private(set) var weather: WeatherSnapshot?
    @Published private(set) var weatherStatusText = "天气未加载"
    @Published private(set) var isRefreshingWeather = false
    @Published private(set) var weatherLoadFailed = false
    @Published private(set) var weatherHiddenForCurrentShield = false
    @Published private(set) var cycleReminderPromptVisible = false
    @Published private(set) var holidayStatusText = "工作日历使用本地星期规则"

    var onStatusChange: (() -> Void)?

    private let configurationStore: ConfigurationStore
    private let usageStore: UsageStore
    private let ruleEngine = RuleEngine()
    private let exitPasswordStore = ExitPasswordStore()
    private let weatherService = WeatherService()
    private let systemAudioController = SystemAudioController()
    private var holidayCalendar: ChineseHolidayCalendar
    private lazy var overlayController = OverlayController(controller: self)
    private lazy var inputGate = InputGate { [weak self] in
        self?.requestPauseAuthorization()
    }
    private lazy var authorizationWindowController = AuthorizationWindowController(controller: self)
    private lazy var cycleReminderWindowController = CycleReminderWindowController(controller: self)

    private var tickTimer: Timer?
    private var workspaceObservers: [NSObjectProtocol] = []
    private var applicationObservers: [NSObjectProtocol] = []
    private var lastTick = Date()
    private var secondsSinceUsagePersist: TimeInterval = 0
    private var lastWeatherRefresh: Date?
    private var weatherRetryAfter: Date?
    private var lastHolidayRefreshCheck: Date?
    private var previewEnd: Date?
    private var cycleTracker = CycleTracker()
    private var cycleReminderTracker = ContinuousUseReminderTracker()
    private var cycleReminderRestEnd: Date?

    init() {
        configurationStore = ConfigurationStore(fileURL: AppSupportPaths.configurationURL)
        usageStore = UsageStore(fileURL: AppSupportPaths.usageURL)
        holidayCalendar = HolidayCalendarCache.load(from: AppSupportPaths.holidayCalendarURL)
        configuration = configurationStore.load()
        usage = usageStore.daily
        hasExitPassword = exitPasswordStore.hasPassword
        systemAudioMuted = (try? systemAudioController.isMuted()) ?? false
        if !holidayCalendar.loadedYears.isEmpty {
            let years = holidayCalendar.loadedYears.sorted().map(String.init).joined(separator: "、")
            holidayStatusText = "已缓存中国大陆工作日历：\(years) 年"
        }
    }

    func start() {
        refreshPermissions()
        reconcileServicesForCurrentBuild()
        applyFinderVisibility(hidden: configuration.hideApplicationInFinder)
        installWorkspaceObservers()
        tickTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.tick()
            }
        }
        if let tickTimer {
            RunLoop.main.add(tickTimer, forMode: .common)
        }
        tick()
        refreshWeatherIfNeeded()
        refreshHolidayCalendar(force: false)
    }

    func shutdown() {
        tickTimer?.invalidate()
        tickTimer = nil
        usageStore.persist()
        inputGate.stop()
        overlayController.hide()
        authorizationWindowController.hide()
        cycleReminderWindowController.hide()

        let center = NSWorkspace.shared.notificationCenter
        workspaceObservers.forEach(center.removeObserver)
        workspaceObservers.removeAll()

        let appCenter = NotificationCenter.default
        applicationObservers.forEach(appCenter.removeObserver)
        applicationObservers.removeAll()
    }

    func mutateConfiguration(_ change: (inout AppConfiguration) -> Void) {
        var next = configuration
        change(&next)
        configuration = next
        configurationStore.save(next)
        tick()
        onStatusChange?()
    }

    func addScheduleRule() {
        mutateConfiguration { configuration in
            configuration.schedules.append(
                ScheduleRule(
                    name: "方案\(configuration.schedules.count + 1)",
                    isEnabled: false
                )
            )
        }
    }

    func updateScheduleRule(id: UUID, change: (inout ScheduleRule) -> Void) {
        mutateConfiguration { configuration in
            guard let index = configuration.schedules.firstIndex(where: { $0.id == id }) else { return }
            change(&configuration.schedules[index])
        }
    }

    func removeScheduleRule(id: UUID) {
        mutateConfiguration { configuration in
            configuration.schedules.removeAll { $0.id == id }
        }
    }

    func skipScheduleOccurrence(id: UUID) {
        guard let rule = configuration.schedules.first(where: { $0.id == id }),
              rule.isEnabled else { return }
        let now = Date()
        let occurrenceStart = ruleEngine.scheduleIsActive(
            rule,
            now: now,
            holidayCalendar: holidayCalendar
        ) ? now : ruleEngine.scheduleStartDate(
            rule,
            now: now,
            holidayCalendar: holidayCalendar
        )
        guard let occurrenceStart,
              let endDate = ruleEngine.scheduleEndDate(rule, now: occurrenceStart),
              endDate > now else { return }

        updateScheduleRule(id: id) { target in
            target.skippedUntilUnixTime = endDate.timeIntervalSince1970
        }
    }

    func enableScheduleRule(id: UUID) {
        updateScheduleRule(id: id) { target in
            target.isEnabled = true
            target.skippedUntilUnixTime = nil
        }
    }

    func formallyCloseScheduleRule(id: UUID) {
        updateScheduleRule(id: id) { target in
            target.isEnabled = false
            target.skippedUntilUnixTime = nil
        }
    }

    func startQuickFocus(minutes: Int) {
        if (configuration.focus.controls.allowPause || configuration.focus.controls.allowSkip),
           !hasExitPassword {
            lastError = "请先在“设置 → 暂停与跳过”中设置退出密码，或在开始前关闭暂停和跳过入口。"
            return
        }
        let duration = min(max(minutes, 1), 24 * 60)
        weatherHiddenForCurrentShield = false
        previewEnd = nil
        mutateConfiguration {
            $0.focusEndUnixTime = Date().addingTimeInterval(TimeInterval(duration * 60)).timeIntervalSince1970
            $0.temporaryUnlockEndUnixTime = nil
            $0.skippedRestrictionEndUnixTime = nil
        }
        overlayController.show()
        updateInputGate(for: true)
    }

    func requestPauseAuthorization() {
        if isPreviewing {
            previewEnd = nil
            hideShield()
            return
        }

        guard activeRestriction != nil else { return }
        guard configuration.focus.controls.allowPause else {
            lastError = "当前专注不允许暂停。"
            return
        }
        guard hasExitPassword else {
            lastError = "请先在“设置 → 暂停与跳过”中设置退出密码。"
            return
        }

        beginAuthorization(.pause)
    }

    func requestSkipAuthorization() {
        if isPreviewing {
            previewEnd = nil
            hideShield()
            return
        }

        guard activeRestriction != nil else { return }
        guard configuration.focus.controls.allowSkip else {
            lastError = "当前专注不允许跳过。"
            return
        }

        guard hasExitPassword else {
            lastError = "请先在“设置 → 暂停与跳过”中设置退出密码。"
            return
        }

        beginAuthorization(.skip)
    }

    func verifyAuthorizationPassword(_ password: String) -> Bool {
        let valid = exitPasswordStore.verify(password)
        authorizationError = valid ? nil : "密码不正确。"
        return valid
    }

    func completePauseAuthorization(seconds: TimeInterval) {
        guard authorizationIntent == .pause else { return }
        applyTemporaryUnlock(seconds: seconds)
        finishAuthorization()
    }

    func completeSkipAuthorization() {
        guard authorizationIntent == .skip else { return }
        applySkipCurrentRestriction()
        finishAuthorization()
    }

    func cancelAuthorization() {
        finishAuthorization()
        if activeRestriction != nil {
            showShield()
        }
    }

    @discardableResult
    func setExitPassword(_ password: String) -> Bool {
        do {
            try exitPasswordStore.setPassword(password)
            hasExitPassword = true
            lastError = nil
            return true
        } catch {
            lastError = error.localizedDescription
            return false
        }
    }

    @discardableResult
    func removeExitPassword(currentPassword: String) -> String? {
        guard exitPasswordStore.verify(currentPassword) else {
            return "密码不正确，退出密码没有移除。"
        }

        do {
            try exitPasswordStore.removePassword()
            hasExitPassword = false
            lastError = nil
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    private func applyTemporaryUnlock(seconds: TimeInterval) {
        let duration = min(max(seconds, 1), 40_000_000)
        previewEnd = nil
        mutateConfiguration {
            $0.temporaryUnlockEndUnixTime = Date()
                .addingTimeInterval(duration)
                .timeIntervalSince1970
            $0.skippedRestrictionEndUnixTime = nil
        }
        hideShield()
    }

    private func applySkipCurrentRestriction() {
        guard let restriction = activeRestriction else { return }

        if restriction.reason == .quickFocus {
            mutateConfiguration {
                $0.focusEndUnixTime = nil
                $0.temporaryUnlockEndUnixTime = nil
                $0.skippedRestrictionEndUnixTime = nil
            }
        } else {
            let endDate = restriction.endDate ?? Calendar.current.date(
                byAdding: .day,
                value: 1,
                to: Calendar.current.startOfDay(for: Date())
            ) ?? Date().addingTimeInterval(300)
            mutateConfiguration {
                $0.temporaryUnlockEndUnixTime = nil
                $0.skippedRestrictionEndUnixTime = endDate.timeIntervalSince1970
            }
        }
        hideShield()
    }

    private func beginAuthorization(_ intent: AuthorizationIntent) {
        authorizationIntent = intent
        authorizationError = nil
        inputGate.stop()
        inputGateRunning = false
        authorizationWindowController.show(intent: intent)
    }

    private func finishAuthorization() {
        authorizationWindowController.hide()
        authorizationIntent = nil
        authorizationError = nil
    }

    func previewShield() {
        weatherHiddenForCurrentShield = false
        previewEnd = Date().addingTimeInterval(10)
        overlayController.show()
        updateInputGate(for: false)
        tick()
    }

    func toggleShieldDetails() {
        shieldDetailsVisible.toggle()
    }

    func toggleSystemAudioMute() {
        do {
            systemAudioMuted = try systemAudioController.toggleMuted()
            lastError = nil
        } catch {
            lastError = error.localizedDescription
        }
    }

    func chooseAllowedApplications() {
        chooseApplications { [weak self] selected in
            guard let self else { return }
            let existing = Set(self.configuration.allowedApplications.map(\.bundleIdentifier))
            self.mutateConfiguration {
                $0.allowedApplications.append(contentsOf: selected.filter { !existing.contains($0.bundleIdentifier) })
            }
        }
    }

    func chooseLimitedApplications() {
        chooseApplications { [weak self] selected in
            guard let self else { return }
            let existing = Set(self.configuration.limitedApplications.map(\.bundleIdentifier))
            self.mutateConfiguration {
                $0.limitedApplications.append(contentsOf: selected.filter { !existing.contains($0.bundleIdentifier) })
            }
        }
    }

    func removeAllowedApplication(_ application: AppDescriptor) {
        mutateConfiguration {
            $0.allowedApplications.removeAll { $0.bundleIdentifier == application.bundleIdentifier }
        }
    }

    func removeLimitedApplication(_ application: AppDescriptor) {
        mutateConfiguration {
            $0.limitedApplications.removeAll { $0.bundleIdentifier == application.bundleIdentifier }
        }
    }

    func openApplication(_ application: AppDescriptor) {
        guard let path = application.bundlePath else {
            lastError = "无法找到 \(application.displayName) 的应用位置。"
            return
        }

        let url = URL(fileURLWithPath: path)
        let configuration = NSWorkspace.OpenConfiguration()
        NSWorkspace.shared.openApplication(at: url, configuration: configuration) { [weak self] app, error in
            Task { @MainActor in
                if let error {
                    self?.lastError = "无法打开 \(application.displayName)：\(error.localizedDescription)"
                    return
                }
                self?.hideShield()
                app?.activate()
            }
        }
    }

    func refreshPermissions() {
        accessibilityTrusted = AXIsProcessTrusted()
        inputMonitoringTrusted = CGPreflightListenEventAccess()
        inputGateRunning = inputGate.isRunning
        onStatusChange?()
    }

    func testInputAccess() {
        refreshPermissions()
        if inputGate.isRunning {
            permissionTestMessage = "键盘事件过滤器当前已经成功运行。"
            return
        }

        do {
            try inputGate.start()
            inputGate.stop()
            inputGateRunning = false
            permissionTestMessage = "测试成功：辅助功能与输入监控均可用。"
        } catch {
            inputGateRunning = false
            permissionTestMessage = "测试未通过：\(error.localizedDescription)"
        }
        refreshPermissions()
    }

    func requestAccessibilityPermission() {
        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(options)
        refreshPermissions()
    }

    func requestInputMonitoringPermission() {
        _ = CGRequestListenEventAccess()
        refreshPermissions()
    }

    func openAccessibilitySettings() {
        let candidates = [
            "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?Privacy_Accessibility",
            "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility",
        ]
        for candidate in candidates {
            if let url = URL(string: candidate), NSWorkspace.shared.open(url) {
                return
            }
        }
    }

    func openLoginItemsSettings() {
        SMAppService.openSystemSettingsLoginItems()
    }

    func setLaunchAtLogin(_ enabled: Bool) {
        do {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
            mutateConfiguration { $0.launchAtLogin = enabled }
            refreshServiceStatuses()
        } catch {
            mutateConfiguration { $0.launchAtLogin = false }
            lastError = "无法更新自动启动设置：\(error.localizedDescription)"
            refreshServiceStatuses()
        }
    }

    func setBackgroundRecovery(_ enabled: Bool) {
        let service = SMAppService.agent(plistName: "com.example.shouping.agent.plist")
        do {
            if enabled {
                try service.register()
            } else {
                try service.unregister()
            }
            mutateConfiguration { $0.backgroundRecovery = enabled }
            refreshServiceStatuses()
        } catch {
            mutateConfiguration { $0.backgroundRecovery = false }
            lastError = "无法更新后台恢复设置：\(error.localizedDescription)"
            refreshServiceStatuses()
        }
    }

    func setHideApplicationInFinder(_ hidden: Bool) {
        if applyFinderVisibility(hidden: hidden) {
            mutateConfiguration { $0.hideApplicationInFinder = hidden }
        } else {
            lastError = "无法修改 Finder 隐藏状态。请确认守屏已安装在“应用程序”文件夹。"
        }
    }

    func requestQuit() {
        guard canTerminateApplication else {
            lastError = "当前专注承诺仍在生效。可在允许时暂停或跳过；后台恢复开启时，即使关闭主程序也会自动拉起。"
            return
        }
        NSApp.terminate(nil)
    }

    func applicationDidBecomeActive() {
        refreshPermissions()
        refreshServiceStatuses()
    }

    var canTerminateApplication: Bool {
        guard configuration.backgroundRecovery else { return true }
        return underlyingRestriction == nil
    }

    var isPreviewing: Bool {
        previewEnd != nil
    }

    var canPauseCurrentRestriction: Bool {
        isPreviewing || (
            activeRestriction != nil
                && configuration.focus.controls.allowPause
                && hasExitPassword
        )
    }

    var canSkipCurrentRestriction: Bool {
        isPreviewing || (
            activeRestriction != nil
                && configuration.focus.controls.allowSkip
                && hasExitPassword
        )
    }

    func clearUsage() {
        usageStore.clear()
        usage = usageStore.daily
        tick()
    }

    func refreshWeather() {
        let city = configuration.appearance.weatherCity
        guard configuration.appearance.weatherEnabled else {
            weather = nil
            isRefreshingWeather = false
            weatherLoadFailed = false
            weatherStatusText = "天气显示已关闭"
            return
        }
        guard !city.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            weather = nil
            isRefreshingWeather = false
            weatherLoadFailed = true
            weatherStatusText = "请填写城市后获取天气"
            return
        }
        guard !isRefreshingWeather else { return }

        isRefreshingWeather = true
        weatherLoadFailed = false
        weatherStatusText = "正在获取天气…"
        Task { [weak self] in
            guard let self else { return }
            do {
                let snapshot = try await weatherService.fetch(city: city)
                guard configuration.appearance.weatherEnabled,
                      configuration.appearance.weatherCity == city else {
                    isRefreshingWeather = false
                    return
                }
                weather = snapshot
                lastWeatherRefresh = Date()
                weatherRetryAfter = nil
                weatherLoadFailed = false
                weatherStatusText = "\(snapshot.city) \(snapshot.condition) \(snapshot.temperatureCelsius)°C"
            } catch {
                if configuration.appearance.weatherEnabled,
                   configuration.appearance.weatherCity == city {
                    weather = nil
                    weatherLoadFailed = true
                    weatherRetryAfter = Date().addingTimeInterval(30)
                    weatherStatusText = error.localizedDescription
                }
            }
            isRefreshingWeather = false
        }
    }

    func dismissWeatherForCurrentShield() {
        weatherHiddenForCurrentShield = true
    }

    func setContinuousReminderEnabled(_ enabled: Bool) {
        mutateConfiguration { $0.cycle.reminderEnabled = enabled }
        if !enabled {
            declineCycleReminder()
        }
    }

    func declineCycleReminder() {
        cycleReminderTracker.resolvePrompt(resetTimer: true)
        cycleReminderPromptVisible = false
        cycleReminderWindowController.hide()
        tick()
    }

    func startCycleReminderRest(minutes: Int) {
        let duration = min(max(minutes, 1), 24 * 60)
        cycleReminderTracker.resolvePrompt(resetTimer: true)
        cycleReminderRestEnd = Date().addingTimeInterval(TimeInterval(duration * 60))
        cycleReminderPromptVisible = false
        cycleReminderWindowController.hide()
        tick()
    }

    func clearError() {
        lastError = nil
    }

    var remainingText: String {
        guard let restriction = activeRestriction else {
            if let unlockEnd = configuration.temporaryUnlockEndUnixTime,
               Date(timeIntervalSince1970: unlockEnd) > Date() {
                return "\(Self.durationText(seconds: Int(Date(timeIntervalSince1970: unlockEnd).timeIntervalSinceNow.rounded()))) 后恢复"
            }
            return "当前没有生效的限制"
        }
        if let endDate = restriction.endDate {
            let seconds = max(0, Int(endDate.timeIntervalSinceNow.rounded()))
            return Self.durationText(seconds: seconds)
        }
        return "今日额度已用完"
    }

    var remainingSeconds: Int {
        guard let endDate = activeRestriction?.endDate else { return 0 }
        return max(0, Int(endDate.timeIntervalSinceNow.rounded()))
    }

    var detailText: String {
        if activeRestriction != nil {
            return remainingText
        }
        if configuration.temporaryUnlockEndUnixTime.map({ Date(timeIntervalSince1970: $0) > Date() }) == true {
            return "所有应用现在可正常使用；专注承诺仍未结束"
        }
        if configuration.skippedRestrictionEndUnixTime.map({ Date(timeIntervalSince1970: $0) > Date() }) == true {
            return "本次限制已跳过；下一轮仍会按规则执行"
        }
        return "当前没有生效的限制"
    }

    private func installWorkspaceObservers() {
        let workspaceCenter = NSWorkspace.shared.notificationCenter
        let activation = workspaceCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.frontmostApplicationDidChange() }
        }
        workspaceObservers.append(activation)

        let wake = workspaceCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.lastTick = Date()
                self?.tick()
                self?.overlayController.relayout()
            }
        }
        workspaceObservers.append(wake)

        let screens = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.overlayController.relayout() }
        }
        applicationObservers.append(screens)

        let activeSpace = workspaceCenter.addObserver(
            forName: NSWorkspace.activeSpaceDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                if self?.shieldVisible == true {
                    self?.overlayController.relayout()
                    self?.overlayController.orderFront()
                }
            }
        }
        workspaceObservers.append(activeSpace)
    }

    private func tick() {
        let now = Date()
        let elapsed = min(max(now.timeIntervalSince(lastTick), 0), 5)
        lastTick = now

        let rolled = usageStore.rollDayIfNeeded(now: now)
        if !rolled, !shieldVisible, elapsed > 0, isUserActive {
            recordFrontmostUsage(seconds: elapsed, now: now)
        }
        secondsSinceUsagePersist += elapsed
        if secondsSinceUsagePersist >= 15 {
            usageStore.persist()
            secondsSinceUsagePersist = 0
        }
        usage = usageStore.daily
        refreshWeatherIfNeeded(now: now)
        if shieldVisible {
            systemAudioMuted = (try? systemAudioController.isMuted()) ?? systemAudioMuted
        }
        if lastHolidayRefreshCheck == nil || now.timeIntervalSince(lastHolidayRefreshCheck!) >= 3_600 {
            refreshHolidayCalendar(force: false)
        }

        if let previewEnd, previewEnd > now {
            activeRestriction = ActiveRestriction(
                reason: .quickFocus,
                endDate: previewEnd,
                blockedBundleIdentifiers: [],
                allowsOnlySelectedApplications: true
            )
            showShield()
            statusText = "正在预览专注屏"
            onStatusChange?()
            return
        } else if previewEnd != nil {
            self.previewEnd = nil
            hideShield()
        }

        updateContinuousUse(elapsed: elapsed)

        let previous = activeRestriction
        var next = ruleEngine.activeRestriction(
            configuration: configuration,
            usage: usage,
            now: now,
            holidayCalendar: holidayCalendar
        )
        if next == nil, let cycleRestEnd = cycleTracker.restEnd, cycleRestEnd > now {
            next = ActiveRestriction(
                reason: .cycleRest,
                endDate: cycleRestEnd,
                blockedBundleIdentifiers: configuration.limitedBundleIdentifiers,
                allowsOnlySelectedApplications: false
            )
        }
        if let cycleReminderRestEnd,
           cycleReminderRestEnd <= now {
            self.cycleReminderRestEnd = nil
            cycleReminderTracker.reset()
        } else if next == nil,
                  let cycleReminderRestEnd,
                  cycleReminderRestEnd > now {
            next = ActiveRestriction(
                reason: .cycleRest,
                endDate: cycleReminderRestEnd,
                blockedBundleIdentifiers: configuration.limitedBundleIdentifiers,
                allowsOnlySelectedApplications: false
            )
        }
        if previous == nil || previous?.reason != next?.reason {
            weatherHiddenForCurrentShield = false
        }
        activeRestriction = next

        if next == nil {
            hideShield()
            if let unlockEnd = configuration.temporaryUnlockEndUnixTime,
               Date(timeIntervalSince1970: unlockEnd) > now {
                statusText = "已暂停 · \(remainingText)"
            } else if let skippedEnd = configuration.skippedRestrictionEndUnixTime,
                      Date(timeIntervalSince1970: skippedEnd) > now {
                statusText = "本次限制已跳过"
            } else {
                statusText = "守屏待命"
            }
        } else if previous == nil || previous?.reason != next?.reason {
            if next?.reason == .preLockGuard {
                NSApp.windows.first { $0.title == "守屏" }?.orderOut(nil)
                frontmostApplicationDidChange()
            } else {
                showShield()
            }
            statusText = "\(next?.reason.title ?? "专注") · \(remainingText)"
        } else if !shieldVisible {
            statusText = "\(next?.reason.title ?? "专注") · 可使用允许的应用"
            frontmostApplicationDidChange()
        } else {
            statusText = "\(next?.reason.title ?? "专注") · \(remainingText)"
        }

        persistenceHygiene(now: now)
        onStatusChange?()
    }

    private func persistenceHygiene(now: Date) {
        var changed = false
        if let end = configuration.focusEndUnixTime, Date(timeIntervalSince1970: end) <= now {
            configuration.focusEndUnixTime = nil
            changed = true
        }
        if let end = configuration.temporaryUnlockEndUnixTime, Date(timeIntervalSince1970: end) <= now {
            configuration.temporaryUnlockEndUnixTime = nil
            changed = true
        }
        if let end = configuration.skippedRestrictionEndUnixTime, Date(timeIntervalSince1970: end) <= now {
            configuration.skippedRestrictionEndUnixTime = nil
            changed = true
        }
        for index in configuration.schedules.indices {
            guard let end = configuration.schedules[index].skippedUntilUnixTime,
                  Date(timeIntervalSince1970: end) <= now else { continue }
            configuration.schedules[index].skippedUntilUnixTime = nil
            changed = true
        }
        if changed {
            configurationStore.save(configuration)
        }
    }

    private func refreshWeatherIfNeeded(now: Date = Date()) {
        guard configuration.appearance.weatherEnabled,
              !configuration.appearance.weatherCity.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return
        }
        guard !isRefreshingWeather else { return }
        if let lastWeatherRefresh,
           now.timeIntervalSince(lastWeatherRefresh) < 1_800 {
            return
        }
        if let weatherRetryAfter, weatherRetryAfter > now {
            return
        }
        refreshWeather()
    }

    @discardableResult
    private func applyFinderVisibility(hidden: Bool) -> Bool {
        let bundleURL = Bundle.main.bundleURL
        let containerURL = bundleURL.deletingLastPathComponent()
        guard bundleURL.pathExtension == "app",
              bundleURL.path.hasPrefix("/Applications/"),
              containerURL.lastPathComponent == "守屏系统组件" else {
            return false
        }

        do {
            var target = containerURL
            var values = URLResourceValues()
            values.isHidden = hidden
            try target.setResourceValues(values)
            return true
        } catch {
            NSLog("Shouping Finder visibility update failed: %@", error.localizedDescription)
            return false
        }
    }

    func refreshHolidayCalendar(force: Bool = true) {
        lastHolidayRefreshCheck = Date()
        if !force,
           let updatedAt = holidayCalendar.updatedAt,
           Date().timeIntervalSince(updatedAt) < 86_400,
           holidayCalendar.loadedYears.contains(Calendar.current.component(.year, from: Date())) {
            return
        }
        let existing = holidayCalendar
        holidayStatusText = "正在更新工作日历…"
        Task { [weak self] in
            guard let self else { return }
            let result = await HolidayCalendarService().refresh(existing: existing)
            self.holidayCalendar = result.calendar
            try? HolidayCalendarCache.save(result.calendar, to: AppSupportPaths.holidayCalendarURL)

            if result.loadedYears.isEmpty {
                self.holidayStatusText = "节假日更新失败，已回退为周一至周五"
            } else {
                let years = result.loadedYears.map(String.init).joined(separator: "、")
                self.holidayStatusText = "已更新中国大陆工作日历：\(years) 年"
            }
            self.tick()
        }
    }

    private func frontmostApplicationDidChange() {
        guard let restriction = activeRestriction else {
            hideShield()
            return
        }

        guard let application = NSWorkspace.shared.frontmostApplication,
              let bundleIdentifier = application.bundleIdentifier else {
            showShield()
            return
        }

        if bundleIdentifier == Self.ownBundleIdentifier {
            if restriction.reason == .preLockGuard {
                hideShield()
            } else {
                showShield()
            }
            return
        }

        let mustBlock = ruleEngine.shouldBlockApplication(
            bundleIdentifier: bundleIdentifier,
            restriction: restriction,
            allowedBundleIdentifiers: configuration.allowedBundleIdentifiers
        )

        if mustBlock {
            if application.bundleIdentifier != "com.apple.loginwindow" {
                application.hide()
            }
            showShield()
        } else {
            hideShield()
        }
    }

    private func showShield() {
        guard activeRestriction != nil || previewEnd != nil else { return }
        if !shieldVisible {
            shieldDetailsVisible = false
        }
        shieldVisible = true
        overlayController.show()
        updateInputGate(for: true)
    }

    private func hideShield() {
        guard shieldVisible else {
            overlayController.hide()
            updateInputGate(for: false)
            return
        }
        shieldVisible = false
        overlayController.hide()
        updateInputGate(for: false)
    }

    private func updateInputGate(for shouldRun: Bool) {
        let strictRequested = shouldRun
            && configuration.focus.strength == .strict
            && configuration.focus.enforceKeyboardLock

        if strictRequested {
            if !inputGate.isRunning {
                do {
                    try inputGate.start()
                    inputGateRunning = true
                    accessibilityTrusted = AXIsProcessTrusted()
                } catch {
                    inputGateRunning = false
                    lastError = error.localizedDescription
                }
            }
        } else if inputGate.isRunning {
            inputGate.stop()
            inputGateRunning = false
        }
    }

    private var isUserActive: Bool {
        CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: .null) < 90
    }

    private func recordFrontmostUsage(seconds: TimeInterval, now: Date) {
        guard let application = NSWorkspace.shared.frontmostApplication,
              let bundleIdentifier = application.bundleIdentifier,
              bundleIdentifier != Self.ownBundleIdentifier else { return }

        let descriptor = AppDescriptor(
            bundleIdentifier: bundleIdentifier,
            displayName: application.localizedName ?? bundleIdentifier,
            bundlePath: application.bundleURL?.path
        )
        usageStore.add(seconds: seconds, to: descriptor, now: now)
    }

    private func updateContinuousUse(elapsed: TimeInterval) {
        let bundleIdentifier = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
        let isLimitedUse = bundleIdentifier.map(configuration.limitedBundleIdentifiers.contains) ?? false
        cycleTracker.update(
            settings: configuration.cycle,
            isLimitedUse: isLimitedUse && !shieldVisible,
            isUserActive: isUserActive,
            elapsed: elapsed,
            now: Date()
        )
        if cycleTracker.restEnd != nil {
            cycleReminderTracker.reset()
            return
        }
        let shouldPrompt = cycleReminderTracker.update(
            settings: configuration.cycle,
            isLimitedUse: isLimitedUse && !shieldVisible,
            isUserActive: isUserActive,
            elapsed: elapsed
        )
        if shouldPrompt {
            cycleReminderPromptVisible = true
            cycleReminderWindowController.show(useMinutes: configuration.cycle.reminderMinutes)
        }
    }

    private var underlyingRestriction: ActiveRestriction? {
        ruleEngine.activeRestriction(
            configuration: configuration,
            usage: usage,
            now: Date(),
            holidayCalendar: holidayCalendar,
            honorTemporaryUnlock: false
        )
    }

    private func refreshServiceStatuses() {
        loginServiceStatusText = Self.statusText(for: SMAppService.mainApp.status)
        backgroundServiceStatusText = Self.statusText(
            for: SMAppService.agent(plistName: "com.example.shouping.agent.plist").status
        )
    }

    private func reconcileServicesForCurrentBuild() {
        let defaultsKey = "registeredServiceBuild"
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "unknown"
        let previousBuild = UserDefaults.standard.string(forKey: defaultsKey)

        if previousBuild != build {
            let mainApp = SMAppService.mainApp
            if configuration.launchAtLogin,
               (mainApp.status == .notRegistered || mainApp.status == .enabled) {
                if mainApp.status == .enabled {
                    try? mainApp.unregister()
                }
                try? mainApp.register()
            }

            let agent = SMAppService.agent(plistName: "com.example.shouping.agent.plist")
            if configuration.backgroundRecovery,
               (agent.status == .notRegistered || agent.status == .enabled) {
                if agent.status == .enabled {
                    try? agent.unregister()
                }
                try? agent.register()
            }
            UserDefaults.standard.set(build, forKey: defaultsKey)
        }

        refreshServiceStatuses()
    }

    private static func statusText(for status: SMAppService.Status) -> String {
        switch status {
        case .enabled:
            return "已注册并在系统允许状态"
        case .requiresApproval:
            return "等待“登录项与扩展”中的系统允许"
        case .notRegistered:
            return "未注册"
        case .notFound:
            return "系统未找到对应服务"
        @unknown default:
            return "未知状态"
        }
    }

    private func chooseApplications(completion: @escaping ([AppDescriptor]) -> Void) {
        let panel = NSOpenPanel()
        panel.title = "选择应用"
        panel.prompt = "添加"
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.allowsMultipleSelection = true
        panel.allowedContentTypes = [.applicationBundle]
        panel.treatsFilePackagesAsDirectories = false

        guard panel.runModal() == .OK else { return }
        let selected = panel.urls.compactMap { url -> AppDescriptor? in
            guard let bundle = Bundle(url: url),
                  let identifier = bundle.bundleIdentifier else { return nil }
            let displayName = bundle.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String
                ?? bundle.object(forInfoDictionaryKey: "CFBundleName") as? String
                ?? url.deletingPathExtension().lastPathComponent
            return AppDescriptor(
                bundleIdentifier: identifier,
                displayName: displayName,
                bundlePath: url.path
            )
        }
        completion(selected)
    }

    static func durationText(seconds: Int) -> String {
        let clamped = max(seconds, 0)
        let hours = clamped / 3600
        let minutes = (clamped % 3600) / 60
        let seconds = clamped % 60
        if hours > 0 {
            return String(format: "%d:%02d:%02d", hours, minutes, seconds)
        }
        return String(format: "%02d:%02d", minutes, seconds)
    }
}

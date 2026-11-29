//
//  清醒 Qingxing v1.2.0 — macOS 菜单栏防睡眠小工具
//
//  功能：合盖/关屏/常亮三种模式 · 按电源条件生效 · App 触发 · 免密模式
//        电池阈值保护 · 启动自检 · SwiftUI 设置面板
//
//  构建：./build.sh
//

import AppKit
import ServiceManagement
import SwiftUI
import UniformTypeIdentifiers

// MARK: - 应用主体

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    private let menu = NSMenu()
    private let power = PowerMonitor()
    private let assertions = AssertionManager()
    private let triggers = AppTriggerMonitor()
    private let state = AppState()

    private var settingsWindow: NSWindow?
    private var batteryGuardTripped = false
    /// 电池保护去抖：连续 N 次采样都低于阈值才触发，避免拔电瞬间的异常读数误判
    private var guardLowStreak = 0
    private let guardRequiredStreak = 3
    private var guardLastSample = Date.distantPast
    /// 周期自愈
    private var reconcileTimer: Timer?
    private var lastForcedReplay = Date.distantPast

    private lazy var panelActions = PanelActions(
        toggleLid: { [weak self] in self?.performLidToggle() },
        screenOffNow: { [weak self] in self?.screenOffNow() },
        pickApp: { [weak self] in self?.pickApp() },
        installHelper: { [weak self] in self?.installHelper() },
        uninstallHelper: { [weak self] in self?.uninstallHelper() },
        toggleLoginItem: { [weak self] in self?.toggleLoginItem() },
        restoreDefaults: { [weak self] in self?.restoreDefaults() }
    )

    // MARK: 生命周期

    func applicationDidFinishLaunching(_ notification: Notification) {
        state.onSettingsChange = { [weak self] in self?.applyAll() }

        if let button = statusItem.button {
            button.image = iconImage(active: false)
        }
        statusItem.menu = menu
        menu.delegate = self

        power.onChange = { [weak self] in
            self?.powerChanged()
        }

        state.helperInstalled = PrivilegedHelper.refresh()
        refreshLidState()
        refreshPowerText()
        applyAll()

        // 确保登录项已注册：这是防睡眠工具，重启后必须自己回来
        let loginStatus = SMAppService.mainApp.status
        if loginStatus == .notRegistered {
            do {
                try SMAppService.mainApp.register()
                Log.write("登录项：未注册 → 已自动注册（status=\(SMAppService.mainApp.status.rawValue)）")
            } catch {
                Log.write("登录项：自动注册失败 \(error.localizedDescription)")
            }
        } else {
            Log.write("登录项：status=\(loginStatus.rawValue)（1=已启用 2=待批准 3=未找到）")
        }

        Log.write("—— 启动 v1.2.0 —— 电源=\(state.powerText) 合盖意图=\(state.wantLidOn) 合盖实际=\(state.lidOn) 免密=\(state.helperInstalled) 电池保护=\(state.batteryGuardOn)@\(state.batteryThreshold)%")

        // 周期自愈：每 10 秒核对一次真实状态，被系统重置就静默重放
        reconcileTimer = Timer.scheduledTimer(withTimeInterval: 10, repeats: true) { [weak self] _ in
            self?.tick()
        }
        if let timer = reconcileTimer {
            RunLoop.main.add(timer, forMode: .common)
        }
        // 立即校准一次（不等第一个 tick）
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
            self?.reconcile(forceLidReapply: true)
        }

        // 监听 App 启动/退出，重新评估触发
        let center = NotificationCenter.default
        center.addObserver(forName: NSWorkspace.didLaunchApplicationNotification, object: nil, queue: .main) { [weak self] _ in
            self?.applyAll()
        }
        center.addObserver(forName: NSWorkspace.didTerminateApplicationNotification, object: nil, queue: .main) { [weak self] _ in
            self?.applyAll()
        }

        if !UserDefaults.standard.bool(forKey: "welcomed") {
            UserDefaults.standard.set(true, forKey: "welcomed")
            showWelcome()
        }

        // 命令行 --show-settings 直接打开设置面板（供测试/自动化）
        if CommandLine.arguments.contains("--show-settings") {
            showSettings()
        }

        // 启动自检（稍等电源/通知中心就绪）
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
            self?.startupSelfCheck()
        }
    }

    // MARK: 状态计算与应用

    private var scopeActive: Bool {
        state.powerScope.active(onAC: power.onAC) && !batteryGuardTripped
    }

    /// 只负责断言类模式（关屏 / 常亮 / App 触发）
    private func applyAssertions() {
        let active = scopeActive
        assertions.setSystemAwake(state.systemAwakeOn && active)
        assertions.setDisplayAwake(state.displayAwakeOn && active)
        triggers.reevaluate(triggers: state.triggerApps, allowed: active)
        state.activeTriggerNames = triggers.activeNames
        state.guardTripped = batteryGuardTripped
    }

    private func applyAll() {
        applyAssertions()
        updateIcon()
    }

    /// 把"用户意图 × 生效条件 × 电池保护"落到实际系统状态（幂等）。
    /// 合盖模式按用户意图全局生效，不跟随电源条件，并定期强制重放以对抗系统重置。
    private func reconcile(forceLidReapply: Bool = false) {
        guard !state.lidBusy else { return }
        applyAssertions()

        if state.wantLidOn && !batteryGuardTripped {
            let stale = Date().timeIntervalSince(lastForcedReplay) > 1800
            if forceLidReapply || !PMSet.isLidDisabledNow() || stale {
                let wasOn = state.lidOn
                lastForcedReplay = Date()
                let ok = PMSet.ensureLidDisabled()
                let now = PMSet.isLidDisabledNow()
                if ok && now {
                    if !wasOn { state.lidRepairCount += 1 }
                    state.lidNeedsAuth = false
                    Log.write("合盖自愈完成：pmset=\(now) 内核合盖策略=\(String(describing: PMSet.clamshellCausesSleep()))")
                } else {
                    state.lidNeedsAuth = true
                    state.guardHint = "合盖模式被系统重置，需要管理员授权才能恢复"
                    Log.write("合盖自愈失败：pmset=\(now) 免密=\(state.helperInstalled)")
                }
            }
        }

        refreshLidState()
        updateIcon()
    }

    /// 每 10 秒：刷新电源、跑电池保护、对齐实际状态
    private func tick() {
        power.refresh()
        refreshPowerText()
        batteryGuardCheck()
        reconcile()
    }

    private func powerChanged() {
        refreshPowerText()
        Log.write("电源变化：\(state.powerText) 生效条件=\(state.powerScope.label)")
        batteryGuardCheck(forceSample: true)
        reconcile()
    }

    private func refreshPowerText() {
        if !power.hasBattery {
            state.powerText = "🖥️  电源：未检测到电池"
        } else if power.onAC {
            state.powerText = "🔌  电源：交流电源（插电中）"
        } else {
            let percent = power.batteryPercent.map { " · \($0)%" } ?? ""
            state.powerText = "🔋  电源：电池供电中\(percent)"
        }
    }

    private func refreshLidState() {
        let lid = PMSet.lidSleepDisabled()
        let now = lid.battery || lid.ac
        if now != state.lidOn {
            Log.write("合盖实际状态：\(now ? "生效" : "未生效")（意图=\(state.wantLidOn)）")
            state.lidOn = now
        }
        updateIcon()
    }

    private func updateIcon() {
        let lidActive = state.lidOn || (state.wantLidOn && !state.lidNeedsAuth)
        let active = lidActive || assertions.systemHeld || assertions.displayHeld || triggers.held
        statusItem.button?.image = iconImage(active: active)
        var tips: [String] = []
        if state.lidOn { tips.append("合盖继续工作") }
        else if state.wantLidOn { tips.append("合盖继续工作（修复中）") }
        if assertions.systemHeld { tips.append("关屏继续工作") }
        if assertions.displayHeld { tips.append("屏幕常亮") }
        if triggers.held { tips.append("App 触发（" + triggers.activeNames.joined(separator: "、") + "）") }
        statusItem.button?.toolTip = tips.isEmpty
            ? "「清醒」— Mac 当前可正常睡眠"
            : "「清醒」保持清醒中：" + tips.joined(separator: "、")
    }

    private func iconImage(active: Bool) -> NSImage? {
        let symbol = active ? "cup.and.saucer.fill" : "moon.zzz.fill"
        guard let image = NSImage(systemSymbolName: symbol, accessibilityDescription: active ? "保持清醒" : "允许睡眠") else {
            return nil
        }
        image.isTemplate = true
        return image
    }

    // MARK: 电池保护

    /// 电池保护：只在电池供电且连续 3 次采样都低于阈值时才触发；
    /// 触发只压运行时状态，绝不改写用户的开关意图，插电/回升后自动恢复。
    private func batteryGuardCheck(forceSample: Bool = false) {
        guard state.batteryGuardOn, power.hasBattery, !power.onAC,
              let percent = power.batteryPercent else {
            if batteryGuardTripped {
                recoverFromGuard(reason: power.onAC ? "已接入电源" : "电池状态不可用")
            }
            guardLowStreak = 0
            return
        }

        // 回升到阈值以上（留 5% 余量，避免在阈值边缘抖动）
        if percent > state.batteryThreshold + 5 {
            if batteryGuardTripped { recoverFromGuard(reason: "电量回升至 \(percent)%") }
            guardLowStreak = 0
            return
        }

        guard percent <= state.batteryThreshold else {
            guardLowStreak = 0
            return
        }

        // 已经触发过就不再重复采样，避免日志被 "(4/3)(5/3)…" 刷屏
        guard !batteryGuardTripped else { return }

        let now = Date()
        if forceSample || now.timeIntervalSince(guardLastSample) >= 4 {
            guardLastSample = now
            guardLowStreak += 1
            Log.write("电池保护采样：\(percent)% ≤ 阈值 \(state.batteryThreshold)%（\(guardLowStreak)/\(guardRequiredStreak)）")
        }
        guard guardLowStreak >= guardRequiredStreak, !batteryGuardTripped else { return }
        triggerGuard(percent: percent)
    }

    private func triggerGuard(percent: Int) {
        batteryGuardTripped = true
        state.guardTripped = true
        Log.write("⚠️ 电池保护触发：\(percent)%（连续 \(guardLowStreak) 次确认），临时关闭防睡眠，用户意图保留")
        applyAssertions()

        var lidOK = true
        if state.wantLidOn {
            let result = PMSet.setLidSleepDisabled(false, profile: "-a", interactive: false)
            lidOK = result.ok
            Log.write("电池保护：关闭合盖模式 \(lidOK ? "成功" : "失败") \(result.message)")
        }
        refreshLidState()

        if lidOK {
            Notify.send("清醒 · 电池保护", body: "电量 \(percent)%，已临时关闭防睡眠并恢复系统睡眠。插电或电量回升后会自动恢复你原来的设置。")
        } else {
            Notify.send("清醒 · 电池保护", body: "电量 \(percent)%，已关闭免权限模式；合盖模式需要管理员密码才能关闭，请点菜单处理。")
        }
    }

    private func recoverFromGuard(reason: String) {
        batteryGuardTripped = false
        state.guardTripped = false
        guardLowStreak = 0
        Log.write("电池保护解除：\(reason)")
        applyAssertions()
        if state.wantLidOn { reconcile(forceLidReapply: true) }
        let restored = state.systemAwakeOn || state.displayAwakeOn || state.wantLidOn
        Notify.send("清醒 · 已恢复", body: restored
            ? "\(reason)，已恢复你之前开启的防睡眠模式。"
            : "\(reason)，已恢复正常。")
    }

    // MARK: 启动自检

    private func startupSelfCheck() {
        let defaults = UserDefaults.standard
        let savedB = defaults.object(forKey: "savedSleepB") as? Int ?? 0
        let savedC = defaults.object(forKey: "savedSleepC") as? Int ?? 0
        guard savedB > 0 || savedC > 0 else { return }

        // 用户想要合盖继续工作：把 pmset 重新拉回来（可能是上次退出/系统重置留下的缺口），
        // 绝不能把"设置被系统清掉"误判成"异常退出残留"再关一遍。
        if state.wantLidOn {
            if !PMSet.isLidDisabledNow() {
                Log.write("启动自检：意图为开但内核未生效，正在重放")
                if PMSet.ensureLidDisabled() {
                    state.lidRepairCount += 1
                    Notify.send("清醒 · 启动自检", body: "检测到合盖设置被系统重置，已按你上次的选择自动恢复。")
                } else {
                    state.lidNeedsAuth = true
                }
            }
            return
        }

        let lid = PMSet.lidSleepDisabled()
        if lid.battery || lid.ac { return }
        // 合盖已关但保存值还在 → 检查闲置睡眠是否仍被改成"永不"（异常退出残留）
        let current = PMSet.sleepTimers()
        if (current.battery == 0 && savedB > 0) || (current.ac == 0 && savedC > 0) {
            let result = PMSet.setLidSleepDisabled(false, profile: "-a", interactive: false)
            if result.ok {
                Log.write("启动自检：清理异常退出残留的 sleep=0")
                Notify.send("清醒 · 启动自检", body: "检测到上次异常退出的残留设置（闲置睡眠被改为\"永不\"），已自动恢复原值。")
            } else {
                Notify.send("清醒 · 启动自检", body: "检测到残留设置：闲置睡眠计时仍为\"永不\"。请点击菜单栏图标选择\"恢复 macOS 默认\"修复（需要密码）。")
            }
        } else {
            PMSet.clearSavedSleepTimers()
        }
    }

    // MARK: 菜单

    func menuNeedsUpdate(_ menu: NSMenu) {
        rebuildMenu()
    }

    private func rebuildMenu() {
        menu.removeAllItems()
        power.refresh()
        refreshPowerText()
        refreshLidState()
        state.helperInstalled = PrivilegedHelper.refresh()
        state.loginItemEnabled = SMAppService.mainApp.status == .enabled

        // —— 状态区 ——
        addItem(state.powerText, enabled: false)

        var active: [String] = []
        if state.wantLidOn && state.lidOn { active.append("合盖继续工作") }
        if assertions.systemHeld { active.append("关屏继续工作") }
        if assertions.displayHeld { active.append("屏幕常亮") }
        if !state.activeTriggerNames.isEmpty {
            active.append("App 触发（" + state.activeTriggerNames.joined(separator: "、") + "）")
        }

        if active.isEmpty {
            addItem("😴  Mac 可正常睡眠（未开启任何模式）", enabled: false)
        } else {
            addItem("✅  保持清醒中：" + active.joined(separator: "、"), enabled: false)
        }
        if state.wantLidOn && !state.lidOn {
            addItem("⚠️  合盖模式未生效，正在自动修复…", enabled: false)
        }
        if state.lidRepairCount > 0 {
            addItem("🛠️  已自动修复合盖设置 \(state.lidRepairCount) 次", enabled: false)
        }
        if (state.systemAwakeOn || state.displayAwakeOn) && !scopeActive {
            addItem("⏸️  当前电源不满足生效条件（\(state.powerScope.label)），暂不生效", enabled: false)
        }
        if state.guardTripped {
            addItem("🛡️  电池低于阈值，已临时恢复睡眠（插电后自动恢复）", enabled: false)
        }

        menu.addItem(.separator())

        // —— 模式开关 ——
        let lidItem = addItem("🌙  合盖继续工作（扣盖不休眠）", action: #selector(toggleLid(_:)))
        lidItem.state = state.wantLidOn ? .on : .off
        lidItem.toolTip = "合上盖子（扣盖）后 Mac 继续运行，屏幕关闭、任务不断。\n\(state.helperInstalled ? "免密已启用，切换无需密码，被系统重置会自动重放。" : "切换需要输入管理员密码（可在设置中安装免密组件）。")\n全局生效，不随电源条件变化。\n⚠️ 合盖运行时请注意散热；用电池时也会持续耗电。"

        let systemItem = addItem("🌑  关屏继续工作（屏幕可熄、任务不断）", action: #selector(toggleSystemAwake(_:)))
        systemItem.state = state.systemAwakeOn ? .on : .off
        systemItem.toolTip = "系统保持唤醒，屏幕到时间会正常熄灭（也可点\"立即关屏\"）。\n下载、编译、跑任务都不中断。基于 IOKit 断言实现，无需任何权限。"

        let displayItem = addItem("☀️  屏幕常亮（不熄屏、不休眠）", action: #selector(toggleDisplayAwake(_:)))
        displayItem.state = state.displayAwakeOn ? .on : .off
        displayItem.toolTip = "屏幕和系统都不进入睡眠，相当于一直 caffeinate -d。"

        let triggerItem = addItem("🎯  App 触发\(state.activeTriggerNames.isEmpty ? "" : "：\(state.activeTriggerNames.joined(separator: "、"))")", action: #selector(openSettings(_:)))
        triggerItem.toolTip = "在设置面板中管理：指定 App 运行时自动保持唤醒。"

        let screenOff = addItem("⏻  一键：立即关屏并继续工作", action: #selector(screenOffAction(_:)))
        screenOff.toolTip = "自动打开\"关屏继续工作\"，然后立即熄灭屏幕；任务继续运行。\n按任意键 / 动一下鼠标即可点亮屏幕。"

        menu.addItem(.separator())

        // —— 生效条件 ——
        let scopeItem = addItem("⚡  生效条件（对以上模式）")
        scopeItem.toolTip = "决定各模式在什么电源状态下生效。\n· 断言类模式（关屏/常亮/App 触发）：切换电源时自动生效或恢复。\n· 合盖模式：按 pmset 的对应电源配置设置（修改后请重新开关一次合盖模式）。"
        let submenu = NSMenu()
        for s in PowerScope.allCases {
            let item = NSMenuItem(title: s.label, action: #selector(setScope(_:)), keyEquivalent: "")
            item.target = self
            item.state = (s == state.powerScope) ? .on : .off
            item.representedObject = s.rawValue
            switch s {
            case .always: item.toolTip = "无论插不插电源，三种模式都生效"
            case .acOnly: item.toolTip = "插着电源时生效；拔掉电源后自动恢复正常睡眠"
            case .batteryOnly: item.toolTip = "只用电池时生效；插上电源后自动恢复正常"
            }
            submenu.addItem(item)
        }
        scopeItem.submenu = submenu

        menu.addItem(.separator())

        // —— 其他 ——
        let settings = addItem("⚙️  设置…", action: #selector(openSettings(_:)))
        settings.keyEquivalent = ","
        settings.keyEquivalentModifierMask = .command

        let restore = addItem("↩️  恢复 macOS 默认（允许正常睡眠）", action: #selector(restoreDefaultsAction(_:)))
        restore.toolTip = "关闭所有模式，并清除 pmset 的 disablesleep 设置（需要管理员密码）"

        let loginItem = addItem("🚀  登录时自动启动", action: #selector(toggleLaunchAtLogin(_:)))
        loginItem.state = state.loginItemEnabled ? .on : .off

        addItem("ℹ️  关于「清醒」", action: #selector(showAbout(_:)))
        addItem("✕  退出", action: #selector(NSApplication.terminate(_:)), targetSelf: false)
    }

    @discardableResult
    private func addItem(_ title: String, action: Selector? = nil, targetSelf: Bool = true, enabled: Bool = true) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
        item.target = (action == nil || !targetSelf) ? nil : self
        item.isEnabled = enabled
        menu.addItem(item)
        return item
    }

    // MARK: 设置面板

    private func showSettings() {
        if settingsWindow == nil {
            let window = NSWindow(
                contentViewController: NSHostingController(
                    rootView: SettingsView(state: state, actions: panelActions)))
            window.title = "清醒 · 设置"
            window.styleMask.insert(.closable)
            window.styleMask.insert(.miniaturizable)
            window.isReleasedWhenClosed = false
            window.setContentSize(NSSize(width: 520, height: 840))
            window.center()
            settingsWindow = window
        }
        settingsWindow?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    private func pickApp() {
        let panel = NSOpenPanel()
        panel.title = "选择要监视的 App"
        panel.message = "这些 App 运行时，自动保持 Mac 唤醒（屏幕可熄灭）"
        panel.allowedContentTypes = [UTType.application]
        panel.directoryURL = URL(fileURLWithPath: "/Applications")
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        NSApp.activate(ignoringOtherApps: true)
        guard panel.runModal() == .OK, let url = panel.url,
              let bundle = Bundle(url: url), let bundleId = bundle.bundleIdentifier else { return }
        let name = FileManager.default.displayName(atPath: url.path)
        if !state.triggerApps.contains(where: { $0.bundleId == bundleId }) {
            state.triggerApps.append(TriggerApp(bundleId: bundleId, name: name))
            applyAll()
        }
    }

    // MARK: 免密组件

    private func installHelper() {
        let result = PrivilegedHelper.install()
        state.helperInstalled = PrivilegedHelper.isInstalled
        if result.ok {
            NSApp.activate(ignoringOtherApps: true)
            let alert = NSAlert()
            alert.messageText = "免密模式已启用"
            alert.informativeText = "以后切换\"合盖继续工作\"、电池低电量自动保护都不再需要密码。\n\n已写入：\n· /usr/local/bin/qingxing-privileged（白名单助手，只接受固定的 pmset 变更）\n· /etc/sudoers.d/qingxing（仅允许当前用户免密执行该助手）\n\n可随时在设置中卸载。"
            alert.runModal()
        } else {
            showAlert("安装失败", informative: result.message)
        }
    }

    private func uninstallHelper() {
        let result = PrivilegedHelper.uninstall()
        state.helperInstalled = PrivilegedHelper.isInstalled
        if result.ok {
            NSApp.activate(ignoringOtherApps: true)
            let alert = NSAlert()
            alert.messageText = "免密模式已卸载"
            alert.informativeText = "已删除助手与 sudoers 规则。之后切换合盖模式会重新需要管理员密码。"
            alert.runModal()
        } else {
            showAlert("卸载失败", informative: result.message)
        }
    }

    // MARK: 动作

    @objc private func toggleLid(_ sender: NSMenuItem) {
        performLidToggle()
    }

    private func performLidToggle() {
        guard !state.lidBusy else { return }
        state.lidBusy = true
        let turningOn = !state.wantLidOn
        // 授权弹窗不能在菜单追踪事件里同步执行，挪到下一个 runloop
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            defer { self.state.lidBusy = false }
            let previousWanted = self.state.wantLidOn
            if !turningOn {
                // 先落下意图，避免自愈逻辑在关闭过程中把它又开回来
                self.state.wantLidOn = false
            }
            // 始终用全局配置：macOS 26/27 不再可靠地保存分电源的 disablesleep
            let result = PMSet.setLidSleepDisabled(turningOn, profile: "-a")
            if result.ok {
                self.state.wantLidOn = turningOn
                self.state.lidNeedsAuth = false
                UserDefaults.standard.set(turningOn, forKey: "wantLid")
                Log.write("用户切换合盖模式：\(turningOn ? "开" : "关") 成功")
            } else {
                self.state.wantLidOn = previousWanted
                if !result.cancelled {
                    self.showAlert("设置失败",
                                   informative: "执行 pmset 失败：\(result.message)\n\n也可以在终端手动执行：\n/usr/bin/pmset -a disablesleep \(turningOn ? "1" : "0")")
                }
            }
            self.refreshLidState()
            self.reconcile(forceLidReapply: turningOn)
        }
    }

    @objc private func toggleSystemAwake(_ sender: NSMenuItem) {
        state.systemAwakeOn.toggle()
        sender.state = state.systemAwakeOn ? .on : .off
    }

    @objc private func toggleDisplayAwake(_ sender: NSMenuItem) {
        state.displayAwakeOn.toggle()
        sender.state = state.displayAwakeOn ? .on : .off
    }

    @objc private func setScope(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? Int,
              let scope = PowerScope(rawValue: raw) else { return }
        state.powerScope = scope
        for item in sender.menu?.items ?? [] {
            item.state = (item.representedObject as? Int) == raw ? .on : .off
        }
    }

    @objc private func screenOffAction(_ sender: NSMenuItem) {
        screenOffNow()
    }

    private func screenOffNow() {
        state.systemAwakeOn = true
        applyAll()
        // 稍等界面收起再熄屏，避免和动画打架
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
            PMSet.run(["displaysleepnow"])
        }
    }

    @objc private func restoreDefaultsAction(_ sender: NSMenuItem) {
        restoreDefaults()
    }

    private func restoreDefaults() {
        state.systemAwakeOn = false
        state.displayAwakeOn = false
        state.wantLidOn = false
        UserDefaults.standard.set(false, forKey: "wantLid")
        batteryGuardTripped = false
        guardLowStreak = 0
        lastForcedReplay = .distantPast
        Log.write("用户执行「恢复 macOS 默认」")
        applyAll()
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            let result = PMSet.setLidSleepDisabled(false, profile: "-a")
            if result.ok {
                self.refreshLidState()
                self.showAlert("已恢复默认", informative: "所有防睡眠模式已关闭，macOS 恢复正常睡眠行为（含合盖睡眠）。")
            } else if !result.cancelled {
                self.showAlert("恢复失败", informative: "清除 pmset 设置失败：\(result.message)")
            }
        }
    }

    @objc private func toggleLaunchAtLogin(_ sender: NSMenuItem) {
        toggleLoginItem()
    }

    private func toggleLoginItem() {
        do {
            if SMAppService.mainApp.status == .enabled {
                try SMAppService.mainApp.unregister()
            } else {
                try SMAppService.mainApp.register()
            }
            state.loginItemEnabled = SMAppService.mainApp.status == .enabled
        } catch {
            state.loginItemEnabled = SMAppService.mainApp.status == .enabled
            showAlert("设置登录项失败", informative: "\(error.localizedDescription)\n\n提示：建议先把「清醒」放在\"应用程序\"文件夹后再开启登录启动。")
        }
    }

    @objc private func openSettings(_ sender: NSMenuItem) {
        showSettings()
    }

    @objc private func showAbout(_ sender: NSMenuItem) {
        let alert = NSAlert()
        alert.messageText = "清醒 Qingxing v1.2.0"
        alert.informativeText = """
        开源的 macOS 菜单栏防睡眠小工具（简体中文）。

        🌙 合盖继续工作 —— 扣盖不休眠，pmset disablesleep 实现
        🌑 关屏继续工作 —— IOKit 断言，屏幕可熄、任务不断
        ☀️ 屏幕常亮 —— 屏幕和系统都不睡眠
        ⚡ 生效条件 —— 始终 / 仅插电源时 / 仅用电池时
        🎯 App 触发 —— 指定 App 运行时自动保持唤醒
        🔑 免密模式 —— 白名单助手 + sudoers，切换不再要密码
        🛡️ 电池保护 —— 低电量自动恢复睡眠 + 启动自检

        注意：合盖运行时请注意散热；用电池合盖运行会持续耗电。
        设置面板：菜单 → ⚙️ 设置…（⌘,）
        """
        alert.alertStyle = .informational
        NSApp.activate(ignoringOtherApps: true)
        alert.runModal()
    }

    // MARK: 提示

    private func showWelcome() {
        let alert = NSAlert()
        alert.messageText = "「清醒」已开始在菜单栏运行"
        alert.informativeText = "点击菜单栏的 🌙/☕ 图标即可：\n· 合盖继续工作（扣盖不休眠）\n· 关屏继续工作（屏幕可熄、任务不断）\n· 屏幕常亮 · App 触发 · 电池保护\n· 选择\"仅插电源 / 仅用电池\"时生效\n\n更多选项在 ⚙️ 设置… 中，随时可一键恢复 macOS 默认行为。"
        alert.alertStyle = .informational
        NSApp.activate(ignoringOtherApps: true)
        alert.runModal()
    }

    private func showAlert(_ title: String, informative: String) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = informative
        alert.alertStyle = .informational
        NSApp.activate(ignoringOtherApps: true)
        alert.runModal()
    }
}

// MARK: - 启动

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()

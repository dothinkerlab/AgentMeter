import SwiftUI
import AppKit
import Combine
import UserNotifications
import AgentMeterCore

/// Mac 菜单栏 app:既采集(读 Keychain → 调端点 → 写 CloudKit 给手表)又显示。
/// 非沙盒、Hardened Runtime。"绝不直连端点"等约束都在 Core 的 QuotaCollector 里守。
///
/// 菜单栏用 AppKit 的 `NSStatusItem` + `NSPopover`,不用 SwiftUI 的
/// `MenuBarExtra(.window)`:后者把带文字的 label 栅格化成非 template 图,在深色菜单栏/
/// 深色壁纸上会渲染成黑块;且 `.window` 弹窗会随内容(尤其重复动画)反复重新定位而"飘移"。
/// `NSStatusItem` 的 button image 设 `isTemplate = true` 能正确随外观反色;`NSPopover`
/// 锚定在按钮上,内容尺寸变化就地缩放、不漂移。
@main
struct AgentMeterMacApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate

    var body: some Scene {
        Settings {
            MacSettingsView(model: delegate.model)
        }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let model = AppModel()

    private var statusItem: NSStatusItem?
    private let popover = NSPopover()
    private var screenshotSettingsWindow: NSWindow?
    private var cancellables: Set<AnyCancellable> = []

    private var isRunningUnitTests: Bool {
        ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
            || NSClassFromString("XCTestCase") != nil
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        UNUserNotificationCenter.current().delegate = self
        setUpStatusItem()
        setUpPopover()

        // 模型每次发布(采集完成 / 登录项变化)就刷新菜单栏 label 的 % 和图标。
        // receive(on:) 把回调推到下一轮 runloop,确保读到的是变更后的值(objectWillChange 在变更前触发)。
        model.objectWillChange
            .receive(on: RunLoop.main)
            .sink { [weak self] in self?.refreshButton() }
            .store(in: &cancellables)

        let isProviderSettingsScreenshot = ProcessInfo.processInfo.arguments.contains(
            "--agentmeter-screenshot-provider-settings"
        )
        if isProviderSettingsScreenshot {
            // 截图模式直接托管同一个 Settings 根视图，不依赖系统 Settings scene
            // 注册时机，也不启动采集循环或读取 provider 凭据。
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in
                self?.showProviderSettingsScreenshotWindow()
            }
        } else if !isRunningUnitTests {
            // Hosted unit tests must not read real credentials, call provider endpoints,
            // or write to the user's CloudKit container.
            model.start()
        }
    }

    private func setUpStatusItem() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = item.button {
            button.imagePosition = .imageLeading
            button.action = #selector(togglePopover)
            button.target = self
        }
        statusItem = item
        refreshButton()
    }

    private func setUpPopover() {
        popover.behavior = .transient   // 点击别处自动收起
        let hosting = NSHostingController(rootView: MenuBarContentView(model: model))
        hosting.sizingOptions = [.preferredContentSize]   // 弹窗随 SwiftUI 内容高度就地缩放
        popover.contentViewController = hosting
    }

    private func showProviderSettingsScreenshotWindow() {
        let hosting = NSHostingController(rootView: MacSettingsView(model: model))
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 820, height: 600),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = "AgentMeter Settings"
        window.contentViewController = hosting
        window.isReleasedWhenClosed = false
        window.center()
        screenshotSettingsWindow = window
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    /// 刷新菜单栏图标 + 文字。两种图标都 `isTemplate = true`,随菜单栏外观自动反色(深色壁纸/深色模式不发黑)。
    /// 正常态用定制的「仪表」模板图;陈旧/无数据回落到 SF Symbol(感叹三角等)。
    private func refreshButton() {
        guard let button = statusItem?.button else { return }
        button.title = model.statusText.isEmpty ? "" : " \(model.statusText)"
        button.image = healthy ? meterTemplateImage() : symbolImage(model.statusSymbol)
    }

    /// 有首选快照且未陈旧 = 正常态,用仪表模板图。
    private var healthy: Bool {
        guard let snapshot = model.preferredSnapshot else { return false }
        return !model.isStale(snapshot)
    }

    private func meterTemplateImage() -> NSImage? {
        let image = NSImage(named: "MenuBarMeterTemplate")
        image?.isTemplate = true
        image?.size = NSSize(width: 18, height: 18)
        return image
    }

    private func symbolImage(_ name: String) -> NSImage? {
        let image = NSImage(systemSymbolName: name, accessibilityDescription: "AgentMeter")
        image?.isTemplate = true
        return image
    }

    @objc private func togglePopover() {
        guard let button = statusItem?.button else { return }
        if popover.isShown {
            popover.performClose(nil)
        } else {
            popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
            // 激活并把弹窗设为 key,内部的开关/刷新按钮才能立刻接收点击。
            NSApp.activate(ignoringOtherApps: true)
            popover.contentViewController?.view.window?.makeKey()
        }
    }
}


extension AppDelegate: UNUserNotificationCenterDelegate {
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse, withCompletionHandler completionHandler: @escaping () -> Void) {
        let userInfo = response.notification.request.content.userInfo
        let isCodexResume = userInfo["codexResume"] as? Bool == true
        let isAntigravity = userInfo["antigravityResume"] as? Bool == true
            || userInfo["antigravityReset"] as? Bool == true
        Task { @MainActor in
            if isCodexResume {
                let host = NSHostingController(rootView: MacSettingsView(model: self.model, initialSelection: .automatic(.chatGPT)))
                if let window = self.screenshotSettingsWindow {
                    window.contentViewController = host
                    window.makeKeyAndOrderFront(nil)
                } else {
                    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 820, height: 680),
                        styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
                    window.title = L10n.string("Codex 自动恢复")
                    window.contentViewController = host
                    window.isReleasedWhenClosed = false
                    window.center()
                    self.screenshotSettingsWindow = window
                    window.makeKeyAndOrderFront(nil)
                }
                NSApp.activate(ignoringOtherApps: true)
            } else if isAntigravity {
                let host = NSHostingController(rootView: MacSettingsView(model: self.model, initialSelection: .antigravity))
                if let window = self.screenshotSettingsWindow {
                    window.contentViewController = host
                    window.makeKeyAndOrderFront(nil)
                } else {
                    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 820, height: 680),
                        styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
                    window.title = "Antigravity"
                    window.contentViewController = host
                    window.isReleasedWhenClosed = false
                    window.center()
                    self.screenshotSettingsWindow = window
                    window.makeKeyAndOrderFront(nil)
                }
                NSApp.activate(ignoringOtherApps: true)
            }
            completionHandler()
        }
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
        willPresent notification: UNNotification, withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .sound])
    }
}

import AppKit
import Foundation
import WebKit

// MARK: - Stdin EOF 守护：必须用全局变量强引用 DispatchSource，否则 ARC 会立即释放取消监听
private var globalStdinSource: DispatchSourceRead?

func watchStdinEOF() {
  let src = DispatchSource.makeReadSource(fileDescriptor: STDIN_FILENO, queue: .main)
  src.setEventHandler {
    var buf = [UInt8](repeating: 0, count: 64)
    let n = Darwin.read(STDIN_FILENO, &buf, buf.count)
    if n <= 0 { exit(0) }
  }
  src.resume()
  globalStdinSource = src
}

// MARK: - 子命令 1：零轮询监听 Music.app 系统广播（0% CPU、零 osascript、毫秒级响应）
func runWatcher() -> Never {
  watchStdinEOF()
  let center = DistributedNotificationCenter.default()
  center.addObserver(
    forName: NSNotification.Name("com.apple.Music.playerInfo"),
    object: nil,
    queue: .main
  ) { note in
    let info = note.userInfo ?? [:]
    let rawState = (info["Player State"] as? String ?? "Stopped").lowercased()
    let state: String
    if rawState.contains("play") {
      state = "playing"
    } else if rawState.contains("pause") {
      state = "paused"
    } else {
      state = "stopped"
    }

    var payload: [String: Any] = ["event": "playerInfo", "state": state]
    payload["name"] = (info["Name"] as? String) ?? ""
    payload["artist"] = (info["Artist"] as? String) ?? ""
    payload["album"] = (info["Album"] as? String) ?? ""
    if let ms = (info["Total Time"] as? NSNumber)?.doubleValue, ms > 0 {
      payload["duration"] = (ms / 1000.0 * 100).rounded() / 100
    }
    if let pos = (info["Player Position"] as? NSNumber)?.doubleValue
      ?? (info["Elapsed Time"] as? NSNumber)?.doubleValue {
      payload["position"] = pos
    }

    if let data = try? JSONSerialization.data(withJSONObject: payload, options: []),
       let line = String(data: data, encoding: .utf8) {
      print(line)
      fflush(stdout)
    }
  }

  print("{\"event\":\"ready\"}")
  fflush(stdout)
  RunLoop.main.run()
  exit(0)
}

// MARK: - 子命令 2：原生无边框置顶毛玻璃悬浮窗 + 菜单栏控制器
final class FloatingPanel: NSPanel {
  override var canBecomeKey: Bool { !ignoresMouseEvents }
  override var canBecomeMain: Bool { false }
}

final class CompanionApp: NSObject, NSApplicationDelegate, WKScriptMessageHandler, NSWindowDelegate {
  // 三档原生样式：float = 单行极简悬浮条（默认，面积约屏幕 1/18）；pip = 多行纯歌词；album = 专辑封面完整版
  private enum StyleMode: String {
    case float = "float"
    case pip = "pip"
    case album = "album"
  }

  private let baseURL: String
  private let watchParent: Bool
  private var panel: FloatingPanel!
  private var glassView: NSVisualEffectView!
  private var webView: WKWebView!
  private var statusItem: NSStatusItem!

  private var isLocked = false
  private var isTransparent = false
  private var styleMode: StyleMode = .float
  private var preSettingsFrame: NSRect?
  private var suppressSaveFrame = false

  private let defaults = UserDefaults.standard
  private let transKey = "amlyrics.native.transparent"
  private let styleKey = "amlyrics.native.style.v2"

  init(baseURL: String, watchParent: Bool) {
    self.baseURL = baseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
    self.watchParent = watchParent
    super.init()
    if defaults.object(forKey: transKey) != nil {
      isTransparent = defaults.bool(forKey: transKey)
    }
    if let raw = defaults.string(forKey: styleKey), let m = StyleMode(rawValue: raw) {
      styleMode = m
    }
  }

  private func frameKey(for mode: StyleMode) -> String {
    "amlyrics.native.frame.v2.\(mode.rawValue)"
  }

  func applicationDidFinishLaunching(_ notification: Notification) {
    if watchParent { watchStdinEOF() }
    setupPanel()
    setupStatusItem()
    loadCurrentPage()
  }

  private func targetURL(openSettings: Bool = false) -> URL {
    var comps = URLComponents(string: baseURL) ?? URLComponents(string: "http://127.0.0.1:8777")!
    var items = [URLQueryItem(name: "native", value: "1")]
    switch styleMode {
    case .float: items.append(URLQueryItem(name: "float", value: "1"))
    case .pip:   items.append(URLQueryItem(name: "pip", value: "1"))
    case .album: items.append(URLQueryItem(name: "album", value: "1"))
    }
    if isTransparent { items.append(URLQueryItem(name: "transparent", value: "1")) }
    if openSettings { items.append(URLQueryItem(name: "settings", value: "1")) }
    comps.queryItems = items
    return comps.url!
  }

  private func defaultRect(for mode: StyleMode) -> NSRect {
    let screen = NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
    switch mode {
    case .float:
      // 默认紧凑单行悬浮胶囊：约 540×126（仅占屏幕面积 ~5%，远小于 1/5），大字醒目不挡视线
      let w: CGFloat = min(540, screen.width * 0.42)
      let h: CGFloat = 126
      return NSRect(x: screen.maxX - w - 28, y: screen.minY + 36, width: w, height: h)
    case .pip:
      let w: CGFloat = min(760, screen.width * 0.55)
      let h: CGFloat = 240
      return NSRect(x: screen.midX - w / 2, y: screen.minY + 48, width: w, height: h)
    case .album:
      let w: CGFloat = min(1060, screen.width * 0.76)
      let h: CGFloat = 580
      return NSRect(x: screen.midX - w / 2, y: screen.midY - h / 2, width: w, height: h)
    }
  }

  private func savedOrDefaultRect(for mode: StyleMode) -> NSRect {
    if let saved = defaults.string(forKey: frameKey(for: mode)) {
      let r = NSRectFromString(saved)
      if r.width >= 220 && r.height >= 64 { return r }
    }
    return defaultRect(for: mode)
  }

  private func setupPanel() {
    let rect = savedOrDefaultRect(for: styleMode)
    panel = FloatingPanel(
      contentRect: rect,
      styleMask: [.borderless, .resizable, .nonactivatingPanel, .fullSizeContentView],
      backing: .buffered,
      defer: false
    )
    panel.isFloatingPanel = true
    panel.level = .floating
    panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
    panel.hidesOnDeactivate = false
    panel.isOpaque = false
    panel.backgroundColor = .clear
    panel.hasShadow = true
    panel.minSize = NSSize(width: 220, height: 68)
    panel.delegate = self

    let container = NSView(frame: NSRect(origin: .zero, size: rect.size))
    container.autoresizingMask = [.width, .height]
    container.wantsLayer = true
    container.layer?.cornerRadius = 16
    container.layer?.masksToBounds = true
    container.layer?.borderWidth = 0.75
    container.layer?.borderColor = NSColor(calibratedWhite: 1.0, alpha: 0.16).cgColor

    glassView = NSVisualEffectView(frame: container.bounds)
    glassView.autoresizingMask = [.width, .height]
    glassView.material = .hudWindow
    glassView.blendingMode = .behindWindow
    glassView.state = .active

    let cfg = WKWebViewConfiguration()
    cfg.userContentController.add(self, name: "amNative")
    webView = WKWebView(frame: container.bounds, configuration: cfg)
    webView.autoresizingMask = [.width, .height]
    webView.setValue(false, forKey: "drawsBackground")

    container.addSubview(glassView)
    container.addSubview(webView)
    panel.contentView = container
    panel.orderFrontRegardless()
  }

  private func loadCurrentPage(openSettings: Bool = false) {
    webView.load(URLRequest(url: targetURL(openSettings: openSettings)))
  }

  func windowDidResize(_ notification: Notification) { saveFrame() }
  func windowDidMove(_ notification: Notification) { saveFrame() }

  private func saveFrame() {
    guard !suppressSaveFrame, preSettingsFrame == nil else { return }
    defaults.set(NSStringFromRect(panel.frame), forKey: frameKey(for: styleMode))
  }

  // 在极小单行悬浮窗里点「设置」时临时平滑展开以容纳面板，关掉设置后自动缩回原尺寸
  private func expandForSettingsIfNeeded() {
    guard preSettingsFrame == nil else { return }
    let cur = panel.frame
    let minW: CGFloat = 480
    let minH: CGFloat = 430
    guard cur.width < minW || cur.height < minH else { return }
    preSettingsFrame = cur
    let screen = panel.screen?.visibleFrame ?? NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
    let nw = max(cur.width, min(minW, screen.width - 24))
    let nh = max(cur.height, min(minH, screen.height - 24))
    let nx = min(max(cur.midX - nw / 2, screen.minX + 12), screen.maxX - nw - 12)
    let ny = min(max(cur.midY - nh / 2, screen.minY + 12), screen.maxY - nh - 12)
    suppressSaveFrame = true
    panel.setFrame(NSRect(x: nx, y: ny, width: nw, height: nh), display: true, animate: true)
    suppressSaveFrame = false
  }

  private func restoreAfterSettingsIfNeeded() {
    guard let prev = preSettingsFrame else { return }
    preSettingsFrame = nil
    suppressSaveFrame = true
    panel.setFrame(prev, display: true, animate: true)
    suppressSaveFrame = false
  }

  private func setupStatusItem() {
    statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    if let btn = statusItem.button {
      if #available(macOS 11.0, *),
         let img = NSImage(systemSymbolName: "music.note", accessibilityDescription: "中日歌词") {
        img.isTemplate = true
        btn.image = img
      } else {
        btn.title = "♪"
      }
      btn.toolTip = "am-lyrics 悬浮歌词控制"
    }
    rebuildMenu()
  }

  private func rebuildMenu() {
    let menu = NSMenu()

    let toggleVis = NSMenuItem(
      title: panel.isVisible ? "隐藏悬浮歌词窗" : "显示悬浮歌词窗",
      action: #selector(onToggleVisible),
      keyEquivalent: ""
    )
    toggleVis.target = self
    menu.addItem(toggleVis)

    let lockItem = NSMenuItem(title: "锁定位置 · 鼠标穿透", action: #selector(onToggleLock), keyEquivalent: "")
    lockItem.target = self
    lockItem.state = isLocked ? .on : .off
    menu.addItem(lockItem)

    let transItem = NSMenuItem(title: "透明桌面毛玻璃底 (HUD)", action: #selector(onToggleTransparent), keyEquivalent: "")
    transItem.target = self
    transItem.state = isTransparent ? .on : .off
    menu.addItem(transItem)

    menu.addItem(.separator())

    let mFloat = NSMenuItem(title: "悬浮模式（单行大字 · 推荐）", action: #selector(onSelectFloat), keyEquivalent: "")
    mFloat.target = self
    mFloat.state = styleMode == .float ? .on : .off
    menu.addItem(mFloat)

    let mPip = NSMenuItem(title: "多行纯歌词模式", action: #selector(onSelectPip), keyEquivalent: "")
    mPip.target = self
    mPip.state = styleMode == .pip ? .on : .off
    menu.addItem(mPip)

    let mAlbum = NSMenuItem(title: "专辑封面完整模式", action: #selector(onSelectAlbum), keyEquivalent: "")
    mAlbum.target = self
    mAlbum.state = styleMode == .album ? .on : .off
    menu.addItem(mAlbum)

    menu.addItem(.separator())

    let laterItem = NSMenuItem(title: "时间校准：歌词慢 0.1s", action: #selector(onSyncLater), keyEquivalent: "")
    laterItem.target = self
    menu.addItem(laterItem)

    let earlierItem = NSMenuItem(title: "时间校准：歌词快 0.1s", action: #selector(onSyncEarlier), keyEquivalent: "")
    earlierItem.target = self
    menu.addItem(earlierItem)

    let resetSyncItem = NSMenuItem(title: "重置时间校准", action: #selector(onSyncReset), keyEquivalent: "")
    resetSyncItem.target = self
    menu.addItem(resetSyncItem)

    menu.addItem(.separator())

    let settingsItem = NSMenuItem(title: "打开歌词设置…", action: #selector(onOpenSettings), keyEquivalent: "")
    settingsItem.target = self
    menu.addItem(settingsItem)

    let browserItem = NSMenuItem(title: "在浏览器中打开网页版", action: #selector(onOpenBrowser), keyEquivalent: "")
    browserItem.target = self
    menu.addItem(browserItem)

    menu.addItem(.separator())

    let quitItem = NSMenuItem(title: "退出悬浮歌词", action: #selector(onQuit), keyEquivalent: "q")
    quitItem.target = self
    menu.addItem(quitItem)

    statusItem.menu = menu
  }

  private func switchStyle(_ next: StyleMode) {
    let wasInSettings = (preSettingsFrame != nil)
    if !wasInSettings { saveFrame() }
    preSettingsFrame = nil
    styleMode = next
    defaults.set(next.rawValue, forKey: styleKey)
    if !panel.isVisible { panel.orderFrontRegardless() }
    let targetRect = savedOrDefaultRect(for: next)
    var applyRect = targetRect
    if wasInSettings && (targetRect.width < 480 || targetRect.height < 430) {
      preSettingsFrame = targetRect
      let screen = panel.screen?.visibleFrame ?? NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
      let nw = max(targetRect.width, min(480, screen.width - 24))
      let nh = max(targetRect.height, min(430, screen.height - 24))
      let nx = min(max(targetRect.midX - nw / 2, screen.minX + 12), screen.maxX - nw - 12)
      let ny = min(max(targetRect.midY - nh / 2, screen.minY + 12), screen.maxY - nh - 12)
      applyRect = NSRect(x: nx, y: ny, width: nw, height: nh)
    }
    suppressSaveFrame = true
    panel.setFrame(applyRect, display: true, animate: true)
    suppressSaveFrame = false
    webView.evaluateJavaScript("if(window.setViewMode)setViewMode('\(next.rawValue)', true);", completionHandler: { [weak self] _, err in
      if err != nil { self?.loadCurrentPage() }
    })
    rebuildMenu()
  }

  @objc private func onSelectFloat() { switchStyle(.float) }
  @objc private func onSelectPip() { switchStyle(.pip) }
  @objc private func onSelectAlbum() { switchStyle(.album) }

  @objc private func onToggleVisible() {
    if panel.isVisible { panel.orderOut(nil) } else { panel.orderFrontRegardless() }
    rebuildMenu()
  }

  @objc private func onToggleLock() { setLocked(!isLocked) }

  private func setLocked(_ locked: Bool) {
    isLocked = locked
    panel.ignoresMouseEvents = locked
    panel.contentView?.layer?.borderColor = NSColor(calibratedWhite: 1.0, alpha: locked ? 0.04 : 0.16).cgColor
    let js = "document.body.classList.toggle('locked', \(locked));"
      + (locked ? "if(window.showToast)showToast('已锁定穿透 · 点右上角菜单栏 ♪ 解锁');" : "if(window.showToast)showToast('已解锁窗口');")
    webView.evaluateJavaScript(js, completionHandler: nil)
    rebuildMenu()
  }

  @objc private func onToggleTransparent() {
    isTransparent.toggle()
    defaults.set(isTransparent, forKey: transKey)
    webView.evaluateJavaScript("document.body.classList.toggle('transparent', \(isTransparent));", completionHandler: nil)
    rebuildMenu()
  }

  @objc private func onSyncLater() { webView.evaluateJavaScript("if(window.bumpOffset)bumpOffset(-0.1);", completionHandler: nil) }
  @objc private func onSyncEarlier() { webView.evaluateJavaScript("if(window.bumpOffset)bumpOffset(0.1);", completionHandler: nil) }
  @objc private func onSyncReset() { webView.evaluateJavaScript("if(window.bumpOffset)bumpOffset(null);", completionHandler: nil) }

  @objc private func onOpenSettings() {
    if isLocked { setLocked(false) }
    if !panel.isVisible { panel.orderFrontRegardless() }
    expandForSettingsIfNeeded()
    webView.evaluateJavaScript("if(window.openSettings)openSettings(true);", completionHandler: nil)
    rebuildMenu()
  }

  @objc private func onOpenBrowser() {
    if let u = URL(string: baseURL) { NSWorkspace.shared.open(u) }
  }

  @objc private func onQuit() { NSApp.terminate(nil) }

  func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
    guard let cmd = message.body as? String else { return }
    switch cmd {
    case "drag":
      if !isLocked, let ev = NSApp.currentEvent { panel.performDrag(with: ev) }
    case "lock":
      setLocked(true)
    case "transparent":
      onToggleTransparent()
    case "mode:float":
      switchStyle(.float)
    case "mode:pip", "mode:lyrics":
      switchStyle(.pip)
    case "mode:album":
      switchStyle(.album)
    case "mode":
      switchStyle(styleMode == .float ? .pip : (styleMode == .pip ? .album : .float))
    case "settings":
      onOpenSettings()
    case "expandSettings":
      expandForSettingsIfNeeded()
    case "settingsClosed":
      restoreAfterSettingsIfNeeded()
    case "hide":
      onToggleVisible()
    case "quit":
      onQuit()
    default:
      break
    }
  }
}

let args = CommandLine.arguments
let sub = args.count > 1 ? args[1] : "watch"

if sub == "watch" {
  runWatcher()
} else if sub == "gui" {
  let url = args.count > 2 ? args[2] : "http://127.0.0.1:8777"
  let watchParent = args.contains("--watch-stdin")
  let app = NSApplication.shared
  app.setActivationPolicy(.accessory)
  let delegate = CompanionApp(baseURL: url, watchParent: watchParent)
  app.delegate = delegate
  app.run()
} else {
  fputs("用法: am-companion [watch | gui <url> [--watch-stdin]]\n", stderr)
  exit(1)
}

// ControleRemoto.swift
// App de barra de menu: o botão do controle bluetooth (Volume +) passa o slide
// (PowerPoint/Keynote) ou troca a cena do OBS. Volume − volta.
// ⌃⌥⌘M alterna entre os modos.

import Cocoa
import CryptoKit
import ApplicationServices

let APP_VERSION = "1.1"

enum Direction { case next, previous }

let defaults = UserDefaults.standard
var appDelegate: AppDelegate?
var tapRef: CFMachPort?

var mode: String = defaults.string(forKey: "mode") ?? "ppt" {
    didSet {
        defaults.set(mode, forKey: "mode")
        DispatchQueue.main.async { appDelegate?.refreshMenu() }
    }
}

// MARK: - Slides

func pressKey(_ code: CGKeyCode) {
    let src = CGEventSource(stateID: .hidSystemState)
    CGEvent(keyboardEventSource: src, virtualKey: code, keyDown: true)?.post(tap: .cghidEventTap)
    CGEvent(keyboardEventSource: src, virtualKey: code, keyDown: false)?.post(tap: .cghidEventTap)
}

func slide(_ d: Direction) {
    pressKey(d == .next ? 124 : 123) // seta direita / esquerda
}

// MARK: - OBS (obs-websocket v5)

final class OBS {
    var task: URLSessionWebSocketTask?
    var ready = false
    var pending: Direction?

    var url: String { defaults.string(forKey: "obsURL") ?? "ws://127.0.0.1:4455" }
    var password: String { defaults.string(forKey: "obsPassword") ?? "" }

    func setReady(_ v: Bool) {
        ready = v
        appDelegate?.refreshMenu()
    }

    func connect() {
        ready = false
        guard let u = URL(string: url) else { return }
        let t = URLSession.shared.webSocketTask(with: u)
        task = t
        t.resume()
        receive(t)
    }

    func reconnect() {
        let old = task
        task = nil
        old?.cancel()
        setReady(false)
        connect()
    }

    func retry() {
        setReady(false)
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in self?.connect() }
    }

    func receive(_ t: URLSessionWebSocketTask) {
        t.receive { [weak self] result in
            guard let self = self, t === self.task else { return }
            switch result {
            case .failure:
                DispatchQueue.main.async { self.retry() }
            case .success(let msg):
                if case .string(let text) = msg {
                    DispatchQueue.main.async { self.handle(text) }
                }
                self.receive(t)
            }
        }
    }

    func send(_ obj: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: obj),
              let s = String(data: data, encoding: .utf8) else { return }
        task?.send(.string(s)) { _ in }
    }

    func sha(_ s: String) -> Data { Data(SHA256.hash(data: Data(s.utf8))) }

    func handle(_ text: String) {
        guard let d = text.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
              let op = json["op"] as? Int,
              let data = json["d"] as? [String: Any] else { return }

        switch op {
        case 0: // Hello
            var identify: [String: Any] = ["rpcVersion": 1]
            if let auth = data["authentication"] as? [String: Any],
               let challenge = auth["challenge"] as? String,
               let salt = auth["salt"] as? String {
                let secret = sha(password + salt).base64EncodedString()
                identify["authentication"] = sha(secret + challenge).base64EncodedString()
            }
            send(["op": 1, "d": identify])
        case 2: // Identified
            setReady(true)
        case 7: // RequestResponse
            if data["requestType"] as? String == "GetSceneList",
               let resp = data["responseData"] as? [String: Any],
               let current = resp["currentProgramSceneName"] as? String,
               let scenes = resp["scenes"] as? [[String: Any]],
               let dir = pending {
                pending = nil
                // OBS devolve as cenas na ordem invertida
                let names = Array(scenes.compactMap { $0["sceneName"] as? String }.reversed())
                guard let i = names.firstIndex(of: current) else { return }
                let j = dir == .next ? min(i + 1, names.count - 1) : max(i - 1, 0)
                if j != i {
                    send(["op": 6, "d": ["requestType": "SetCurrentProgramScene",
                                         "requestId": "set",
                                         "requestData": ["sceneName": names[j]]]])
                }
            }
        default: break
        }
    }

    func scene(_ d: Direction) {
        guard ready else { NSSound.beep(); return }
        pending = d
        send(["op": 6, "d": ["requestType": "GetSceneList", "requestId": "list"]])
    }
}

let obs = OBS()

func act(_ d: Direction) {
    if mode == "obs" { obs.scene(d) } else { slide(d) }
}

// MARK: - Captura das teclas de volume

let tapCallback: CGEventTapCallBack = { _, type, event, _ in
    if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
        if let t = tapRef { CGEvent.tapEnable(tap: t, enable: true) }
        return Unmanaged.passUnretained(event)
    }

    // Atalho ⌃⌥⌘M: alterna o modo
    if type == .keyDown {
        let code = event.getIntegerValueField(.keyboardEventKeycode)
        let f = event.flags
        if code == 46 && f.contains(.maskControl) && f.contains(.maskAlternate) && f.contains(.maskCommand) {
            mode = (mode == "ppt") ? "obs" : "ppt"
            NSSound.beep()
            return nil
        }
        return Unmanaged.passUnretained(event)
    }

    // Teclas de mídia (system defined, subtype 8)
    if type.rawValue == 14, let ns = NSEvent(cgEvent: event), ns.subtype.rawValue == 8 {
        let data1 = ns.data1
        let keyCode = (data1 & 0xFFFF0000) >> 16
        let flags = data1 & 0x0000FFFF
        let isDown = ((flags & 0xFF00) >> 8) == 0xA
        let isRepeat = (flags & 0x1) == 1

        if keyCode == 0 || keyCode == 1 { // volume + / volume −
            if isDown && !isRepeat {
                act(keyCode == 0 ? .next : .previous)
            }
            return nil // não deixa mudar o volume do Mac
        }
    }
    return Unmanaged.passUnretained(event)
}

// MARK: - App de barra de menu

final class AppDelegate: NSObject, NSApplicationDelegate {
    var statusItem: NSStatusItem!
    var pptItem = NSMenuItem()
    var obsItem = NSMenuItem()
    var tapItem = NSMenuItem()
    var obsStatusItem = NSMenuItem()
    var retryTimer: Timer?

    func applicationDidFinishLaunching(_ notification: Notification) {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem.button?.image = NSImage(systemSymbolName: "dot.radiowaves.left.and.right",
                                           accessibilityDescription: "Controle Remoto")

        let menu = NSMenu()
        pptItem = NSMenuItem(title: "Modo: PowerPoint / Keynote (slides)", action: #selector(setPPT), keyEquivalent: "")
        obsItem = NSMenuItem(title: "Modo: OBS (trocar cenas)", action: #selector(setOBS), keyEquivalent: "")
        tapItem = NSMenuItem(title: "", action: #selector(openPrivacy), keyEquivalent: "")
        obsStatusItem = NSMenuItem(title: "", action: nil, keyEquivalent: "")
        for i in [pptItem, obsItem] { i.target = self; menu.addItem(i) }
        menu.addItem(.separator())
        tapItem.target = self
        menu.addItem(tapItem)
        menu.addItem(obsStatusItem)
        let pw = NSMenuItem(title: "Senha do OBS…", action: #selector(askPassword), keyEquivalent: "")
        pw.target = self
        menu.addItem(pw)
        menu.addItem(.separator())
        let hint = NSMenuItem(title: "Atalho para trocar de modo: ⌃⌥⌘M", action: nil, keyEquivalent: "")
        menu.addItem(hint)
        let ver = NSMenuItem(title: "Controle Remoto — versão \(APP_VERSION)", action: nil, keyEquivalent: "")
        menu.addItem(ver)
        let quit = NSMenuItem(title: "Sair", action: #selector(quitApp), keyEquivalent: "q")
        quit.target = self
        menu.addItem(quit)
        statusItem.menu = menu

        refreshMenu()
        obs.connect()

        // Pede as permissões e tenta ligar a captura (repete até conseguir)
        let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(opts)
        _ = CGRequestListenEventAccess()
        if !startTap() {
            retryTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] t in
                if self?.startTap() == true { t.invalidate() }
            }
        }
    }

    @discardableResult
    func startTap() -> Bool {
        if tapRef != nil { return true }
        let mask: CGEventMask = (1 << 14) | (1 << CGEventType.keyDown.rawValue)
        guard let tap = CGEvent.tapCreate(tap: .cgSessionEventTap,
                                          place: .headInsertEventTap,
                                          options: .defaultTap,
                                          eventsOfInterest: mask,
                                          callback: tapCallback,
                                          userInfo: nil) else {
            refreshMenu()
            return false
        }
        tapRef = tap
        let src = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), src, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        refreshMenu()
        return true
    }

    func refreshMenu() {
        pptItem.state = (mode == "ppt") ? .on : .off
        obsItem.state = (mode == "obs") ? .on : .off
        statusItem.button?.title = (mode == "ppt") ? " PPT" : " OBS"
        if tapRef != nil {
            tapItem.title = "Controle: ativo ✓"
            tapItem.action = nil
        } else {
            tapItem.title = "Sem permissão — clique para abrir os Ajustes"
            tapItem.action = #selector(openPrivacy)
        }
        obsStatusItem.title = obs.ready ? "OBS: conectado ✓" : "OBS: não conectado"
    }

    @objc func setPPT() { mode = "ppt" }
    @objc func setOBS() { mode = "obs" }

    @objc func openPrivacy() {
        if let u = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(u)
        }
    }

    @objc func askPassword() {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = "Senha do OBS (WebSocket)"
        alert.informativeText = "Deixe vazio se o OBS não usa senha."
        let field = NSSecureTextField(frame: NSRect(x: 0, y: 0, width: 240, height: 24))
        field.stringValue = defaults.string(forKey: "obsPassword") ?? ""
        alert.accessoryView = field
        alert.addButton(withTitle: "Salvar")
        alert.addButton(withTitle: "Cancelar")
        if alert.runModal() == .alertFirstButtonReturn {
            defaults.set(field.stringValue, forKey: "obsPassword")
            obs.reconnect()
        }
    }

    @objc func quitApp() { NSApp.terminate(nil) }
}

// MARK: - Início

let app = NSApplication.shared
let delegate = AppDelegate()
appDelegate = delegate
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()

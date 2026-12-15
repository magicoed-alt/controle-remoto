// ControleRemoto.swift
// App de barra de menu: o botão do controle bluetooth (Volume +) passa o slide
// (PowerPoint/Keynote) ou troca a cena do OBS. Volume − volta.
// ⌃⌥⌘M alterna entre os modos.

import Cocoa
import CryptoKit
import ApplicationServices
import IOKit.hid

let APP_VERSION = "1.5"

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

// Tecla que o controle manda para o PowerPoint/Keynote (escolhida no menu)
// (nome no menu, tecla para avançar, tecla para voltar)
let teclasSlide: [(id: String, nome: String, avancar: CGKeyCode, voltar: CGKeyCode)] = [
    ("seta",  "Seta → / ←",            124, 123),
    ("espaco","Barra de espaço",        49, 123),
    ("enter", "Enter (Return)",         36, 123),
    ("page",  "Page Down / Page Up",   121, 116),
]
var teclaSlide: String = defaults.string(forKey: "teclaSlide") ?? "seta"

func pressKey(_ code: CGKeyCode) {
    let src = CGEventSource(stateID: .hidSystemState)
    // Setas e Page Up/Down de um teclado real vêm marcadas como "teclado numérico + função".
    // Sem essas marcas, alguns programas (ex.: PowerPoint) tratam a tecla de outro jeito.
    var flags: CGEventFlags = []
    if (123...126).contains(code) { flags = [.maskNumericPad, .maskSecondaryFn] }
    if code == 116 || code == 121 { flags = [.maskSecondaryFn] }
    let down = CGEvent(keyboardEventSource: src, virtualKey: code, keyDown: true)
    down?.flags = flags
    down?.post(tap: .cghidEventTap)
    // Segura a tecla por um instante, como um dedo de verdade
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.06) {
        let up = CGEvent(keyboardEventSource: src, virtualKey: code, keyDown: false)
        up?.flags = flags
        up?.post(tap: .cghidEventTap)
    }
}

func slide(_ d: Direction) {
    let t = teclasSlide.first { $0.id == teclaSlide } ?? teclasSlide[0]
    pressKey(d == .next ? t.avancar : t.voltar)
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

// MARK: - Identificar o controle pelo hardware (IOHID)
// O teclado do Mac e o controle mandam a mesma tecla de volume. Para separar os dois,
// o app escuta os dispositivos USB/Bluetooth: quando o volume vem do CONTROLE, ele age;
// quando vem do teclado, o volume do Mac funciona normalmente.

let MARCA_REPOST: Int64 = 0xED42
var pausado = defaults.bool(forKey: "pausado")
var aprendendo = false
var ultimoToqueControle: TimeInterval = 0
var nomeControle: String = defaults.string(forKey: "remoteName") ?? ""
var idControle: String = defaults.string(forKey: "remoteID") ?? ""
var hidManager: IOHIDManager?

func propString(_ d: IOHIDDevice, _ k: String) -> String {
    (IOHIDDeviceGetProperty(d, k as CFString) as? String) ?? ""
}
func propInt(_ d: IOHIDDevice, _ k: String) -> Int {
    (IOHIDDeviceGetProperty(d, k as CFString) as? Int) ?? 0
}
func idDe(_ d: IOHIDDevice) -> String {
    "\(propInt(d, kIOHIDVendorIDKey)):\(propInt(d, kIOHIDProductIDKey)):\(propString(d, kIOHIDProductKey))"
}

// Sem controle escolhido: aceita o primeiro dispositivo Bluetooth que não seja teclado
func pareceControle(_ d: IOHIDDevice) -> Bool {
    let nome = propString(d, kIOHIDProductKey).lowercased()
    let transp = propString(d, kIOHIDTransportKey).lowercased()
    if propInt(d, kIOHIDBuiltInKey) == 1 { return false }
    for palavra in ["keyboard", "teclado", "magic", "internal", "apple"] where nome.contains(palavra) { return false }
    return transp.contains("bluetooth")
}

let hidCallback: IOHIDValueCallback = { _, _, _, value in
    let el = IOHIDValueGetElement(value)
    guard IOHIDElementGetUsagePage(el) == 0x0C else { return }        // página de mídia
    let usage = IOHIDElementGetUsage(el)
    guard usage == 0xE9 || usage == 0xEA else { return }               // volume + / −
    guard IOHIDValueGetIntegerValue(value) == 1 else { return }        // só ao apertar
    let dev = IOHIDElementGetDevice(el)
    let id = idDe(dev)

    if aprendendo || idControle.isEmpty {
        if aprendendo || pareceControle(dev) {
            aprendendo = false
            idControle = id
            nomeControle = propString(dev, kIOHIDProductKey)
            defaults.set(idControle, forKey: "remoteID")
            defaults.set(nomeControle, forKey: "remoteName")
            NSSound(named: "Glass")?.play()
            appDelegate?.refreshMenu()
        }
    }
    guard id == idControle, !pausado else { return }
    ultimoToqueControle = ProcessInfo.processInfo.systemUptime
    act(usage == 0xE9 ? .next : .previous)
}

func iniciarHID() {
    let m = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
    let filtros: [[String: Int]] = [
        [kIOHIDDeviceUsagePageKey: 0x0C, kIOHIDDeviceUsageKey: 0x01],   // controles de mídia
        [kIOHIDDeviceUsagePageKey: 0x01, kIOHIDDeviceUsageKey: 0x06],   // teclados
    ]
    IOHIDManagerSetDeviceMatchingMultiple(m, filtros as CFArray)
    IOHIDManagerRegisterInputValueCallback(m, hidCallback, nil)
    IOHIDManagerScheduleWithRunLoop(m, CFRunLoopGetMain(), CFRunLoopMode.defaultMode.rawValue)
    IOHIDManagerOpen(m, IOOptionBits(kIOHIDOptionsTypeNone))
    hidManager = m
}

// Teclas de volume seguradas por um instante, até saber se vieram do controle
var retidas: [(data1: Int, t: TimeInterval)] = []

func repostar(_ data1: Int) {
    guard let ns = NSEvent.otherEvent(with: .systemDefined, location: .zero,
                                      modifierFlags: NSEvent.ModifierFlags(rawValue: 0xA00),
                                      timestamp: 0, windowNumber: 0, context: nil,
                                      subtype: 8, data1: data1, data2: -1),
          let cg = ns.cgEvent else { return }
    cg.setIntegerValueField(.eventSourceUserData, value: MARCA_REPOST)
    cg.post(tap: .cghidEventTap)
}

func decidirRetidas() {
    let agora = ProcessInfo.processInfo.systemUptime
    var resto: [(data1: Int, t: TimeInterval)] = []
    for r in retidas {
        if agora - r.t < 0.08 { resto.append(r); continue }
        // Veio do controle? Então descarta (o controle já agiu). Senão, devolve ao Mac.
        if abs(ultimoToqueControle - r.t) > 0.4 { repostar(r.data1) }
    }
    retidas = resto
    if !retidas.isEmpty {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.03) { decidirRetidas() }
    }
}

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

    // Teclas de volume
    if type.rawValue == 14, let ns = NSEvent(cgEvent: event), ns.subtype.rawValue == 8 {
        if event.getIntegerValueField(.eventSourceUserData) == MARCA_REPOST {
            return Unmanaged.passUnretained(event)      // é uma tecla do teclado que devolvemos
        }
        let keyCode = (ns.data1 & 0xFFFF0000) >> 16
        if (keyCode == 0 || keyCode == 1) && !pausado {
            let agora = ProcessInfo.processInfo.systemUptime
            if agora - ultimoToqueControle < 0.4 { return nil }   // já sabemos que é o controle
            let vazia = retidas.isEmpty
            retidas.append((ns.data1, agora))
            if vazia { DispatchQueue.main.asyncAfter(deadline: .now() + 0.09) { decidirRetidas() } }
            return nil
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
    var remoteItem = NSMenuItem()
    var pauseItem = NSMenuItem()
    var teclaItens: [NSMenuItem] = []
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
        let teclaMenu = NSMenu()
        for (n, t) in teclasSlide.enumerated() {
            let it = NSMenuItem(title: t.nome, action: #selector(escolherTecla(_:)), keyEquivalent: "")
            it.target = self
            it.tag = n
            teclaMenu.addItem(it)
            teclaItens.append(it)
        }
        let teclaRaiz = NSMenuItem(title: "Tecla que passa o slide", action: nil, keyEquivalent: "")
        teclaRaiz.submenu = teclaMenu
        menu.addItem(teclaRaiz)
        menu.addItem(.separator())
        tapItem.target = self
        menu.addItem(tapItem)
        remoteItem = NSMenuItem(title: "", action: #selector(learnRemote), keyEquivalent: "")
        remoteItem.target = self
        menu.addItem(remoteItem)
        pauseItem = NSMenuItem(title: "Pausar controle", action: #selector(togglePause), keyEquivalent: "")
        pauseItem.target = self
        menu.addItem(pauseItem)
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
        iniciarHID()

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
        if aprendendo {
            remoteItem.title = "Aperte agora o botão do controle…"
        } else if idControle.isEmpty {
            remoteItem.title = "Controle: aperte o botão dele uma vez para reconhecer"
        } else {
            let n = nomeControle.isEmpty ? "reconhecido" : nomeControle
            remoteItem.title = "Controle: \(n) ✓  (clique para trocar)"
        }
        pauseItem.state = pausado ? .on : .off
        for it in teclaItens { it.state = (teclasSlide[it.tag].id == teclaSlide) ? .on : .off }
        if pausado { statusItem.button?.title = " pausado" }
    }

    @objc func escolherTecla(_ sender: NSMenuItem) {
        teclaSlide = teclasSlide[sender.tag].id
        defaults.set(teclaSlide, forKey: "teclaSlide")
        refreshMenu()
    }

    @objc func learnRemote() {
        aprendendo = true
        refreshMenu()
    }

    @objc func togglePause() {
        pausado.toggle()
        defaults.set(pausado, forKey: "pausado")
        retidas.forEach { repostar($0.data1) }
        retidas = []
        refreshMenu()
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

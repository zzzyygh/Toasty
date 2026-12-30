import AppKit
import IOKit
import IOKit.ps
import Darwin

// MARK: - 可调常量
let kVersion = "1.2"
let kDefaultTargetTemp: Double = 21.0 // 默认目标电池温度（°C），菜单里可调
let kMinTargetTemp: Double = 16.0
let kMaxTargetTemp: Double = 28.0
func clampTarget(_ v: Double) -> Double { max(kMinTargetTemp, min(kMaxTargetTemp, v)) }
let kDeadband: Double = 0.5           // 目标附近 ±0.5°C 内不调整占空比
let kMaxDuty: Int = 50                // 整机 CPU 占空比上限（%）
let kStartDuty: Int = 15              // 开始加热时的占空比（%）
let kStepDuty: Int = 5                // 每次控制步进（%）
let kHighTempCutoff: Double = 32.0    // 安全上限，达到立即停
let kUnknownTempDuty: Int = 20        // 读不到温度时的保守占空比（%）
let kTickSeconds: Double = 2.0
let kControlEveryTicks: Int = 8       // 每 8 tick（16 秒）调一次占空比
let kLogMaxBytes = 256 * 1024

func fmtTemp(_ t: Double?) -> String { t.map { String(format: "%.1f", $0) } ?? "--" }

// MARK: - 日志：只在状态变化时写；启动时超 256KB 就清零
final class Log {
    static let shared = Log()
    let path: String
    var echoToStdout = false
    private var handle: FileHandle?
    private var openFailed = false
    private let ts: DateFormatter = {
        let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd HH:mm:ss"; return f
    }()

    init() {
        let env = ProcessInfo.processInfo.environment["TOASTY_LOG"] ?? ""
        path = env.isEmpty ? (NSHomeDirectory() + "/Library/Logs/Toasty/toasty.log") : env
    }

    func open() {
        let url = URL(fileURLWithPath: path)
        let fm = FileManager.default
        try? fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let attrs = try? fm.attributesOfItem(atPath: path),
           let size = (attrs[.size] as? NSNumber)?.intValue, size > kLogMaxBytes {
            fm.createFile(atPath: path, contents: nil)
        } else if !fm.fileExists(atPath: path) {
            fm.createFile(atPath: path, contents: nil)
        }
        do {
            let h = try FileHandle(forWritingTo: url)
            try h.seekToEnd()
            handle = h
        } catch {
            openFailed = true
            if echoToStdout { print("[日志] 无法写入 \(path): \(error.localizedDescription)") }
        }
    }

    func write(_ tag: String, _ msg: String) {
        let line = "\(ts.string(from: Date())) [\(tag)] \(msg)\n"
        if echoToStdout { print(line, terminator: "") }
        guard let h = handle else { return }
        try? h.write(contentsOf: Data(line.utf8))
    }
}

// MARK: - SMC（AppleSMC 用户客户端读电池温度键 TB0T）
final class SMCReader {
    private var conn: io_connect_t = 0
    private let lock = NSLock()

    init?() {
        conn = 0
        let dev = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSMC"))
        guard dev != 0 else { return nil }
        defer { IOObjectRelease(dev) }
        let kr = IOServiceOpen(dev, mach_task_self_, 0, &conn)
        guard kr == KERN_SUCCESS, conn != 0 else { return nil }
    }
    deinit { if conn != 0 { IOServiceClose(conn) } }

    private func call(_ input: [UInt8]) -> [UInt8]? {
        var out = [UInt8](repeating: 0, count: 80)
        var outSize = 80
        let kr = input.withUnsafeBytes { inPtr -> kern_return_t in
            out.withUnsafeMutableBytes { outPtr in
                IOConnectCallStructMethod(conn, 2, inPtr.baseAddress, 80, outPtr.baseAddress, &outSize)
            }
        }
        return kr == KERN_SUCCESS ? out : nil
    }

    private func readKey(_ key: String) -> (type: String, size: Int, value: Float)? {
        let kb = Array(key.utf8)
        guard kb.count == 4 else { return nil }
        var req = [UInt8](repeating: 0, count: 80)
        req[0] = kb[3]; req[1] = kb[2]; req[2] = kb[1]; req[3] = kb[0] // FourCC 反转写入小端 UInt32
        req[42] = 9 // READ_KEYINFO
        guard let info = call(req), info[40] == 0 else { return nil }
        let size = Int(UInt32(info[28]) | UInt32(info[29]) << 8 | UInt32(info[30]) << 16 | UInt32(info[31]) << 24)
        let dt = UInt32(info[32]) | UInt32(info[33]) << 8 | UInt32(info[34]) << 16 | UInt32(info[35]) << 24
        let typeBytes: [UInt8] = [UInt8((dt >> 24) & 0xff), UInt8((dt >> 16) & 0xff), UInt8((dt >> 8) & 0xff), UInt8(dt & 0xff)]
        let type = String(bytes: typeBytes, encoding: .ascii) ?? "????"
        var req2 = [UInt8](repeating: 0, count: 80)
        req2[0] = kb[3]; req2[1] = kb[2]; req2[2] = kb[1]; req2[3] = kb[0]
        for i in 28..<40 { req2[i] = info[i] }
        req2[42] = 5 // READ_BYTES
        guard let out = call(req2), out[40] == 0, size >= 4 else { return nil }
        let raw = UInt32(out[48]) | UInt32(out[49]) << 8 | UInt32(out[50]) << 16 | UInt32(out[51]) << 24
        return (type, size, Float(bitPattern: raw))
    }

    /// 依次尝试 TB0T / TB2T / TB1T，返回第一个合理的 °C 读数
    func batteryTemp() -> Double? {
        lock.lock(); defer { lock.unlock() }
        for key in ["TB0T", "TB2T", "TB1T"] {
            guard let r = readKey(key), r.type == "flt ", r.size == 4 else { continue }
            let t = Double(r.value)
            if t.isFinite && t > -20 && t < 90 { return t }
        }
        return nil
    }
}

// MARK: - 电源
func readPower() -> (onAC: Bool, raw: String) {
    guard let unmanaged = IOPSGetProvidingPowerSourceType(nil) else { return (false, "unknown") }
    let raw = unmanaged.takeUnretainedValue() as String
    return (raw == "AC Power", raw)
}

// MARK: - 控温决策（纯函数，selftest 覆盖）
enum HeatState: String {
    case heating = "加热中"
    case idle = "待机"
    case pausedManual = "已暂停（手动）"
    case pausedBattery = "已暂停（电池供电）"
    case highTemp = "高温保护"
    case unknown = "加热中（无温度读数）"
    var blocking: Bool { self == .pausedManual || self == .pausedBattery || self == .highTemp }
}

struct StepResult: Equatable {
    let duty: Int
    let state: HeatState
    let note: String
}

func stepController(temp: Double?, duty: Int, onAC: Bool, allowBattery: Bool, paused: Bool, target: Double = kDefaultTargetTemp) -> StepResult {
    if paused { return StepResult(duty: 0, state: .pausedManual, note: "手动暂停") }
    if !onAC && !allowBattery { return StepResult(duty: 0, state: .pausedBattery, note: "电池供电，默认不加热") }
    guard let t = temp else {
        return StepResult(duty: kUnknownTempDuty, state: .unknown, note: "温度不可读，保守占空比 \(kUnknownTempDuty)%")
    }
    if t >= kHighTempCutoff {
        return StepResult(duty: 0, state: .highTemp, note: "\(fmtTemp(t))°C ≥ 安全上限 \(fmtTemp(kHighTempCutoff))°C")
    }
    let err = target - t
    if err > kDeadband {
        let nd = duty <= 0 ? kStartDuty : min(kMaxDuty, duty + kStepDuty)
        return StepResult(duty: nd, state: .heating, note: "偏冷 \(String(format: "%.1f", err))°C → 占空比 \(duty)%→\(nd)%")
    }
    if err < -kDeadband {
        let nd = max(0, duty - kStepDuty)
        return StepResult(duty: nd, state: nd > 0 ? .heating : .idle, note: "偏热 \(String(format: "%.1f", -err))°C → 占空比 \(duty)%→\(nd)%")
    }
    return StepResult(duty: duty, state: duty > 0 ? .heating : .idle, note: "在目标附近，保持占空比 \(duty)%")
}

// MARK: - 加热线程（低优先级，占空比 = 整机 CPU 百分比；N 线程每核跑 duty%）
final class Burner {
    let threadCount: Int
    private var threads: [Thread] = []
    private var sink: UnsafeMutablePointer<UInt64>?
    private var stopFlag = false
    private var _duty = 0
    private let lock = NSLock()
    private var alive = 0
    private let log = Log.shared

    var duty: Int { _duty }
    var isRunning: Bool { lock.lock(); defer { lock.unlock() }; return alive > 0 }

    init(threadCount: Int = ProcessInfo.processInfo.activeProcessorCount) {
        self.threadCount = max(1, threadCount)
    }

    func setDuty(_ d: Int) {
        _duty = max(0, min(100, d))
    }

    func start() {
        guard threads.isEmpty else { return }
        stopFlag = false
        let p = UnsafeMutablePointer<UInt64>.allocate(capacity: threadCount)
        p.initialize(repeating: 0, count: threadCount)
        sink = p
        lock.lock(); alive = threadCount; lock.unlock()
        for i in 0..<threadCount {
            let t = Thread { self.worker(i) }
            t.qualityOfService = .utility
            t.stackSize = 64 * 1024
            t.name = "toasty-burn-\(i)"
            threads.append(t)
            t.start()
        }
        log.write("线程", "启动 \(threadCount) 个后台 QoS 加热线程 (stack=64KB)")
    }

    func stop() {
        stopFlag = true
        setDuty(0)
        let deadline = Date().addingTimeInterval(2.0)
        while Date() < deadline {
            lock.lock(); let n = alive; lock.unlock()
            if n <= 0 { break }
            usleep(20_000)
        }
        lock.lock(); let n = alive; lock.unlock()
        if n <= 0, let p = sink {
            p.deinitialize(count: threadCount)
            p.deallocate()
            sink = nil
            threads.removeAll()
            log.write("线程", "全部加热线程已退出并回收")
        } else {
            log.write("线程", "警告：仍有 \(n) 个加热线程未退出（将随进程结束）")
        }
    }

    private func worker(_ id: Int) {
        defer { lock.lock(); alive -= 1; lock.unlock() }
        let periodNs: UInt64 = 100_000_000
        var x: UInt64 = 0x9E3779B97F4A7C15 &+ UInt64(id) &* 0xBF58476D1CE4E5B9
        while !stopFlag {
            let d = _duty
            if d <= 0 { usleep(50_000); continue }
            let burnNs = periodNs &* UInt64(d) / 100
            let start = DispatchTime.now().uptimeNanoseconds
            var checks = 0
            while true {
                for _ in 0..<400 { x ^= x << 13; x ^= x >> 7; x ^= x << 17 }
                checks &+= 1
                if DispatchTime.now().uptimeNanoseconds &- start >= burnNs { break }
            }
            if let s = sink { s[id] = x &+ UInt64(checks) }
            let elapsed = DispatchTime.now().uptimeNanoseconds &- start
            if elapsed < periodNs { usleep(UInt32((periodNs - elapsed) / 1000)) }
        }
    }
}

// MARK: - 菜单栏 App
final class AppDelegate: NSObject, NSApplicationDelegate {
    let log = Log.shared
    let burner = Burner()
    private var smc: SMCReader?
    private var statusItem: NSStatusItem!
    private var infoTemp: NSMenuItem!
    private var infoState: NSMenuItem!
    private var infoPower: NSMenuItem!
    private var toggleBatteryItem: NSMenuItem!
    private var togglePauseItem: NSMenuItem!
    private var timer: Timer?
    private var activityToken: NSObjectProtocol?
    private var tickCount = 0
    private var nextControlTick = 0
    private var duty = 0
    private var state: HeatState = .idle
    private var lastTemp: Double?
    private var lastPower: (onAC: Bool, raw: String) = (false, "unknown")
    private var lastLoggedDuty = -1
    private var lastLogNote = ""
    private var lastState: HeatState?
    private var lastSensorErrLog = Date.distantPast
    private var lastHeartbeatTick = 0
    private var pendingSensorErrors = 0
    private var loggedFirstTick = false
    var autoQuitAfter: Double?

    private var tempMenuItem: NSMenuItem!
    private var tempItems: [NSMenuItem] = []
    private var targetTemp: Double {
        get {
            let v = UserDefaults.standard.double(forKey: "targetTemp")
            return v == 0 ? kDefaultTargetTemp : clampTarget(v)
        }
        set { UserDefaults.standard.set(clampTarget(newValue), forKey: "targetTemp") }
    }

    private var allowOnBattery: Bool {
        get { UserDefaults.standard.bool(forKey: "allowOnBattery") }
        set { UserDefaults.standard.set(newValue, forKey: "allowOnBattery") }
    }
    private var paused: Bool {
        get { UserDefaults.standard.bool(forKey: "paused") }
        set { UserDefaults.standard.set(newValue, forKey: "paused") }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        log.open()
        log.write("启动", "Toasty v\(kVersion) 线程=\(burner.threadCount) 目标=\(fmtTemp(targetTemp))°C 安全上限=\(fmtTemp(kHighTempCutoff))°C 占空比上限=\(kMaxDuty)% 允许电池供电=\(allowOnBattery) 手动暂停=\(paused) 日志限制=\(kLogMaxBytes/1024)KB 日志=\(log.path)")
        activityToken = ProcessInfo.processInfo.beginActivity(options: [.userInitiatedAllowingIdleSystemSleep, .suddenTerminationDisabled, .automaticTerminationDisabled], reason: "Toasty 电池保温控制循环")
        smc = SMCReader()
        if smc == nil { log.write("传感器", "警告：无法打开 AppleSMC，电池温度将不可读") }

        setupStatusItem()
        updateUI()
        burner.start()
        log.write("界面", "菜单栏项就绪（LSUIElement 后台运行，无 Dock 图标）")

        let t = Timer(timeInterval: kTickSeconds, repeats: true) { [weak self] _ in self?.tick() }
        RunLoop.main.add(t, forMode: .common)
        timer = t
        tick()

        if let s = autoQuitAfter, s > 0 {
            log.write("测试", "--autoquit \(s)s 后自动退出")
            DispatchQueue.main.asyncAfter(deadline: .now() + s) { NSApp.terminate(nil) }
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        timer?.invalidate()
        burner.stop()
        log.write("退出", "正常退出：占空比归零 线程存活=\(burner.isRunning)")
    }

    private var statusSymbols: [String: NSImage] = [:]
    private func statusImage(_ name: String) -> NSImage? {
        if let cached = statusSymbols[name] { return cached }
        guard let base = NSImage(systemSymbolName: name, accessibilityDescription: "Toasty") else { return nil }
        let cfg = NSImage.SymbolConfiguration(pointSize: 12, weight: .semibold)
        let img = base.withSymbolConfiguration(cfg) ?? base
        img.isTemplate = true
        statusSymbols[name] = img
        return img
    }

    private func setupStatusItem() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        let btn = statusItem.button
        btn?.font = .monospacedDigitSystemFont(ofSize: 11, weight: .medium)
        btn?.imagePosition = .imageLeading
        btn?.imageHugsTitle = true
        btn?.imageScaling = .scaleProportionallyDown
        btn?.image = statusImage("thermometer.medium")
        btn?.title = "--°"
        let m = NSMenu()
        m.autoenablesItems = false

        func info(_ title: String) -> NSMenuItem {
            let it = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            it.isEnabled = false
            m.addItem(it)
            return it
        }
        infoTemp = info("电池温度 -- · 目标 \(fmtTemp(targetTemp)) °C")
        infoState = info("状态：-- · CPU 占用 ≈0%")
        infoPower = info("供电：--")
        tempMenuItem = NSMenuItem(title: "设定温度：\(fmtTemp(targetTemp)) °C", action: nil, keyEquivalent: "")
        let tempSub = NSMenu()
        tempSub.autoenablesItems = false
        for t in Int(kMinTargetTemp)...Int(kMaxTargetTemp) {
            let it = NSMenuItem(title: "\(t) °C", action: #selector(selectTemp(_:)), keyEquivalent: "")
            it.target = self
            it.tag = t
            it.isEnabled = true
            tempSub.addItem(it)
            tempItems.append(it)
        }
        tempMenuItem.submenu = tempSub
        m.addItem(tempMenuItem)
        m.addItem(.separator())
        toggleBatteryItem = NSMenuItem(title: "电池供电时也加热", action: #selector(toggleBattery(_:)), keyEquivalent: "")
        toggleBatteryItem.target = self; toggleBatteryItem.isEnabled = true
        m.addItem(toggleBatteryItem)
        togglePauseItem = NSMenuItem(title: "暂停加热", action: #selector(togglePause(_:)), keyEquivalent: "")
        togglePauseItem.target = self; togglePauseItem.isEnabled = true
        m.addItem(togglePauseItem)
        m.addItem(.separator())
        let quit = NSMenuItem(title: "退出 Toasty", action: #selector(quitApp(_:)), keyEquivalent: "q")
        quit.target = self; quit.isEnabled = true
        m.addItem(quit)
        statusItem.menu = m
    }

    @objc private func toggleBattery(_ sender: Any?) {
        allowOnBattery.toggle()
        log.write("设置", "用户切换「电池供电时也加热」→ \(allowOnBattery ? "开" : "关")")
        nextControlTick = tickCount + 1
        updateUI()
    }

    @objc private func togglePause(_ sender: Any?) {
        paused.toggle()
        log.write("设置", "用户切换「暂停加热」→ \(paused ? "暂停" : "恢复")")
        nextControlTick = tickCount + 1
        updateUI()
    }

    @objc private func selectTemp(_ sender: NSMenuItem) {
        let newTarget = Double(sender.tag)
        guard newTarget != targetTemp else { return }
        log.write("设置", "用户调整设定温度：\(fmtTemp(targetTemp))°C → \(fmtTemp(newTarget))°C")
        targetTemp = newTarget
        nextControlTick = tickCount + 1
        updateUI()
    }

    @objc private func quitApp(_ sender: Any?) {
        log.write("界面", "用户点击「退出 Toasty」")
        NSApp.terminate(nil)
    }

    private func applyDuty(_ d: Int) {
        guard d != duty else { return }
        log.write("占空比", "\(duty)% → \(d)%（\(burner.threadCount) 线程 × 每核 \(d)%）")
        duty = d
        burner.setDuty(d)
    }

    private func tick() {
        tickCount += 1
        let pw = readPower()
        let wasOnAC = lastPower.onAC
        lastPower = pw
        if tickCount == 1 || wasOnAC != pw.onAC {
            log.write("电源", "供电：\(pw.onAC ? "AC 电源（插电）" : "电池") raw=\"\(pw.raw)\"")
        }
        let temp = smc?.batteryTemp()
        lastTemp = temp
        if temp == nil {
            pendingSensorErrors += 1
            if Date().timeIntervalSince(lastSensorErrLog) > 60 {
                lastSensorErrLog = Date()
                log.write("传感器", "电池温度读取失败（TB0T/TB2T/TB1T 均无效，累计 \(pendingSensorErrors) 次），按保守占空比 \(kUnknownTempDuty)% 处理")
                pendingSensorErrors = 0
            }
        }

        let res = stepController(temp: temp, duty: duty, onAC: pw.onAC, allowBattery: allowOnBattery, paused: paused, target: targetTemp)
        let oldDuty = duty
        if res.state.blocking {
            applyDuty(res.duty)
            state = res.state
            nextControlTick = tickCount + 1
            if lastState != state || !loggedFirstTick {
                log.write("控制", "阻断：\(res.state.rawValue) — \(res.note) | 温度=\(fmtTemp(temp))°C 供电=\(pw.onAC ? "AC" : "电池")")
            }
        } else if tickCount >= nextControlTick {
            applyDuty(res.duty)
            state = res.state
            nextControlTick = tickCount + kControlEveryTicks
            let errStr: String = temp.map { String(format: "%+.1f", targetTemp - $0) } ?? "--"
            if lastLoggedDuty != duty || lastLogNote != res.note || !loggedFirstTick || lastState != state || oldDuty != duty {
                log.write("控制", "温度=\(fmtTemp(temp))°C 目标=\(fmtTemp(targetTemp))°C 误差=\(errStr)°C 占空比 \(oldDuty)%→\(duty)% 状态=\(res.state.rawValue) 供电=\(pw.onAC ? "AC" : "电池") | \(res.note)")
                lastLoggedDuty = duty
                lastLogNote = res.note
            }
        } else {
            state = duty > 0 ? .heating : .idle
        }
        loggedFirstTick = true

        if tickCount - lastHeartbeatTick >= 150 {
            lastHeartbeatTick = tickCount
            log.write("心跳", "温度=\(fmtTemp(temp))°C 占空比=\(duty)% 状态=\(state.rawValue) 供电=\(lastPower.onAC ? "AC" : "电池") 加热线程存活=\(burner.isRunning) 累计tick=\(tickCount)")
        }
        if lastState != state { log.write("状态", "\(lastState?.rawValue ?? "初始") → \(state.rawValue)") }
        lastState = state
        updateUI()
        if tickCount == 2 {
            let fw = Int(statusItem.button?.frame.width ?? 0)
            let hasIcon = statusItem.button?.image != nil
            log.write("界面", "菜单栏项宽度=\(fw)pt 标题=\"\(statusItem.button?.title ?? "")\" 模板图标=\(hasIcon ? "有" : "无")")
        }
    }

    private func updateUI() {
        let tStr = lastTemp.map { String(format: "%.0f°", $0) } ?? "--°"
        let symbol: String
        switch state {
        case .heating, .unknown: symbol = "thermometer.sun.fill"
        case .idle: symbol = "thermometer.medium"
        case .pausedManual: symbol = "pause.fill"
        case .pausedBattery: symbol = "battery.50"
        case .highTemp: symbol = "exclamationmark.triangle.fill"
        }
        statusItem.button?.image = statusImage(symbol) ?? statusImage("thermometer.medium")
        statusItem.button?.title = tStr
        infoTemp.title = "电池温度 \(fmtTemp(lastTemp)) °C · 目标 \(fmtTemp(targetTemp)) °C（±\(fmtTemp(kDeadband))°C，安全上限 \(fmtTemp(kHighTempCutoff))°C）"
        infoState.title = "状态：\(state.rawValue) · 加热占空比 \(duty)%（\(burner.threadCount) 线程 × 每核 \(duty)%）"
        infoPower.title = "供电：\(lastPower.onAC ? "AC 电源（插电）" : "电池")"
        toggleBatteryItem.state = allowOnBattery ? .on : .off
        togglePauseItem.state = paused ? .on : .off
        tempMenuItem.title = "设定温度：\(fmtTemp(targetTemp)) °C"
        for it in tempItems { it.state = abs(Double(it.tag) - targetTemp) < 0.01 ? .on : .off }
    }
}

// MARK: - 自检 / 诊断模式
func runOnce() -> Int32 {
    let pw = readPower()
    let smc = SMCReader()
    let temp = smc?.batteryTemp()
    let res = stepController(temp: temp, duty: 0, onAC: pw.onAC, allowBattery: false, paused: false)
    print("供电: \(pw.onAC ? "AC（插电）" : "电池")  raw=\"\(pw.raw)\"")
    print("电池温度: \(fmtTemp(temp)) °C" + (temp == nil ? "（读取失败）" : ""))
    print("默认决策: 占空比 \(res.duty)% 状态 \(res.state.rawValue) — \(res.note)")
    print("线程数: \(ProcessInfo.processInfo.activeProcessorCount)  日志路径: \(Log.shared.path)")
    return 0
}

func runBench(seconds: Double, dutyPercent: Int) -> Int32 {
    let log = Log.shared
    log.echoToStdout = false
    log.open()
    let probe = SMCReader()
    let pw = readPower()
    let before = probe?.batteryTemp()
    let ncpu = ProcessInfo.processInfo.activeProcessorCount
    print("== bench: \(seconds)s × 每核占空比 \(dutyPercent)% × \(ncpu) 线程 · 供电 \(pw.onAC ? "AC" : "电池") · 温度 \(fmtTemp(before))°C ==")
    log.write("压测", "开始 bench 时长=\(seconds)s 每核占空比=\(dutyPercent)% 线程=\(ncpu) 供电=\(pw.raw) 温度=\(fmtTemp(before))°C")
    var ru0 = rusage(); getrusage(RUSAGE_SELF, &ru0)
    let start = Date()
    let burner = Burner(threadCount: ncpu)
    burner.start()
    burner.setDuty(dutyPercent)
    Thread.sleep(forTimeInterval: seconds)
    burner.setDuty(0)
    burner.stop()
    let wall = Date().timeIntervalSince(start)
    var ru1 = rusage(); getrusage(RUSAGE_SELF, &ru1)
    let cpuSec = Double(ru1.ru_utime.tv_sec - ru0.ru_utime.tv_sec) + Double(ru1.ru_stime.tv_sec - ru0.ru_stime.tv_sec)
        + Double(ru1.ru_utime.tv_usec - ru0.ru_utime.tv_usec) / 1e6 + Double(ru1.ru_stime.tv_usec - ru0.ru_stime.tv_usec) / 1e6
    let after = probe?.batteryTemp()
    let cores = cpuSec / wall
    print(String(format: "实际 CPU：%.2f 核当量 = %.0f%%（活动监视器口径）= 整机 %.1f%%", cores, cores * 100, cores / Double(ncpu) * 100))
    print("电池温度：\(fmtTemp(before))°C → \(fmtTemp(after))°C")
    print("线程已全部退出：\(!burner.isRunning)")
    log.write("压测", String(format: "结束 bench 实际=%.2f核当量(%.0f%%活动监视器, 整机%.1f%%) 温度=%@→%@℃", cores, cores * 100, cores / Double(ncpu) * 100, fmtTemp(before), fmtTemp(after)))
    return 0
}

func runSelftest() -> Int32 {
    var failed = 0
    func check(_ name: String, _ cond: Bool, _ detail: String = "") {
        print("\(cond ? "PASS" : "FAIL")  \(name)\(detail.isEmpty ? "" : "  [\(detail)]")")
        if !cond { failed += 1 }
    }
    let T = kDefaultTargetTemp
    // stepController 分支覆盖
    let cold = stepController(temp: T - 5, duty: 0, onAC: true, allowBattery: false, paused: false)
    check("插电偏冷起步→15%", cold.duty == 15 && cold.state == .heating, "\(cold)")
    let ramp = stepController(temp: T - 5, duty: 15, onAC: true, allowBattery: false, paused: false)
    check("偏冷加码 15→20", ramp.duty == 20 && ramp.state == .heating, "\(ramp)")
    let capped = stepController(temp: T - 5, duty: kMaxDuty, onAC: true, allowBattery: false, paused: false)
    check("上限封顶 \(kMaxDuty)%", capped.duty == kMaxDuty, "\(capped)")
    let warm = stepController(temp: T + 1.1, duty: 10, onAC: true, allowBattery: false, paused: false)
    check("偏热减码 10→5", warm.duty == 5 && warm.state == .heating, "\(warm)")
    let floorRes = stepController(temp: T + 1.1, duty: 3, onAC: true, allowBattery: false, paused: false)
    check("减到 0 后待机", floorRes.duty == 0 && floorRes.state == .idle, "\(floorRes)")
    let dead = stepController(temp: T - 0.2, duty: 25, onAC: true, allowBattery: false, paused: false)
    check("目标死区内保持 25%", dead.duty == 25 && dead.state == .heating, "\(dead)")
    let deadIdle = stepController(temp: T + 0.4, duty: 0, onAC: true, allowBattery: false, paused: false)
    check("目标死区内 0% 保持待机", deadIdle.duty == 0 && deadIdle.state == .idle, "\(deadIdle)")
    let batOff = stepController(temp: T - 5, duty: 30, onAC: false, allowBattery: false, paused: false)
    check("电池供电默认→0 暂停", batOff.duty == 0 && batOff.state == .pausedBattery, "\(batOff)")
    let batOn = stepController(temp: T - 5, duty: 0, onAC: false, allowBattery: true, paused: false)
    check("允许电池供电→正常起步 15%", batOn.duty == 15 && batOn.state == .heating, "\(batOn)")
    let pause = stepController(temp: T - 5, duty: 40, onAC: true, allowBattery: true, paused: true)
    check("手动暂停→0", pause.duty == 0 && pause.state == .pausedManual, "\(pause)")
    let hot = stepController(temp: kHighTempCutoff + 0.5, duty: 40, onAC: true, allowBattery: true, paused: false)
    check("高温保护→0", hot.duty == 0 && hot.state == .highTemp, "\(hot)")
    let nilTemp = stepController(temp: nil, duty: 0, onAC: true, allowBattery: false, paused: false)
    check("温度不可读→保守 20%", nilTemp.duty == kUnknownTempDuty && nilTemp.state == .unknown, "\(nilTemp)")

    let custom = stepController(temp: 22.0, duty: 10, onAC: true, allowBattery: false, paused: false, target: 25.0)
    check("自定义目标 25°C：22°C 偏冷 → 加码 15%", custom.duty == 15 && custom.state == .heating, "\(custom)")
    check("目标温度钳制 16–28", clampTarget(5) == 16 && clampTarget(99) == 28 && clampTarget(21.5) == 21.5, "5→\(clampTarget(5)) 99→\(clampTarget(99))")

    // 真实传感器
    let pw = readPower()
    print("INFO  供电: onAC=\(pw.onAC) raw=\"\(pw.raw)\"")
    if let smc = SMCReader() {
        let t = smc.batteryTemp()
        check("SMC 读到合理电池温度 (0..60°C)", t != nil && t! > 0 && t! < 60, "\(fmtTemp(t))°C")
    } else {
        check("打开 AppleSMC", false, "IOServiceOpen 失败")
    }
    let ncpu = ProcessInfo.processInfo.activeProcessorCount
    check("CPU 核数 >= 2", ncpu >= 2 && ncpu <= 128, "\(ncpu)")

    print(failed == 0 ? "SELFTEST OK" : "SELFTEST FAILED (\(failed) 项)")
    return failed == 0 ? 0 : 1
}

func printUsage() {
    print("""
    Toasty v\(kVersion) — MacBook 电池保温（菜单栏 App）
    用法：
      Toasty                 启动菜单栏保温（默认仅插电加热；菜单可切「电池供电时也加热」/「暂停加热」）
      Toasty --once          打印当前供电、电池温度与默认决策后退出
      Toasty --selftest      跑控温逻辑 + 传感器自检后退出
      Toasty --bench <秒> [每核占空比%]   限时加热压测并报告实际 CPU 占用与温升（自退出）
    日志：\(Log.shared.path)（可用环境变量 TOASTY_LOG 覆盖路径；超过 256KB 启动时清零）
    """)
}

// MARK: - 入口
let args = CommandLine.arguments
if args.contains("--help") || args.contains("-h") { printUsage(); exit(0) }
if args.contains("--selftest") { exit(runSelftest()) }
if args.contains("--once") { exit(runOnce()) }
if let i = args.firstIndex(of: "--bench") {
    guard i + 1 < args.count, let secs = Double(args[i + 1]), secs > 0, secs <= 3600 else {
        print("用法: Toasty --bench <秒数(1..3600)> [每核占空比% 0..100]"); exit(2)
    }
    let d = (i + 2 < args.count ? Int(args[i + 2]) : nil) ?? 20
    exit(runBench(seconds: secs, dutyPercent: max(0, min(100, d))))
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
if let i = args.firstIndex(of: "--autoquit"), i + 1 < args.count, let s = Double(args[i + 1]) {
    delegate.autoQuitAfter = s
}
app.run()

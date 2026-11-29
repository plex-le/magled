import Foundation
import IOKit
import IOKit.ps
import Darwin

// magled-helper — root daemon.
// Listens on /var/run/magled.sock, applies the persisted MagSafe 3 LED mode
// (SMC key ACLC) and re-asserts it on a watchdog tick (survives sleep/wake,
// charger re-plug, and reboot).
//
// Install: sudo sh install.sh   (registers the launchd daemon)
// All SMC writes happen here as root — Apple Silicon requires root for SMC writes.

let kAllowed: Set<UInt8> = [0, 1, 3, 4, 6, 7, 25]

func log(_ s: String) {
    let ts = ISO8601DateFormatter().string(from: Date())
    FileHandle.standardError.write(Data((ts + " " + s + "\n").utf8))
}

final class Helper {
    let sockPath = LedSock.path
    let modeFile = "/var/root/.magled_mode"
    var fd: CInt = -1
    var run = true
    var persisted: UInt8 = 0
    var sMC: SMC.Client?
    var onAC: Bool = true
    var lastPowerSig: String?
    var pendingForceAt: Date?

    init() {
        guard geteuid() == 0 else {
            log("helper: must run as root (use: sudo sh install.sh)")
            exit(2)
        }
        self.sMC = try? SMC.Client()
        loadPersisted()
        if persisted != 0 {
            apply(persisted, force: true)
            log("helper: re-applied persisted mode 0x\(String(persisted, radix: 16)) on start")
        }
        if let ps = readPowerState() {
            self.onAC = ps.onAC
            self.lastPowerSig = ps.sig
        }
    }

    deinit {
        if fd >= 0 { close(fd) }
        try? FileManager.default.removeItem(atPath: sockPath)
    }

    func loadPersisted() {
        if let s = try? String(contentsOfFile: modeFile, encoding: .ascii),
           let v = UInt8(s.trimmingCharacters(in: .whitespaces), radix: 16),
           kAllowed.contains(v) {
            persisted = v
        }
    }

    func savePersisted(_ v: UInt8) {
        try? String(format: "%02x", v).write(toFile: modeFile, atomically: true, encoding: .ascii)
    }

    func readPowerState() -> (onAC: Bool, sig: String)? {
        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let list = IOPSCopyPowerSourcesList(info)?.takeRetainedValue() as? [CFTypeRef] else {
            return nil
        }
        for ps in list {
            guard let desc = IOPSGetPowerSourceDescription(info, ps)?.takeUnretainedValue() as? [String: Any] else {
                continue
            }
            if let type = desc[kIOPSTypeKey] as? String, type != kIOPSInternalBatteryType {
                continue
            }
            let state = (desc[kIOPSPowerSourceStateKey] as? String) ?? "?"
            let ac = (state == kIOPSACPowerValue)
            let charging = (desc[kIOPSIsChargingKey] as? Bool) ?? false
            let charged = (desc[kIOPSIsChargedKey] as? Bool) ?? false
            return (ac, "\(state)|c=\(charging)|f=\(charged)")
        }
        return nil
    }

    @discardableResult
    func apply(_ v: UInt8, force: Bool) -> Bool {
        guard SMC.isLEDKeySupported() else {
            log("helper: ACLC key not present on this machine (no MagSafe 3 hardware?) — skipping")
            return false
        }
        if !force, let cur = currentLED(), cur == v { return true }
        do {
            if sMC == nil { sMC = try SMC.Client() }
            try sMC!.writeByte(SMC.magSafeLEDKey, v)
            Thread.sleep(forTimeInterval: 0.05)
            let back = (try? sMC!.readByte(SMC.magSafeLEDKey)) ?? 0xFF
            if back != v {
                log("helper: WARN write 0x\(String(v, radix: 16)) but read back 0x\(String(back, radix: 16))")
                return false
            }
            return true
        } catch {
            log("helper: write 0x\(String(v, radix: 16)) failed: \(error)")
            return false
        }
    }

    func startSocket() throws {
        try? FileManager.default.removeItem(atPath: sockPath)
        let sfd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard sfd >= 0 else { throw NSError(domain: "magled", code: 1, userInfo: [NSLocalizedDescriptionKey: "socket() failed: errno \(String(errno))"]) }
        fd = sfd
        var addr = sockaddr_un()
        LedSock.fillSunPath(&addr, path: sockPath)
        let addrlen = socklen_t(2 + sockPath.utf8.count)
        guard bind(fd, withUnsafePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { $0 } }, addrlen) == 0 else {
            throw NSError(domain: "magled", code: 2, userInfo: [NSLocalizedDescriptionKey: "bind failed: errno \(String(errno))"])
        }
        chmod(sockPath, 0o660)
        let staff = gid_t(20)
        chown(sockPath, 0, staff)
        guard listen(fd, 8) == 0 else { throw NSError(domain: "magled", code: 3, userInfo: [NSLocalizedDescriptionKey: "listen failed: errno \(String(errno))"]) }
        log("helper: listening on \(sockPath)")
    }

    func handleOne() {
        var peerAddr = sockaddr_un()
        var len = socklen_t(2 + sockPath.utf8.count)
        let cfd = accept(fd, withUnsafeMutablePointer(to: &peerAddr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { $0 } }, &len)
        guard cfd >= 0 else { return }
        defer { close(cfd) }

        var buffer = [UInt8](repeating: 0, count: 256)
        var line = [UInt8]()
        while line.count < 512 {
            let n = buffer.withUnsafeMutableBytes { ptr -> Int in Darwin.read(cfd, ptr.baseAddress, 256) }
            if n > 0 {
                line.append(contentsOf: buffer.prefix(n))
                if line.contains(0x0A) { break }
            } else if n == 0 { break }
            else if errno == EINTR { continue }
            else { break }
        }
        guard !line.isEmpty else { return }
        if let i = line.firstIndex(of: 0x0A) { line.removeSubrange(i + 1..<line.count) }
        let request = String(bytes: line, encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let response = dispatch(request)
        var data = Array(response.utf8); data.append(0x0A)
        var w = 0
        while w < data.count {
            let n = data.withUnsafeBytes { p in Darwin.write(cfd, p.baseAddress!.advanced(by: w), p.count - w) }
            if n > 0 { w += n } else { break }
        }
    }

    func currentLED() -> UInt8? {
        if sMC == nil {
            let c = try? SMC.Client()
            sMC = c
        }
        guard let c = sMC else { return nil }
        return try? c.readByte(SMC.magSafeLEDKey)
    }

    func dispatch(_ request: String) -> String {
        let parts = request.lowercased().split(separator: " ").map(String.init)
        guard !parts.isEmpty else { return "ERR empty" }
        switch parts[0] {
        case "ping":
            return "OK 1.0"
        case "get":
            if SMC.isLEDKeySupported(), let v = currentLED() {
                return String(format: "OK %02x", v)
            }
            return "ERR aclc-key-missing"
        case "set":
            guard parts.count > 1, let v = UInt8(parts[1], radix: 16) else { return "ERR bad-value" }
            guard kAllowed.contains(v) else { return "ERR disallowed" }
            persisted = v
            savePersisted(v)
            pendingForceAt = nil
            return apply(v, force: true) ? String(format: "OK %02x", v) : "ERR write-failed"
        default:
            return "ERR unknown-command"
        }
    }

    var watchdogInterval: TimeInterval {
        if !onAC { return 60 }
        return persisted != 0 ? 25 : 30
    }

    func watchdogTick() {
        if let ps = readPowerState() {
            onAC = ps.onAC
            if ps.sig != lastPowerSig {
                let prev = lastPowerSig ?? "nil"
                lastPowerSig = ps.sig
                if persisted != 0 && onAC {
                    log("helper: power state changed (\(prev) -> \(ps.sig)), scheduling force re-assert of 0x\(String(persisted, radix: 16)) in 2s")
                    pendingForceAt = Date().addingTimeInterval(2)
                } else if !onAC {
                    pendingForceAt = nil
                }
            }
        }

        if let due = pendingForceAt, Date() >= due {
            pendingForceAt = nil
            if persisted != 0 && onAC {
                log("helper: force re-asserting 0x\(String(persisted, radix: 16)) after power state change")
                _ = apply(persisted, force: true)
                return
            }
        }

        guard onAC, persisted != 0 else { return }
        if SMC.isLEDKeySupported(),
           let cur = currentLED(),
           cur != persisted {
            log("helper: watchdog — LED state drifted to 0x\(String(cur, radix: 16)), re-asserting 0x\(String(persisted, radix: 16))")
            _ = apply(persisted, force: true)
        }
    }
}

// ---- main ----

let helper = Helper()
do {
    try helper.startSocket()
} catch {
    log("helper: \(error.localizedDescription)")
    exit(1)
}

var stopFlag = false
signal(SIGTERM) { _ in stopFlag = true }
signal(SIGINT) { _ in stopFlag = true }

log("helper: magled v1.1.1 started (pid \(getpid()), mode 0x\(String(helper.persisted, radix: 16)))")

var nextWatchdog = Date().addingTimeInterval(helper.watchdogInterval)

while !stopFlag {
    let now = Date()
    var nextDue = nextWatchdog
    if let pending = helper.pendingForceAt, pending < nextDue {
        nextDue = pending
    }
    let remaining = max(1, Int(ceil(nextDue.timeIntervalSince(now))))

    var set = fd_set()
    withUnsafeMutablePointer(to: &set) { p in
        p.withMemoryRebound(to: Int8.self, capacity: MemoryLayout<fd_set>.size) { raw in
            for i in 0..<MemoryLayout<fd_set>.size { raw[i] = 0 }
        }
    }
    var tv = timeval(tv_sec: remaining, tv_usec: 0)
    withUnsafeMutablePointer(to: &set) { spOuter in
        spOuter.withMemoryRebound(to: fd_set.self, capacity: 1) { sp in
            withUnsafeMutablePointer(to: &tv) { tpOuter in
                tpOuter.withMemoryRebound(to: timeval.self, capacity: 1) { tp in
                    __darwin_fd_set(Int32(helper.fd), sp)
                    let n = select(Int32(helper.fd) + 1, sp, nil, nil, tp)
                    if n > 0 {
                        helper.handleOne()
                    } else if n < 0 && errno != EINTR {
                        log("helper: select error: \(String(errno))")
                    }
                }
            }
        }
    }

    let after = Date()
    let pendingDue = helper.pendingForceAt.map { after >= $0 } ?? false
    if after >= nextWatchdog {
        helper.watchdogTick()
        nextWatchdog = Date().addingTimeInterval(helper.watchdogInterval)
    } else if pendingDue {
        helper.watchdogTick()
    }
}

log("helper: shutting down")
try? FileManager.default.removeItem(atPath: helper.sockPath)
exit(0)

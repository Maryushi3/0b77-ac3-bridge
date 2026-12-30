import Foundation

/// Read-only client for Focusrite Control's local server (FocusriteControlServer,
/// Scarlett 2nd/3rd Gen era). Unofficial, reverse-engineered protocol:
/// TCP on loopback, frames are `Length=XXXXXX ` (6 hex digits) + XML.
/// client-details -> device-arrival (schema) -> device-subscribe -> one full
/// `<set>` dump, then live `<set>` updates (meters ~25/s, ignored). Reading
/// needs no approval in Focusrite Control; we never send `<set>`.
///
/// One background thread owns the socket and all state; snapshots go to
/// `onUpdate` on the main queue, only when something other than a meter moved.
final class FocusriteLink: @unchecked Sendable {
    struct Device: Sendable {
        let schema: FocusriteSchema
        var values: [String: String]
        /// Full state received after subscribing.
        var ready = false
    }

    struct Snapshot: Sendable {
        var connected = false
        var devices: [String: Device] = [:]  // by server device id
    }

    static let defaultPort: UInt16 = 49152
    private static let discoveryPorts: [UInt16] = [30096, 30097, 30098]
    private static let hello = #"<client-details hostname="0B77" client-key="0b77-mixer-guard"/>"#

    private let onUpdate: @Sendable (Snapshot) -> Void
    private let lock = NSLock()
    private var generation = 0
    private var wanted = false
    private var fd: Int32 = -1

    // Link thread only.
    private var snap = Snapshot()
    private var inbox = Data()

    init(onUpdate: @escaping @Sendable (Snapshot) -> Void) {
        self.onUpdate = onUpdate
    }

    func start() {
        lock.lock(); defer { lock.unlock() }
        guard !wanted else { return }
        wanted = true
        generation += 1
        let gen = generation
        Thread.detachNewThread { [self] in run(gen) }
    }

    func stop() {
        lock.lock(); defer { lock.unlock() }
        guard wanted else { return }
        wanted = false
        if fd >= 0 { shutdown(fd, SHUT_RDWR) }  // unblocks the thread
    }

    private func alive(_ gen: Int) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return wanted && generation == gen
    }

    // MARK: - link thread

    private func run(_ gen: Int) {
        while alive(gen) {
            let port = autoreleasepool { Self.discoverPort() } ?? Self.defaultPort
            if let sock = Self.connect(port: port) {
                lock.lock(); fd = sock; lock.unlock()
                session(sock, gen)
                lock.lock(); fd = -1; lock.unlock()
                close(sock)
            }
            snap = Snapshot()
            inbox.removeAll()
            publish(gen)
            // Back off before reconnecting (server restarting, app not running).
            for _ in 0..<20 where alive(gen) { usleep(100_000) }
        }
    }

    private func session(_ sock: Int32, _ gen: Int) {
        guard send(sock, Self.hello) else { return }
        snap.connected = true
        publish(gen)
        var lastKeepAlive = Date()
        var buf = [UInt8](repeating: 0, count: 1 << 16)
        while alive(gen) {
            if Date().timeIntervalSince(lastKeepAlive) >= 3 {
                guard send(sock, "<keep-alive/>") else { return }
                lastKeepAlive = Date()
            }
            var p = pollfd(fd: sock, events: Int16(POLLIN), revents: 0)
            let r = poll(&p, 1, 1000)
            if r < 0, errno == EINTR { continue }
            guard r >= 0 else { return }
            if r == 0 { continue }
            let n = recv(sock, &buf, buf.count, 0)
            guard n > 0 else { return }  // closed / error / stop()
            inbox.append(contentsOf: buf[0..<n])
            // This thread lives as long as the link: nothing else drains what XMLParser
            // autoreleases (~1 KB per meter message, gigabytes over days).
            autoreleasepool {
                for frame in takeFrames() { handle(frame, sock, gen) }
            }
        }
    }

    /// Splits `inbox` into complete frames; resyncs on garbage.
    private func takeFrames() -> [String] {
        var frames: [String] = []
        let magic = Data("Length=".utf8)
        while inbox.count >= 14 {
            guard inbox.starts(with: magic) else {
                if let r = inbox.range(of: magic) { inbox.removeSubrange(..<r.lowerBound) } else { inbox.removeAll() }
                continue
            }
            let hex = String(decoding: inbox[inbox.startIndex + 7 ..< inbox.startIndex + 13], as: UTF8.self)
            guard let len = Int(hex, radix: 16), inbox[inbox.startIndex + 13] == 0x20 else {
                inbox.removeFirst()
                continue
            }
            guard inbox.count >= 14 + len else { break }
            let start = inbox.startIndex + 14
            frames.append(String(decoding: inbox[start ..< start + len], as: UTF8.self))
            inbox.removeSubrange(..<(start + len))
        }
        return frames
    }

    private func handle(_ xml: String, _ sock: Int32, _ gen: Int) {
        guard let root = XMLNode.parse(xml) else { return }
        switch root.tag {
        case "device-arrival":
            for d in root.all("device") {
                guard let schema = FocusriteSchema(device: d) else { continue }
                snap.devices[schema.deviceID] = Device(schema: schema, values: schema.initialValues)
                _ = send(sock, #"<device-subscribe devid="\#(schema.deviceID)" subscribe="true"/>"#)
            }
            publish(gen)
        case "device-removal":
            if let id = root.attrs["id"] ?? root.attrs["devid"] ?? root.child("device")?.attrs["id"] {
                snap.devices[id] = nil
            } else {
                snap.devices.removeAll()
            }
            publish(gen)
        case "set":
            guard let id = root.attrs["devid"], var dev = snap.devices[id] else { return }
            var changed = false
            for item in root.all("item") {
                guard let iid = item.attrs["id"], !dev.schema.meterIDs.contains(iid) else { continue }
                dev.values[iid] = item.attrs["value"] ?? ""
                changed = true
            }
            guard changed else { return }
            dev.ready = true
            snap.devices[id] = dev
            publish(gen)
        default:
            break  // client-details, approval, keep-alive
        }
    }

    /// Delivered only if this thread's generation is still the live one, so a
    /// stopped link's last words never overwrite a newer connection's state.
    private func publish(_ gen: Int) {
        let s = snap
        let f = onUpdate
        DispatchQueue.main.async { [weak self] in
            guard let self, self.alive(gen) else { return }
            f(s)
        }
    }

    private func send(_ sock: Int32, _ xml: String) -> Bool {
        let payload = Array(xml.utf8)
        let frame = Array(String(format: "Length=%06X ", payload.count).utf8) + payload
        var off = 0
        while off < frame.count {
            let n = frame[off...].withUnsafeBytes { Darwin.send(sock, $0.baseAddress, $0.count, 0) }
            if n < 0, errno == EINTR { continue }
            guard n > 0 else { return false }
            off += n
        }
        return true
    }

    // MARK: - sockets (loopback only: no Local Network permission involved)

    private static func loopback(_ port: UInt16) -> sockaddr_in {
        var a = sockaddr_in()
        a.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        a.sin_family = sa_family_t(AF_INET)
        a.sin_port = port.bigEndian
        a.sin_addr.s_addr = inet_addr("127.0.0.1")
        return a
    }

    /// `<server-announcement ... port='49152'/>` in reply to a loopback probe.
    private static func discoverPort() -> UInt16? {
        let s = socket(AF_INET, SOCK_DGRAM, 0)
        guard s >= 0 else { return nil }
        defer { close(s) }
        var tv = timeval(tv_sec: 0, tv_usec: 400_000)
        setsockopt(s, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        let msg = Array(#"<client-discovery app="SAFFIRE-CONTROL" version="4"/>"#.utf8)
        let pkt = Array(String(format: "Length=%06X ", msg.count).utf8) + msg
        for port in discoveryPorts {
            var a = loopback(port)
            _ = withUnsafePointer(to: &a) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    sendto(s, pkt, pkt.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
        }
        var buf = [UInt8](repeating: 0, count: 2048)
        let n = recv(s, &buf, buf.count, 0)
        guard n > 0 else { return nil }
        let text = String(decoding: buf[0..<n], as: UTF8.self)
        guard let r = text.range(of: #"port=['"](\d+)['"]"#, options: .regularExpression) else { return nil }
        return UInt16(text[r].filter(\.isNumber))
    }

    private static func connect(port: UInt16) -> Int32? {
        let s = socket(AF_INET, SOCK_STREAM, 0)
        guard s >= 0 else { return nil }
        var one: Int32 = 1
        setsockopt(s, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(s, IPPROTO_TCP, TCP_NODELAY, &one, socklen_t(MemoryLayout<Int32>.size))
        var a = loopback(port)
        let r = withUnsafePointer(to: &a) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(s, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard r == 0 else { close(s); return nil }
        return s
    }
}

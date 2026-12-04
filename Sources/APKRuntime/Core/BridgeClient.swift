import Darwin
import Foundation

public struct BridgeReadyInfo: Sendable {
    public let displayId: Int32
    public let width: Int32
    public let height: Int32
}

public enum BridgeError: LocalizedError {
    case connectFailed(String)
    case handshakeFailed(String)
    case remoteError(String)
    case closed

    public var errorDescription: String? {
        switch self {
        case .connectFailed(let s): return L10n.t("显示桥接连接失败：\(s)", "Display bridge connection failed: \(s)")
        case .handshakeFailed(let s): return L10n.t("显示会话初始化失败：\(s)", "Display session setup failed: \(s)")
        case .remoteError(let s): return L10n.t("Android 窗口服务错误：\(s)", "Android window service error: \(s)")
        case .closed: return L10n.t("窗口连接已断开", "Window connection closed")
        }
    }
}

public protocol BridgeClientDelegate: AnyObject {
    func bridge(_ client: BridgeClient, didReceiveConfig data: Data)
    func bridge(_ client: BridgeClient, didReceiveFrame data: Data, ptsUs: Int64, isKeyframe: Bool)
    func bridge(_ client: BridgeClient, didResize width: Int32, height: Int32)
    func bridge(_ client: BridgeClient, didClose error: Error?)
}

public final class BridgeClient: @unchecked Sendable {
    private static let magic: UInt32 = 0x414D4353 // "AMCS"
    private static let version: UInt8 = 1

    private enum S2C: UInt8 {
        case ready = 0x01, codecConfig = 0x02, videoFrame = 0x03, resized = 0x04, error = 0x05
    }

    private enum C2S: UInt8 {
        case touch = 0x10, scroll = 0x11, key = 0x12, text = 0x13
        case resize = 0x14, syncFrame = 0x15, clipboard = 0x16, close = 0x17
    }

    public weak var delegate: BridgeClientDelegate?

    private let host: String
    private let port: UInt16
    private let stateLock = NSLock()
    /// Strictly serial send queue so touchDown/touchMove/touchUp and keyDown/keyUp never reorder on the wire.
    private let sendQueue = DispatchQueue(label: "dev.apkinmacos.bridge.send", qos: .userInteractive)
    private var fd: Int32 = -1
    private var closed = false
    private var readerThread: Thread?

    private var _displayId: Int32 = -1
    private var _width: Int32 = 0
    private var _height: Int32 = 0

    public var displayId: Int32 { stateLock.withLock { _displayId } }
    public var width: Int32 { stateLock.withLock { _width } }
    public var height: Int32 { stateLock.withLock { _height } }

    public init(host: String = "127.0.0.1", port: UInt16 = 15576) {
        self.host = host
        self.port = port
    }

    deinit { disconnect() }

    public func open(mode: ChannelMode, width: Int32, height: Int32, dpi: Int32, bitrate: Int32 = 8_000_000, fps: Int32 = 60) async throws -> BridgeReadyInfo {
        try await withCheckedThrowingContinuation { cont in
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    let sock = try self.dial(host: self.host, port: self.port)
                    self.stateLock.withLock {
                        self.fd = sock
                        self.closed = false
                    }

                    var hello = Data(capacity: 26)
                    self.putBE(Self.magic, into: &hello)
                    hello.append(Self.version)
                    hello.append(mode.rawValue)
                    self.putBE(width, into: &hello)
                    self.putBE(height, into: &hello)
                    self.putBE(dpi, into: &hello)
                    self.putBE(bitrate, into: &hello)
                    self.putBE(fps, into: &hello)
                    try self.sendAll(fd: sock, data: hello)

                    let (kind, body) = try self.recvPacket(fd: sock)
                    if kind == S2C.error.rawValue {
                        self.disconnect()
                        throw BridgeError.remoteError(String(data: body, encoding: .utf8) ?? "Unknown")
                    }
                    guard kind == S2C.ready.rawValue, body.count >= 12 else {
                        self.disconnect()
                        throw BridgeError.handshakeFailed("Unexpected packet \(kind)")
                    }

                    let dId = self.int32BE(body, 0)
                    let w = self.int32BE(body, 4)
                    let h = self.int32BE(body, 8)
                    self.stateLock.withLock {
                        self._displayId = dId
                        self._width = w
                        self._height = h
                    }

                    let t = Thread { [weak self] in self?.readLoop(fd: sock) }
                    t.name = "BridgeReader-\(dId)"
                    t.qualityOfService = .userInteractive
                    self.readerThread = t
                    t.start()

                    cont.resume(returning: BridgeReadyInfo(displayId: dId, width: w, height: h))
                } catch {
                    cont.resume(throwing: error)
                }
            }
        }
    }

    public func touch(action: UInt8, pointerId: Int32 = 0, x: Float, y: Float) {
        var p = Data(capacity: 13)
        p.append(action)
        putBE(pointerId, into: &p)
        putBE(x.bitPattern, into: &p)
        putBE(y.bitPattern, into: &p)
        enqueue(.touch, payload: p)
    }

    public func scroll(x: Float, y: Float, dx: Float, dy: Float) {
        var p = Data(capacity: 16)
        putBE(x.bitPattern, into: &p)
        putBE(y.bitPattern, into: &p)
        putBE(dx.bitPattern, into: &p)
        putBE(dy.bitPattern, into: &p)
        enqueue(.scroll, payload: p)
    }

    public func key(action: UInt8, code: Int32, meta: Int32 = 0) {
        var p = Data(capacity: 9)
        p.append(action)
        putBE(code, into: &p)
        putBE(meta, into: &p)
        enqueue(.key, payload: p)
    }

    public func tapKey(_ code: Int32, meta: Int32 = 0) {
        key(action: 0, code: code, meta: meta)
        key(action: 1, code: code, meta: meta)
    }

    public func text(_ string: String) {
        guard let d = string.data(using: .utf8), !d.isEmpty else { return }
        enqueue(.text, payload: d)
    }

    public func pasteClipboard(_ string: String) {
        guard let utf8 = string.data(using: .utf8) else { return }
        var p = Data(capacity: 1 + utf8.count)
        p.append(1)
        p.append(utf8)
        enqueue(.clipboard, payload: p)
    }

    public func resize(width: Int32, height: Int32, dpi: Int32) {
        var p = Data(capacity: 12)
        putBE(width, into: &p)
        putBE(height, into: &p)
        putBE(dpi, into: &p)
        enqueue(.resize, payload: p)
    }

    public func requestSyncFrame() {
        enqueue(.syncFrame, payload: Data())
    }

    public func disconnect() {
        let sock: Int32 = stateLock.withLock {
            if closed { return -1 }
            closed = true
            let s = fd
            fd = -1
            return s
        }
        guard sock >= 0 else { return }
        sendQueue.async {
            var bye = Data(capacity: 5)
            bye.append(C2S.close.rawValue)
            var zero: Int32 = 0
            withUnsafeBytes(of: &zero) { bye.append(contentsOf: $0) }
            _ = try? self.sendAll(fd: sock, data: bye)
            Darwin.shutdown(sock, SHUT_RDWR)
            Darwin.close(sock)
        }
    }

    private func enqueue(_ cmd: C2S, payload: Data) {
        var pkt = Data(capacity: 5 + payload.count)
        pkt.append(cmd.rawValue)
        putBE(Int32(payload.count), into: &pkt)
        pkt.append(payload)

        sendQueue.async { [weak self] in
            guard let self else { return }
            let sock: Int32 = self.stateLock.withLock { self.closed ? -1 : self.fd }
            if sock >= 0 {
                _ = try? self.sendAll(fd: sock, data: pkt)
            }
        }
    }

    private func readLoop(fd: Int32) {
        var err: Error?
        packetLoop: while true {
            do {
                let (kind, body) = try recvPacket(fd: fd)
                switch kind {
                case S2C.codecConfig.rawValue:
                    delegate?.bridge(self, didReceiveConfig: body)
                case S2C.videoFrame.rawValue:
                    guard body.count > 12 else { continue }
                    let flags = int32BE(body, 0)
                    let pts = int64BE(body, 4)
                    // Zero-copy Data slice (avoid copying H.264 payload 60x/sec)
                    let frameSlice = body[body.index(body.startIndex, offsetBy: 12)...]
                    delegate?.bridge(self, didReceiveFrame: frameSlice, ptsUs: pts, isKeyframe: (flags & 1) != 0)
                case S2C.resized.rawValue:
                    guard body.count >= 8 else { continue }
                    let w = int32BE(body, 0)
                    let h = int32BE(body, 4)
                    stateLock.withLock { self._width = w; self._height = h }
                    delegate?.bridge(self, didResize: w, height: h)
                case S2C.error.rawValue:
                    err = BridgeError.remoteError(String(data: body, encoding: .utf8) ?? "Error")
                    break packetLoop
                default:
                    break
                }
            } catch {
                let intentional = stateLock.withLock { closed }
                if !intentional { err = error }
                break packetLoop
            }
        }
        disconnect()
        delegate?.bridge(self, didClose: err)
    }

    private func dial(host: String, port: UInt16) throws -> Int32 {
        let s = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard s >= 0 else { throw BridgeError.connectFailed("socket errno \(errno)") }
        var one: Int32 = 1
        setsockopt(s, IPPROTO_TCP, TCP_NODELAY, &one, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(s, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        inet_pton(AF_INET, host, &addr.sin_addr)

        let rc = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(s, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        if rc != 0 {
            let e = errno
            Darwin.close(s)
            throw BridgeError.connectFailed("connect errno \(e)")
        }
        return s
    }

    private func sendAll(fd: Int32, data: Data) throws {
        try data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var sent = 0
            while sent < data.count {
                let n = Darwin.send(fd, base.advanced(by: sent), data.count - sent, 0)
                if n <= 0 {
                    if n < 0 && errno == EINTR { continue }
                    throw BridgeError.closed
                }
                sent += n
            }
        }
    }

    private func recvExactBytes(fd: Int32, into ptr: UnsafeMutableRawPointer, count: Int) throws {
        var off = 0
        while off < count {
            let n = Darwin.recv(fd, ptr.advanced(by: off), count - off, 0)
            if n <= 0 {
                if n < 0 && errno == EINTR { continue }
                throw BridgeError.closed
            }
            off += n
        }
    }

    private func recvPacket(fd: Int32) throws -> (UInt8, Data) {
        var hdr = (UInt8(0), UInt8(0), UInt8(0), UInt8(0), UInt8(0))
        try withUnsafeMutableBytes(of: &hdr) { raw in
            try recvExactBytes(fd: fd, into: raw.baseAddress!, count: 5)
        }
        let kind = hdr.0
        let len = Int(Int32(bitPattern: (UInt32(hdr.1) << 24) | (UInt32(hdr.2) << 16) | (UInt32(hdr.3) << 8) | UInt32(hdr.4)))
        guard len >= 0 && len <= 32 * 1024 * 1024 else {
            throw BridgeError.handshakeFailed("Bad length \(len)")
        }
        guard len > 0 else { return (kind, Data()) }
        var buf = Data(count: len)
        try buf.withUnsafeMutableBytes { raw in
            try recvExactBytes(fd: fd, into: raw.baseAddress!, count: len)
        }
        return (kind, buf)
    }

    private func putBE<T: FixedWidthInteger>(_ val: T, into data: inout Data) {
        var be = val.bigEndian
        withUnsafeBytes(of: &be) { data.append(contentsOf: $0) }
    }

    private func int32BE(_ d: Data, _ o: Int) -> Int32 {
        let base = d.startIndex + o
        let v = (UInt32(d[base]) << 24) | (UInt32(d[base + 1]) << 16) | (UInt32(d[base + 2]) << 8) | UInt32(d[base + 3])
        return Int32(bitPattern: v)
    }

    private func int64BE(_ d: Data, _ o: Int) -> Int64 {
        let base = d.startIndex + o
        var v: UInt64 = 0
        for i in 0..<8 { v = (v << 8) | UInt64(d[base + i]) }
        return Int64(bitPattern: v)
    }
}

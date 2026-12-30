import Darwin
import Foundation

/// Pure POSIX AF_UNIX domain socket server (mode 0600, owner-only, zero TCP ports).
final class UnixSocketServer {
    private let path: String
    private let handler: (BridgeRequest) -> BridgeResponse
    private let acceptQueue = DispatchQueue(label: "com.tinydive.sock.accept", qos: .userInitiated)
    private let workerQueue = DispatchQueue(label: "com.tinydive.sock.worker", qos: .userInitiated, attributes: .concurrent)
    private var listenFD: Int32 = -1
    private var running = false

    init(path: String, handler: @escaping (BridgeRequest) -> BridgeResponse) {
        self.path = path
        self.handler = handler
    }

    deinit {
        stop()
    }

    func start() throws {
        stop()
        try TinyDivePaths.ensureDirectories()

        // Remove stale socket file if present.
        unlink(path)

        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw NSError(domain: "UnixSocketServer", code: Int(errno), userInfo: [NSLocalizedDescriptionKey: "socket() failed: \(String(cString: strerror(errno)))"])
        }

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let utf8 = Array(path.utf8)
        let maxLen = MemoryLayout.size(ofValue: addr.sun_path)
        guard utf8.count < maxLen else {
            close(fd)
            throw NSError(domain: "UnixSocketServer", code: -1, userInfo: [NSLocalizedDescriptionKey: "Socket path too long"])
        }
        withUnsafeMutableBytes(of: &addr.sun_path) { raw in
            for i in 0..<utf8.count {
                raw[i] = utf8[i]
            }
            raw[utf8.count] = 0
        }

        let addrLen = socklen_t(MemoryLayout<sockaddr_un>.size)
        let bindRC = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                bind(fd, sockPtr, addrLen)
            }
        }
        guard bindRC == 0 else {
            let err = String(cString: strerror(errno))
            close(fd)
            throw NSError(domain: "UnixSocketServer", code: Int(errno), userInfo: [NSLocalizedDescriptionKey: "bind() failed: \(err)"])
        }

        // Restrict socket strictly to the current user (no group/world access).
        chmod(path, 0o600)

        guard listen(fd, 16) == 0 else {
            let err = String(cString: strerror(errno))
            close(fd)
            unlink(path)
            throw NSError(domain: "UnixSocketServer", code: Int(errno), userInfo: [NSLocalizedDescriptionKey: "listen() failed: \(err)"])
        }

        listenFD = fd
        running = true
        Log.info("UnixSocketServer listening on \(path) (mode 0600, no TCP ports)")

        acceptQueue.async { [weak self] in
            self?.acceptLoop(listenFD: fd)
        }
    }

    func stop() {
        running = false
        if listenFD >= 0 {
            let fd = listenFD
            listenFD = -1
            shutdown(fd, SHUT_RDWR)
            close(fd)
        }
        unlink(path)
    }

    private func acceptLoop(listenFD: Int32) {
        while running {
            var clientAddr = sockaddr_un()
            var clientLen = socklen_t(MemoryLayout<sockaddr_un>.size)
            let clientFD = withUnsafeMutablePointer(to: &clientAddr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                    accept(listenFD, sockPtr, &clientLen)
                }
            }
            if clientFD < 0 {
                if errno == EINTR { continue }
                if !running { break }
                Thread.sleep(forTimeInterval: 0.05)
                continue
            }
            workerQueue.async { [weak self] in
                self?.handleClient(fd: clientFD)
            }
        }
    }

    private func handleClient(fd: Int32) {
        defer { close(fd) }

        var buf = [UInt8](repeating: 0, count: 65536)
        var received = Data()
        while true {
            let n = read(fd, &buf, buf.count)
            if n > 0 {
                if let nl = buf[0..<n].firstIndex(of: 0x0A) {
                    received.append(contentsOf: buf[0..<nl])
                    break
                }
                received.append(contentsOf: buf[0..<n])
                if received.count > 4 * 1024 * 1024 {
                    writeResponse(.error("Request too large."), to: fd)
                    return
                }
            } else if n == 0 {
                break
            } else {
                if errno == EINTR { continue }
                return
            }
        }

        guard !received.isEmpty,
              let req = try? JSONDecoder().decode(BridgeRequest.self, from: received)
        else {
            writeResponse(.error("Invalid JSON request."), to: fd)
            return
        }

        let resp = handler(req)
        writeResponse(resp, to: fd)
    }

    private func writeResponse(_ response: BridgeResponse, to fd: Int32) {
        guard var data = try? JSONEncoder().encode(response) else { return }
        data.append(0x0A)
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var sent = 0
            while sent < data.count {
                let n = write(fd, base.advanced(by: sent), data.count - sent)
                if n <= 0 {
                    if errno == EINTR { continue }
                    break
                }
                sent += n
            }
        }
    }
}

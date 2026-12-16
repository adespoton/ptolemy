// SPDX-License-Identifier: GPL-2.0-or-later
import Foundation
import Darwin

/* A small client for the Ptolemy Agent Unix socket created by the engine
 * (--agent-socket, or ~/.ptolemy-agent/window.<pid> with --window). It speaks the
 * PTA1 binary protocol from include/pt_agent.h (protocol 3):
 *
 *   Request:  16-byte header "PTA1", op, body length, seconds; then the body.
 *     Op 0 status:      empty body                       -> kind 2 status text
 *     Op 1 command:     argv strings                     -> kind 0 output / kind 1 error
 *     Op 2 send file:   host path + guest name           -> kind 0 / kind 1
 *     Op 3 clipboard:   UTF-8 text (<= 1 MiB)            -> kind 0 / kind 1
 *     Op 4 export:      guest path + host directory      -> kind 0 path / kind 1 error
 *   Reply:    16-byte header "PTA1", kind, status, body length; then the body.
 *     Kind 0: result data; kind 1: error message; kind 2: status text; kind 3: truncated output.
 *     Status 0 OK; 5 PTA_DENIED; 6 PTA_CANCELLED; others are failures.
 *
 * All socket I/O is synchronous with a per-operation timeout. A single client
 * owns the socket for one operation at a time; connect/disconnect per call is
 * simplest and avoids state bugs. The guest agent must be running and enabled
 * ("Enable development access" in the Ptolemy Agent app inside Mac OS X).
 *
 * Callers must not invoke these methods on the main thread if they need the
 * UI to stay responsive while a guest operation is in flight: each call blocks
 * until the guest answers, bounded by the per-operation timeout and the
 * socket's send/receive timeouts.
 */

final class AgentClient {
    private let socketPath: String
    private let timeoutSeconds: Int

    init(socketPath: String, timeoutSeconds: Int = 10) {
        self.socketPath = socketPath
        self.timeoutSeconds = max(1, timeoutSeconds)
    }

    /* Connect to the agent socket with send/receive timeouts so no call can block forever. */
    private func connect() -> Int32 {
        let sock = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard sock >= 0 else { return -1 }
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let capacity = MemoryLayout.size(ofValue: addr.sun_path)
        let pathBytes = socketPath.cString(using: .utf8)!
        let count = min(pathBytes.count - 1, capacity - 1)
        withUnsafeMutablePointer(to: &addr.sun_path.0) { ptr in
            for i in 0..<count { ptr[i] = pathBytes[i] }
            ptr[count] = 0
        }
        var timeout = timeval(tv_sec: timeoutSeconds, tv_usec: 0)
        Darwin.setsockopt(sock, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.stride))
        Darwin.setsockopt(sock, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.stride))
        var noSigPipe = 1
        Darwin.setsockopt(sock, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.stride))
        var res: Int32 = -1
        withUnsafePointer(to: &addr) { ptr in
            res = ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(sock, $0, socklen_t(MemoryLayout<sockaddr_un>.stride))
            }
        }
        if res < 0 { Darwin.close(sock); return -1 }
        return sock
    }

    private func closeSocket(_ sock: Int32) { if sock >= 0 { Darwin.close(sock) } }

    /* Send a fixed-size header then a body; read back a fixed-size header then a body. */
    private func transact(op: UInt32, body: [UInt8], seconds: Int) -> (kind: UInt32, status: UInt32, data: [UInt8])? {
        let sock = connect()
        guard sock >= 0 else { return nil }
        defer { closeSocket(sock) }

        var h = [UInt8](repeating: 0, count: 16)
        h[0] = 0x50; h[1] = 0x54; h[2] = 0x41; h[3] = 0x31 // "PTA1"
        h[4] = UInt8((op >> 24) & 0xff); h[5] = UInt8((op >> 16) & 0xff)
        h[6] = UInt8((op >> 8) & 0xff);  h[7] = UInt8(op & 0xff)
        h[8] = UInt8((body.count >> 24) & 0xff); h[9] = UInt8((body.count >> 16) & 0xff)
        h[10] = UInt8((body.count >> 8) & 0xff); h[11] = UInt8(body.count & 0xff)
        h[12] = UInt8((seconds >> 24) & 0xff); h[13] = UInt8((seconds >> 16) & 0xff)
        h[14] = UInt8((seconds >> 8) & 0xff);  h[15] = UInt8(seconds & 0xff)

        var sent = 0
        let hCount = h.count
        h.withUnsafeBufferPointer { ptr in
            let base = ptr.baseAddress!
            while sent < hCount {
                let k = Darwin.write(sock, base.advanced(by: sent), hCount - sent)
                if k <= 0 { break }
                sent += k
            }
        }
        guard sent == hCount else { return nil }
        if !body.isEmpty {
            var bSent = 0
            let bodyCount = body.count
            body.withUnsafeBufferPointer { ptr in
                let base = ptr.baseAddress!
                while bSent < bodyCount {
                    let k = Darwin.write(sock, base.advanced(by: bSent), bodyCount - bSent)
                    if k <= 0 { break }
                    bSent += k
                }
            }
            guard bSent == bodyCount else { return nil }
        }

        var rh = [UInt8](repeating: 0, count: 16)
        var rGot = 0
        let rhCount = rh.count
        rh.withUnsafeMutableBufferPointer { ptr in
            let base = ptr.baseAddress!
            while rGot < rhCount {
                let k = Darwin.read(sock, base.advanced(by: rGot), rhCount - rGot)
                if k <= 0 { break }
                rGot += k
            }
        }
        guard rGot == rhCount else { return nil }
        guard let header = Self.decodeReplyHeader(rh) else { return nil }
        let rKind = header.kind, rStatus = header.status, rN = header.count

        /* Bound the reply to the protocol's maximum output (1 MiB): never allocate more. */
        let maxOutput = 1024 * 1024
        guard rN <= maxOutput else { return nil }

        var rData = [UInt8](repeating: 0, count: rN)
        var dGot = 0
        let rDataCount = rData.count
        rData.withUnsafeMutableBufferPointer { ptr in
            let base = ptr.baseAddress!
            while dGot < rDataCount {
                let k = Darwin.read(sock, base.advanced(by: dGot), rDataCount - dGot)
                if k <= 0 { break }
                dGot += k
            }
        }
        guard dGot == rDataCount else { return nil }
        return (rKind, rStatus, rData)
    }

    /* Decode a 16-byte PTA1 reply header: magic "PTA1", then kind, status and body length,
     * each big-endian. Returns nil for a short or bad-magic header. Pure: unit-tested directly. */
    static func decodeReplyHeader(_ rh: [UInt8]) -> (kind: UInt32, status: UInt32, count: Int)? {
        guard rh.count == 16, rh[0] == 0x50 && rh[1] == 0x54 && rh[2] == 0x41 && rh[3] == 0x31 else { return nil }
        let kind = UInt32(rh[4]) << 24 | UInt32(rh[5]) << 16 | UInt32(rh[6]) << 8 | UInt32(rh[7])
        let status = UInt32(rh[8]) << 24 | UInt32(rh[9]) << 16 | UInt32(rh[10]) << 8 | UInt32(rh[11])
        let count = Int(UInt32(rh[12]) << 24 | UInt32(rh[13]) << 16 | UInt32(rh[14]) << 8 | UInt32(rh[15]))
        return (kind, status, count)
    }

    /* Op 0: ask the agent if it is alive and what it is doing. Returns the status text. */
    func status() -> String? {
        guard let r = transact(op: 0, body: [], seconds: timeoutSeconds) else { return nil }
        guard r.kind == 2, r.status == 0 else { return nil }
        return String(data: Data(r.data), encoding: .utf8)
    }

    /* Op 1: run a command in the guest as the logged-in user. argv[0] must be an absolute path.
     * Returns (output, exitStatus) or nil on protocol failure. Denied access (PTA_DENIED) and
     * cancellation (PTA_CANCELLED) surface as a nil result with an explanatory status line. */
    func command(argv: [String], seconds: Int = 10) -> (output: String, exitStatus: Int)? {
        guard !argv.isEmpty else { return nil }
        var body = [UInt8]()
        body.reserveCapacity(4096)
        var countBuf = [UInt8](repeating: 0, count: 4)
        countBuf[3] = UInt8(argv.count & 0xff)
        countBuf[2] = UInt8((argv.count >> 8) & 0xff)
        countBuf[1] = UInt8((argv.count >> 16) & 0xff)
        countBuf[0] = UInt8((argv.count >> 24) & 0xff)
        body.append(contentsOf: countBuf)
        for arg in argv {
            let ab = [UInt8](arg.utf8)
            guard ab.count < 0x10000000 else { return nil } // length must fit in 4 bytes
            var lenBuf = [UInt8](repeating: 0, count: 4)
            lenBuf[3] = UInt8(ab.count & 0xff)
            lenBuf[2] = UInt8((ab.count >> 8) & 0xff)
            lenBuf[1] = UInt8((ab.count >> 16) & 0xff)
            lenBuf[0] = UInt8((ab.count >> 24) & 0xff)
            body.append(contentsOf: lenBuf)
            body.append(contentsOf: ab)
        }
        guard let r = transact(op: 1, body: body, seconds: max(seconds, 1)) else { return nil }
        /* The guest answers kind 0 with output, kind 1 with an error message. */
        guard r.kind == 0 || r.kind == 1 else { return nil }
        let output = String(data: Data(r.data), encoding: .utf8) ?? ""
        let exitStatus = r.status == 0 ? 0 : 1
        return (output, exitStatus)
    }

    /* Op 3: set the guest's pasteboard to UTF-8 text (<= 1 MiB). */
    func clipboard(text: String, seconds: Int = 10) -> Bool {
        guard !text.isEmpty else { return false }
        let tb = [UInt8](text.utf8)
        guard tb.count <= 1024 * 1024 else { return false } // PTA_CLIP_MAX
        guard let r = transact(op: 3, body: tb, seconds: max(seconds, 1)) else { return false }
        return r.kind == 0 && r.status == 0
    }
}

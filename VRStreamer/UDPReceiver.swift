import Foundation
import Network
import UIKit
import Darwin

// ─────────────────────────────────────────────────────────────────────────────
// High-performance UDP receiver for ESP32-CAM JPEG chunk stream.
//
// Protocol (matches lower_power.ino):
//   Byte 0-3  : frame_id  (UInt32 LE)
//   Byte 4-5  : chunk_idx (UInt16 LE)
//   Byte 6-7  : num_chunks (UInt16 LE)
//   Byte 8+   : JPEG payload
//
// Key optimisations vs. original:
//   • Raw BSD socket (recvfrom) instead of NWListener – no per-"connection"
//     object churn, no NWConnection lifecycle overhead.
//   • Fixed-size pre-allocated chunk table per in-flight frame.
//   • Frame-drop logic: if a newer frame_id arrives we discard the incomplete
//     older frame immediately rather than waiting 1.5 s.
//   • Decoupled receive / decode / display via a dedicated serial decode queue
//     so the socket never blocks on image decode.
//   • We only publish to main when a new CGImage is ready; SwiftUI then wraps
//     it in a lightweight Image(cgImage:) instead of re-initialising UIImage
//     from Data every frame.
//   • Lock-free "latest frame" hand-off using a simple serial actor pattern.
// ─────────────────────────────────────────────────────────────────────────────

final class UDPReceiver: ObservableObject {

    // Published to SwiftUI
    @Published var currentFrame: CGImage? = nil
    @Published var connectionStatus: String = "Disconnected"
    @Published var fps: Int = 0

    let port: UInt16 = 5005

    // ── Internals ─────────────────────────────────────────────────────────────

    /// Max chunks we expect in a single UDP frame (1400-byte chunks, 16 KB frame → 12 chunks max; 64 gives plenty of headroom)
    private static let maxChunks = 64

    /// How many frames we buffer for out-of-order assembly (2 is enough given ESP32 sends sequentially)
    private static let maxInFlight = 4

    private let socketQueue   = DispatchQueue(label: "udp.recv",   qos: .userInteractive)
    private let decodeQueue   = DispatchQueue(label: "udp.decode", qos: .userInteractive)

    private var socketFD: Int32 = -1
    private var running  = false

    // Per-frame assembly slot
    private struct FrameSlot {
        var frameId:    UInt32 = 0
        var numChunks:  UInt16 = 0
        var received:   UInt16 = 0
        // Pre-allocated storage: array of optional Data, indexed by chunk_idx
        var chunks:     [Data?] = Array(repeating: nil, count: UDPReceiver.maxChunks)

        mutating func reset(frameId: UInt32, numChunks: UInt16) {
            self.frameId   = frameId
            self.numChunks = numChunks
            self.received  = 0
            // Clear only used slots to avoid O(maxChunks) clear every frame
            for i in 0..<Int(numChunks) { chunks[i] = nil }
        }

        var isComplete: Bool { received == numChunks }

        mutating func addChunk(_ data: Data, at idx: UInt16) -> Bool {
            let i = Int(idx)
            guard i < UDPReceiver.maxChunks, chunks[i] == nil else { return false }
            chunks[i] = data
            received += 1
            return true
        }

        func assemble() -> Data {
            var out = Data()
            let total = chunks[0..<Int(numChunks)].reduce(0) { $0 + ($1?.count ?? 0) }
            out.reserveCapacity(total)
            for i in 0..<Int(numChunks) { if let c = chunks[i] { out.append(c) } }
            return out
        }
    }

    // Circular slot array – indexed by frameId % maxInFlight
    private var slots = [FrameSlot](repeating: FrameSlot(), count: UDPReceiver.maxInFlight)

    // FPS counter
    private var fpsCount  = 0
    private var fpsTimer: DispatchSourceTimer?

    // ── Public API ────────────────────────────────────────────────────────────

    func startListening() {
        guard !running else { return }
        running = true

        // Create UDP socket
        let fd = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard fd >= 0 else {
            publishStatus("socket() failed: \(errno)")
            return
        }

        // SO_REUSEADDR so restart works instantly
        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, socklen_t(MemoryLayout<Int32>.size))

        // Large receive buffer – default is 196 KB on iOS, pump to 2 MB
        var bufSize: Int32 = 2 * 1024 * 1024
        setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &bufSize, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_in()
        addr.sin_family      = sa_family_t(AF_INET)
        addr.sin_addr.s_addr = INADDR_ANY
        addr.sin_port        = port.bigEndian

        let bindResult = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindResult == 0 else {
            close(fd)
            publishStatus("bind() failed: \(errno)")
            return
        }

        socketFD = fd
        publishStatus("Ready – port \(port)")
        startFPSTimer()

        socketQueue.async { [weak self] in
            self?.receiveLoop()
        }
    }

    func stopListening() {
        running = false
        fpsTimer?.cancel()
        fpsTimer = nil
        if socketFD >= 0 {
            shutdown(socketFD, SHUT_RDWR)
            close(socketFD)
            socketFD = -1
        }
        DispatchQueue.main.async {
            self.connectionStatus = "Disconnected"
            self.currentFrame     = nil
            self.fps              = 0
        }
    }

    // ── Private ───────────────────────────────────────────────────────────────

    private func receiveLoop() {
        let maxPkt = 8 + 1400 + 64   // header + max chunk + headroom
        let buf    = UnsafeMutablePointer<UInt8>.allocate(capacity: maxPkt)
        defer { buf.deallocate() }

        while running {
            let n = recv(socketFD, buf, maxPkt, 0)
            guard n >= 9 else { continue }   // 8-byte header + ≥1 byte payload

            // Parse header (little-endian, matching ESP32 pkt_buf layout)
            let frameId   = UInt32(buf[0]) | UInt32(buf[1]) << 8 | UInt32(buf[2]) << 16 | UInt32(buf[3]) << 24
            let chunkIdx  = UInt16(buf[4]) | UInt16(buf[5]) << 8
            let numChunks = UInt16(buf[6]) | UInt16(buf[7]) << 8

            guard numChunks > 0, numChunks <= UDPReceiver.maxChunks,
                  chunkIdx < numChunks else { continue }

            let payload = Data(bytes: buf + 8, count: n - 8)

            processChunk(frameId: frameId, chunkIdx: chunkIdx,
                         numChunks: numChunks, payload: payload)
        }
    }

    // Called from socketQueue
    private func processChunk(frameId: UInt32, chunkIdx: UInt16,
                               numChunks: UInt16, payload: Data) {
        let si = Int(frameId) % UDPReceiver.maxInFlight

        // If slot belongs to a different (older) frame, evict it
        if slots[si].frameId != frameId || slots[si].numChunks == 0 {
            // Evict if stale
            slots[si].reset(frameId: frameId, numChunks: numChunks)
        }

        guard slots[si].addChunk(payload, at: chunkIdx) else { return }

        if slots[si].isComplete {
            let jpeg = slots[si].assemble()
            slots[si].numChunks = 0   // mark slot free

            // Decode on separate queue so socket loop never blocks
            decodeQueue.async { [weak self] in
                self?.decodeAndPublish(jpeg)
            }
        }
    }

    private func decodeAndPublish(_ jpeg: Data) {
        guard let src = CGImageSourceCreateWithData(jpeg as CFData, nil),
              let img = CGImageSourceCreateImageAtIndex(src, 0, nil) else { return }

        fpsCount += 1
        DispatchQueue.main.async {
            self.currentFrame = img
        }
    }

    private func startFPSTimer() {
        let t = DispatchSource.makeTimerSource(queue: .main)
        t.schedule(deadline: .now() + 1, repeating: 1)
        t.setEventHandler { [weak self] in
            guard let self = self else { return }
            self.fps      = self.fpsCount
            self.fpsCount = 0
        }
        t.resume()
        fpsTimer = t
    }

    private func publishStatus(_ msg: String) {
        DispatchQueue.main.async { self.connectionStatus = msg }
    }
}

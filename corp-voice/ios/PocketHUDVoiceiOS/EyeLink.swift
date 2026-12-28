import Foundation
import Darwin
import Network
import CoreVideo
import QuartzCore

struct EyeRoute: Equatable {
    let device: String
    let lane: Int

    // Reading the address list does not turn the camera on or send any traffic.
    static func attached() -> [EyeRoute] {
        var first: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&first) == 0, let first else { return [] }
        defer { freeifaddrs(first) }
        var results: [EyeRoute] = []
        var next: UnsafeMutablePointer<ifaddrs>? = first
        while let ptr = next {
            let iface = ptr.pointee
            next = iface.ifa_next
            guard let addr = iface.ifa_addr, addr.pointee.sa_family == AF_INET,
                  (Int32(iface.ifa_flags) & IFF_UP) != 0 else { continue }
            let name = String(cString: iface.ifa_name)
            guard name.hasPrefix("en"), name.dropFirst(2).allSatisfy({ $0.isNumber }) else { continue }
            let ip = addr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) {
                UInt32(bigEndian: $0.pointee.sin_addr.s_addr)
            }
            if ip == 0xa9fe020a || ip == 0xa9fe010a {
                results.append(EyeRoute(device:name, lane:Int((ip >> 8) & 255)))
            }
        }
        return results.sorted { $0.lane > $1.lane }
    }

    func connect(_ port: UInt16) throws -> NWConnection {
        let host = NWEndpoint.Host("169.254.\(lane).1%\(device)")
        guard let bound = host.interface, bound.name == device, bound.type == .wiredEthernet,
              let targetPort = NWEndpoint.Port(rawValue: port) else { throw EyeError.offline }
        let params = NWParameters.tcp
        params.requiredInterface = bound
        params.prohibitedInterfaceTypes = [.wifi, .cellular]
        params.preferNoProxies = true
        return NWConnection(host:host, port:targetPort, using:params)
    }
}

// Only created after a deliberate capture gesture. All mutable state is confined
// to the recorder's serial queue. Each connection has its own framing buffer.
final class EyeLink {
    private let queue: DispatchQueue
    private var video: NWConnection?
    private var control: NWConnection?
    private let decoder = EyeDecoder()
    private var videoWire = EyeWire()
    private var controlWire = EyeWire()
    private var started = false
    private var closing = false
    private var stopCompletion: (() -> Void)?
    var onFrame: ((CVPixelBuffer, TimeInterval) -> Void)?
    var failed: (() -> Void)?

    init(queue: DispatchQueue) { self.queue = queue }

    func open(_ route: EyeRoute) throws {
        let incoming = try route.connect(52995)
        let commands = try route.connect(52999)
        video = incoming
        control = commands
        watch(incoming, videoPort: true)
        watch(commands, videoPort: false)
        incoming.start(queue: queue)
    }

    private func watch(_ c: NWConnection, videoPort: Bool) {
        c.stateUpdateHandler = { [weak self, weak c] state in
            guard let self, let c else { return }
            switch state {
            case .ready:
                guard !self.closing else { return }
                self.receive(c, videoPort:videoPort)
                if videoPort {
                    self.control?.start(queue:self.queue)
                } else {
                    self.started = true
                    c.send(content: EyeWire.command(start:true, sequence:1), completion: .contentProcessed { [weak self] err in
                        if err != nil { self?.failed?() }
                    })
                }
            case .failed, .cancelled:
                if self.closing {
                    if !videoPort { self.finishStop() }
                } else { self.failed?() }
            default: break
            }
        }
    }

    private func receive(_ c: NWConnection, videoPort: Bool) {
        c.receive(minimumIncompleteLength:1, maximumLength:65536) { [weak self, weak c] data, _, ended, error in
            guard let self, let c, !videoPort || !self.closing else { return }
            do {
                if let data, !data.isEmpty {
                    if videoPort {
                        try self.videoWire.read(data) { kind, body in
                            guard kind == 0x2785, self.started, !self.closing else { return }
                            try self.decoder.decode(body) { pixel in self.onFrame?(pixel, CACurrentMediaTime()) }
                        }
                    } else {
                        try self.controlWire.read(data) { kind, body in
                            // Unsolicited 0x278a messages may precede a stop acknowledgement.
                            if self.closing && kind == 0x2782 && body.suffix(2) == Data([0x22,0]) {
                                self.finishStop()
                            }
                        }
                    }
                }
                guard !ended, error == nil else { throw EyeError.offline }
                if videoPort ? !self.closing : self.control != nil { self.receive(c, videoPort:videoPort) }
            } catch {
                if self.closing { self.finishStop() } else { self.failed?() }
            }
        }
    }

    func stop(_ done: @escaping () -> Void) {
        guard !closing else { return }
        closing = true
        stopCompletion = done
        failed = nil
        onFrame = nil
        guard started, let control else { finishStop(); return }
        control.send(content:EyeWire.command(start:false, sequence:2), completion:.contentProcessed { [weak self] err in
            if err != nil { self?.finishStop() }
        })
        // Keep the link alive while the firmware acknowledges stop.
        queue.asyncAfter(deadline:.now()+0.35) { [self] in finishStop() }
    }

    private func finishStop() {
        video?.stateUpdateHandler = nil
        control?.stateUpdateHandler = nil
        video?.cancel()
        control?.cancel()
        video = nil
        control = nil
        let done = stopCompletion
        stopCompletion = nil
        done?()
    }
}

import Foundation
import Network

/// The remote door's listener (docs/remote.md section 2): the Mac's loopback address only, one request per
/// connection, a few connections at once, and a limit on how long a caller may take to send its request. What a
/// request is answered with is the handler's to say; a request that is not one is refused here and never reaches it.
public final class RemoteServer: @unchecked Sendable {
    public typealias Handler = @Sendable (RemoteRequest) async -> RemoteResponse

    public struct Failure: Error, CustomStringConvertible {
        public var description: String { "the remote door could not start listening on this Mac" }
    }

    public static let maximumConnections = 16
    /// How long a caller has to send its whole request, in seconds.
    public static let patience: TimeInterval = 30

    private let listener: NWListener
    private let queue = DispatchQueue(label: "sprava.remote")
    private let handler: Handler
    private let patience: TimeInterval
    /// Told the status of each request refused before the handler, for a count in the log. On the server's queue.
    private let refused: @Sendable (Int) -> Void
    // On `queue`.
    private var open = 0
    public private(set) var port: UInt16 = 0

    /// Starts listening on the loopback address, on `port` or on a free one when it is 0, and returns once it does.
    public init(port: UInt16 = 0, patience: TimeInterval = RemoteServer.patience, refused: @escaping @Sendable (Int) -> Void = { _ in },
                handler: @escaping Handler) throws {
        self.handler = handler; self.patience = patience; self.refused = refused
        let parameters = NWParameters.tcp
        parameters.allowLocalEndpointReuse = true
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: port == 0 ? .any : NWEndpoint.Port(rawValue: port)!)
        guard let listener = try? NWListener(using: parameters) else { throw Failure() }
        self.listener = listener
        let ready = DispatchSemaphore(value: 0)
        final class Box: @unchecked Sendable { var failed = false }
        let box = Box()
        listener.stateUpdateHandler = { state in
            switch state {
            case .ready: ready.signal()
            case .failed: box.failed = true; ready.signal()
            default: break
            }
        }
        listener.newConnectionHandler = { [weak self] connection in self?.accept(connection) }
        listener.start(queue: queue)
        guard ready.wait(timeout: .now() + 5) == .success, !box.failed, let bound = listener.port?.rawValue else {
            listener.cancel()
            throw Failure()
        }
        self.port = bound
    }

    public func stop() { listener.cancel() }

    /// How many connections hold a place now.
    var openConnections: Int { queue.sync { open } }

    /// One connection's state, used only on the server's queue.
    private final class Call: @unchecked Sendable {
        let connection: NWConnection
        var received = Data()
        var settled = false   // a request was read, or the call was refused: nothing more is read from it
        var closed = false
        init(_ connection: NWConnection) { self.connection = connection }
    }

    private func accept(_ connection: NWConnection) {
        // Past the limit a caller is turned away at once: nothing of it is read or kept.
        guard open < Self.maximumConnections else { connection.cancel(); refused(503); return }
        open += 1
        let call = Call(connection)
        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .failed, .cancelled: self?.close(call)
            default: break
            }
        }
        connection.start(queue: queue)
        queue.asyncAfter(deadline: .now() + patience) { [weak self] in
            guard let self, !call.settled, !call.closed else { return }
            self.refuse(call, 408)
        }
        read(call)
    }

    private func read(_ call: Call) {
        call.connection.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [weak self] data, _, complete, error in
            guard let self, !call.settled, !call.closed else { return }
            if let data { call.received.append(data) }
            switch RemoteHTTP.parse(call.received) {
            case .refused(let status):
                self.refuse(call, status)
            case .request(let request):
                call.settled = true
                call.received = Data()
                let handler = self.handler
                Task { [weak self] in
                    let response = await handler(request)
                    self?.queue.async { self?.answer(call, response) }
                }
            case .incomplete:
                if complete || error != nil { self.close(call) } else { self.read(call) }
            }
        }
    }

    private func refuse(_ call: Call, _ status: Int) {
        call.settled = true
        call.received = Data()
        refused(status)
        answer(call, .refusal(status))
    }

    private func answer(_ call: Call, _ response: RemoteResponse) {
        guard !call.closed else { return }
        call.connection.send(content: RemoteHTTP.encode(response), completion: .contentProcessed { [weak self] _ in
            self?.queue.async { self?.close(call) }
        })
    }

    private func close(_ call: Call) {
        guard !call.closed else { return }
        call.closed = true
        open -= 1
        call.connection.stateUpdateHandler = nil
        call.connection.cancel()
    }
}

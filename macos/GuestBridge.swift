import Foundation
import CryptoKit
import Network

// A JSON object decoded from immutable connection data.
private struct GuestMessage:@unchecked Sendable {
    let header:[String:Any]
}

// Owned by one connection's serial receive queue. Keeping the accumulator in
// this reference avoids copying all preceding chunks on every recursive read.
private final class GuestReadBuffer:@unchecked Sendable {
    let count:Int
    var bytes=Data()
    init(_ count:Int){self.count=count;bytes.reserveCapacity(count)}
}

final class GuestConnection: @unchecked Sendable {
    let id = UUID()
    private let connection: NWConnection
    private let queue = DispatchQueue(label: "perpendicular.guest.connection")
    private let packet: @MainActor @Sendable (UUID, [String:Any]) -> Void
    private let ended: @MainActor @Sendable (UUID) -> Void
    private var closed = false
    private var helloSeen=false
    private var authorized=false

    init(_ connection: NWConnection,
         packet: @escaping @MainActor @Sendable (UUID, [String:Any]) -> Void,
         ended: @escaping @MainActor @Sendable (UUID) -> Void) {
        self.connection = connection; self.packet = packet; self.ended = ended
        connection.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready: self.readHeader()
            case .failed, .cancelled: self.finish()
            default: break
            }
        }
        connection.start(queue: queue)
    }
    func cancel() { connection.cancel() }
    func authorize(){
        queue.async{[weak self] in
            guard let self,!self.authorized else{return}
            self.authorized=true;self.readHeader()
        }
    }
    private func finish() {
        guard !closed else { return }; closed = true
        Task { @MainActor [self] in ended(id) }
    }
    func send(_ header: [String: Any]) {
        let limit=header["operation"] as? String == "desktop_clipboard" ? 1_048_576:16384
        guard let bytes = try? JSONSerialization.data(withJSONObject: header), bytes.count <= limit else { return }
        var length = UInt32(bytes.count).littleEndian
        var message = withUnsafeBytes(of: &length) { Data($0) }; message.append(bytes)
        connection.send(content: message, completion: .contentProcessed { [weak self] error in
            if error != nil { self?.connection.cancel() }
        })
    }
    private func read(_ count:Int,completion:@escaping @Sendable (Data)->Void){
        read(GuestReadBuffer(count),completion:completion)
    }
    private func read(_ buffer:GuestReadBuffer,completion:@escaping @Sendable (Data)->Void){
        let remaining=buffer.count-buffer.bytes.count
        connection.receive(minimumIncompleteLength:min(remaining,65536),maximumLength:min(remaining,65536)) { [weak self] data, _, complete, error in
            guard let self else { return }
            guard error == nil,let data,!data.isEmpty,data.count<=remaining else { self.connection.cancel(); return }
            buffer.bytes.append(data)
            if buffer.bytes.count == buffer.count {completion(buffer.bytes)}
            else if !complete {self.read(buffer,completion:completion)}
            else { self.connection.cancel() }
        }
    }
    private func readHeader() {
        read(4) { [weak self] bytes in
            guard let self else { return }
            let count = bytes.withUnsafeBytes { UInt32(littleEndian: $0.loadUnaligned(as: UInt32.self)) }
            guard count > 0, count <= 1_048_576 else { self.connection.cancel(); return }
            self.read(Int(count)) { [weak self] bytes in
                guard let self, let object = try? JSONSerialization.jsonObject(with: bytes) as? [String: Any],
                      let kind = object["type"] as? String else { self?.connection.cancel(); return }
                if !self.helloSeen {
                    guard kind == "hello" else{self.connection.cancel();return}
                    self.helloSeen=true
                }else if kind == "hello" || kind == "frame" {
                    self.connection.cancel();return
                }
                // Pause after the hello until the main actor authorizes it.
                let message=GuestMessage(header:object)
                Task { @MainActor [self] in self.packet(self.id,message.header) }
                if kind != "hello" {self.readHeader()}
            }
        }
    }
}

@MainActor
final class GuestBridge {
    private let listener: NWListener
    private let token: String
    private var clients: [UUID:GuestConnection] = [:]
    private var active: UUID?
    private var timer: Timer?
    private var lastPacket = Date.distantPast
    private var serial = 0
    private var replies: [Int:(Result<[String:Any],Error>) -> Void] = [:]
    private var sentAt:[Int:Double]=[:]
    private(set) var lastRoundTripMilliseconds=0.0
    var onPacket: (([String:Any]) -> Void)?
    var onConnection: ((Bool) -> Void)?
    var connected: Bool {active != nil}
    private(set) var desktopCursorAvailable=false

    init(port:UInt16,token:String) throws {
        self.token=token
        let tcp=NWProtocolTCP.Options();tcp.noDelay=true
        let parameters=NWParameters(tls:nil,tcp:tcp)
        parameters.requiredLocalEndpoint = .hostPort(host:"127.0.0.1",port:NWEndpoint.Port(rawValue:port)!)
        listener=try NWListener(using:parameters)
        listener.newConnectionHandler = { [weak self] incoming in
            Task { @MainActor in self?.accept(incoming) }
        }
        listener.start(queue:DispatchQueue(label:"perpendicular.guest.listener"))
        timer=Timer.scheduledTimer(withTimeInterval:2,repeats:true) { [weak self] _ in
            Task { @MainActor in self?.heartbeat() }
        }
    }
    private func accept(_ incoming: NWConnection) {
        guard clients.count < 4 else { incoming.cancel(); return }
        let client=GuestConnection(incoming,packet:{ [weak self] in self?.receive($0,$1) },ended:{ [weak self] in self?.disconnected($0) })
        clients[client.id]=client
        Task { @MainActor [weak self] in
            try? await Task.sleep(for:.seconds(5))
            guard let self, self.active != client.id else { return }
            self.clients.removeValue(forKey:client.id)?.cancel()
        }
    }
    private func receive(_ id:UUID,_ h:[String:Any]) {
        guard clients[id] != nil else{return}
        if h["type"] as? String == "hello" {
            guard h["protocol"] as? Int == 1, h["token"] as? String == token,
                  let session=h["session"] as? Int,session>0,let sid=h["sid"] as? String,sid.hasPrefix("S-1-"),
                  let epoch=h["epoch"] as? String,epoch.utf8.count<=128,
                  h["role"] == nil || h["role"] as? String == "control" else {clients[id]?.cancel();return}
            if let previous=active,previous != id {
                clients.removeValue(forKey:previous)?.cancel()
                failPending("Windows reconnected.")
            }
            clients[id]?.authorize()
            desktopCursorAvailable=(h["capabilities"] as? [String:Any])?["desktopCursor"] as? Bool == true
            active=id;lastPacket=Date();onConnection?(true)
        }
        guard active==id else { return }
        lastPacket=Date()
        if h["type"] as? String == "reply", let request=h["request"] as? Int, let reply=replies.removeValue(forKey:request) {
            if let started=sentAt.removeValue(forKey:request){lastRoundTripMilliseconds=(ProcessInfo.processInfo.systemUptime-started)*1000}
            if h["ok"] as? Bool == true { reply(.success(["value":h["result"] ?? [:]])) }
            else { reply(.failure(NSError(domain:"Guest",code:1,userInfo:[NSLocalizedDescriptionKey:h["message"] as? String ?? "Windows could not complete this request."]))) }
        }
        onPacket?(h)
    }
    private func failPending(_ message:String){
        let pending=replies;replies.removeAll();sentAt.removeAll()
        let error=NSError(domain:"Guest",code:2,userInfo:[NSLocalizedDescriptionKey:message])
        for reply in pending.values {reply(.failure(error))}
    }
    func disconnect(){
        let previous=Array(clients.values)
        if let active {disconnected(active)}
        clients.removeAll()
        for client in previous {client.cancel()}
    }
    private func disconnected(_ id:UUID) {
        clients.removeValue(forKey:id)
        guard active==id else{return}
        active=nil;desktopCursorAvailable=false
        failPending("Windows disconnected.")
        onConnection?(false)
    }
    private func heartbeat() {
        guard let id=active else { return }
        if Date().timeIntervalSince(lastPacket)>8 { clients[id]?.cancel(); return }
        clients[id]?.send(["operation":"heartbeat"])
    }
    func desktopCursorLease(_ lease:String,active:Bool){
        guard desktopCursorAvailable,let id=self.active else{return}
        clients[id]?.send(["operation":"desktop_cursor","lease":lease,"active":active])
    }
    func command(_ operation:String,_ values:[String:Any]=[:], timeout:Duration = .seconds(12), completion:((Result<[String:Any],Error>)->Void)?=nil) {
        guard let id=active, let client=clients[id] else {
            completion?(.failure(NSError(domain:"Guest",code:2,userInfo:[NSLocalizedDescriptionKey:"Windows is not connected."])));return
        }
        serial+=1;let request=serial
        var header=values;header["operation"]=operation;header["request"]=request
        if let completion {
            guard replies.count<32 else { completion(.failure(NSError(domain:"Guest",code:3,userInfo:[NSLocalizedDescriptionKey:"Windows is busy."])));return }
            replies[request]=completion
            sentAt[request]=ProcessInfo.processInfo.systemUptime
            Task { @MainActor [weak self] in
                try? await Task.sleep(for:timeout)
                self?.sentAt.removeValue(forKey:request)
                self?.replies.removeValue(forKey:request)?(.failure(NSError(domain:"Guest",code:4,userInfo:[NSLocalizedDescriptionKey:"Windows took too long to respond."])))
            }
        }
        client.send(header)
    }
}

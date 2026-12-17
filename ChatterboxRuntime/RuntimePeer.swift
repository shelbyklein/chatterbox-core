import Foundation
import Darwin

final class RuntimePeer: @unchecked Sendable {
    let fd:Int32
    var isTrustedUI:Bool
    let id=UUID()
    private let writes=DispatchQueue(label:"chatterboxd.peer.write")
    private let lock=NSLock()
    private var closed=false
    private var pendingBytes=0
    init(fd:Int32,trustedUI:Bool=false){self.fd=fd;isTrustedUI=trustedUI}

    static func encode(_ reply:RuntimeReply) -> Data? {
        let e=JSONEncoder();e.dateEncodingStrategy = .iso8601
        guard var data=try? e.encode(reply) else{return nil}
        data.append(10)
        return data
    }

    func send(_ reply:RuntimeReply){
        guard let bytes=Self.encode(reply) else{return}
        sendEncoded(bytes)
    }

    func sendEncoded(_ bytes:Data){
        lock.lock()
        guard !closed else {lock.unlock();return}
        pendingBytes += bytes.count
        if pendingBytes>8*1024*1024 {lock.unlock();stop();return}
        lock.unlock()
        writes.async { [self] in
            bytes.withUnsafeBytes { raw in
                var offset=0
                while offset<raw.count {
                    let n=Darwin.write(fd,raw.baseAddress!.advanced(by:offset),raw.count-offset)
                    if n<0,errno==EINTR {continue}
                    guard n>0 else {stop();break};offset += n
                }
            }
            lock.lock();pendingBytes -= bytes.count;lock.unlock()
        }
    }
    func stop(){lock.lock();if !closed {closed=true;shutdown(fd,SHUT_RDWR)};lock.unlock()}
    deinit {Darwin.close(fd)}
}

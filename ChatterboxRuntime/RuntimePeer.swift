import Foundation
import Darwin

final class RuntimePeer: @unchecked Sendable {
    let fd:Int32
    let isTrustedUI:Bool
    let id=UUID()
    private let writes=DispatchQueue(label:"chatterboxd.peer.write")
    private let lock=NSLock()
    private var closed=false
    private var pendingBytes=0
    init(fd:Int32,trustedUI:Bool){self.fd=fd;isTrustedUI=trustedUI}
    func send(_ reply:RuntimeReply){
        let e=JSONEncoder();e.dateEncodingStrategy = .iso8601
        guard var data=try? e.encode(reply) else{return};data.append(10)
        lock.lock()
        guard !closed else {lock.unlock();return}
        pendingBytes += data.count
        if pendingBytes>8*1024*1024 {lock.unlock();stop();return}
        lock.unlock()
        let bytes=data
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

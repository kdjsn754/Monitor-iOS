import Foundation
import Darwin
import SSH2

/// Small libssh2 wrapper. NMSSH's CFSocket connection path does not work
/// reliably on current iOS releases, so this uses a normal BSD socket and
/// libssh2 directly. Every operation runs on the same private queue.
///
/// `@unchecked Sendable`（v3.3.8）：`probe()` / `interrupt()` 会被 `AppModel`
/// 从任务组里并发调用，而所有可变状态要么在本类的串行 `queue` 上、要么在
/// `stateLock` 后面，可以安全跨线程引用。
final class SSHService: @unchecked Sendable {
    private let queue = DispatchQueue(label: "com.catmint.openwrtmonitor.ssh")
    private var session: OpaquePointer?
    private var socketFD: Int32 = -1

    // 取消标记必须能在连接过程中被外部读到，所以用锁保护、不跟 queue 绑在一起：
    // 连接时 queue 是被占住的，投进来的 block 排队执行等于永远轮不到。
    private let stateLock = NSLock()
    private var cancelledFlag = false
    private var pendingFD: Int32 = -1

    /// 主动中止正在进行的连接。
    ///
    /// 置取消标记让阻塞点自己退出，同时 shutdown 掉正在握手的 socket，
    /// 这样卡在 `connect()`/`libssh2_session_handshake` 里也能立刻返回。
    func cancelAttempt() {
        stateLock.lock()
        cancelledFlag = true
        let fd = pendingFD
        stateLock.unlock()
        if fd >= 0 {
            Darwin.shutdown(fd, SHUT_RDWR)
        }
    }

    private var isCancelled: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return cancelledFlag
    }

    private func setPendingFD(_ fd: Int32) {
        stateLock.lock()
        pendingFD = fd
        stateLock.unlock()
    }

    /// `socketFD` 也走锁：`interrupt()` 要从别的线程读它。
    private func setSocketFD(_ fd: Int32) {
        stateLock.lock()
        socketFD = fd
        stateLock.unlock()
    }

    /// 打断当前会话上正在阻塞的读写（v3.3.8）。
    ///
    /// 回前台重连前必须先调它：上一次采集可能正卡在 `channel_read` 里（socket 读超时
    /// 10 秒，外层还有 EAGAIN 的重试窗口），而所有 SSH 操作都排在**同一条串行队列**上。
    /// 不打断的话，`connect` 的 block 就排在它后面，界面白转十几秒——用户看到的
    /// 就是「切回来要等很久」。
    ///
    /// 只 shutdown 不 close：fd 统一由 `closeLocked()` 关掉，免得这里关掉之后
    /// 号码被系统复用，后面的 `shutdown` 误伤别人的 socket。
    func interrupt() {
        stateLock.lock()
        let fd = socketFD
        stateLock.unlock()
        if fd >= 0 {
            Darwin.shutdown(fd, SHUT_RDWR)
        }
    }

    private static let libssh2Ready: Int32 = libssh2_init(0)

    func connect(host: String, port: Int, user: String, password: String,
                 timeout: TimeInterval = 8) async throws {
        // 取消标记在派发之前就清掉：万一用户点「停止」比队列排到还早，
        // 清标记不能把它一起抹掉（放在队列 block 里就有这个时间窗）。
        stateLock.lock()
        cancelledFlag = false
        pendingFD = -1
        stateLock.unlock()

        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            queue.async {
                self.closeLocked()
                _ = Self.libssh2Ready

                do {
                    try self.handshakeLocked(host: host, port: port, user: user,
                                             password: password, timeout: timeout)
                    continuation.resume()
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    /// 建 socket → 握手 → 认证。整个过程都是可中止的。
    private func handshakeLocked(host: String, port: Int, user: String,
                                 password: String, timeout: TimeInterval) throws {
        let fd = try openSocket(host: host, port: port, timeout: timeout)
        var adopted = false
        defer {
            setPendingFD(-1)
            if !adopted { Darwin.close(fd) }
        }

        guard let ssh = libssh2_session_init_ex(nil, nil, nil, nil) else {
            throw AppError.message("libssh2 初始化失败")
        }
        var sessionFreed = false
        defer { if !sessionFreed { libssh2_session_free(ssh) } }
        libssh2_session_set_blocking(ssh, 1)

        if isCancelled { throw AppError.cancelled }
        guard libssh2_session_handshake(ssh, fd) == 0 else {
            // 被 shutdown 打断时握手也会失败，别报成「握手失败」误导用户。
            if isCancelled { throw AppError.cancelled }
            throw AppError.message("SSH 握手失败：\(Self.lastError(ssh))")
        }

        if isCancelled { throw AppError.cancelled }
        let authResult = user.withCString { userPointer in
            password.withCString { passwordPointer in
                libssh2_userauth_password_ex(
                    ssh,
                    userPointer,
                    UInt32(user.utf8.count),
                    passwordPointer,
                    UInt32(password.utf8.count),
                    nil
                )
            }
        }
        guard authResult == 0 else {
            let message = Self.lastError(ssh)
            "auth failed".withCString { description in
                "".withCString { language in
                    libssh2_session_disconnect_ex(ssh, 11, description, language)
                }
            }
            if isCancelled { throw AppError.cancelled }
            throw AppError.message("SSH 密码认证失败：\(message)")
        }
        if isCancelled { throw AppError.cancelled }

        self.session = ssh
        setSocketFD(fd)
        sessionFreed = true
        adopted = true
    }

    /// 非阻塞 connect + poll 自己控时（支持 IPv4 / IPv6 / 主机名解析）。
    ///
    /// 阻塞式 `connect()` 在目标不在同一网段时不会按 SO_SNDTIMEO 返回，
    /// 而要等内核把 SYN 重试完（约 75 秒）——界面就一直卡在「正在连接」。
    /// 这里改成 `getaddrinfo` 解析全部候选地址，逐个做 200ms 切片轮询，超时可控，
    /// 中途还能被 cancelAttempt() 打断。
    private func openSocket(host: String, port: Int, timeout: TimeInterval) throws -> Int32 {
        let trimmedHost = host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedHost.isEmpty else {
            throw AppError.message("路由器地址不能为空")
        }

        var hints = addrinfo()
        hints.ai_family = AF_UNSPEC
        hints.ai_socktype = SOCK_STREAM

        var resultList: UnsafeMutablePointer<addrinfo>?
        let gaiCode = trimmedHost.withCString { hostPtr in
            String(port).withCString { portPtr in
                getaddrinfo(hostPtr, portPtr, &hints, &resultList)
            }
        }
        guard gaiCode == 0, let firstAddr = resultList else {
            let reason = gaiCode != 0 ? String(cString: gai_strerror(gaiCode)) : "无可用地址"
            throw AppError.message("无法解析路由器地址「\(trimmedHost)」：\(reason)")
        }
        defer { freeaddrinfo(firstAddr) }

        let deadline = Date().addingTimeInterval(timeout)
        var lastError: Error = AppError.message("无法建立到「\(trimmedHost)」的 TCP 连接")

        var cursor: UnsafeMutablePointer<addrinfo>? = firstAddr
        while let current = cursor {
            cursor = current.pointee.ai_next
            if isCancelled { throw AppError.cancelled }

            let info = current.pointee
            let fd = socket(info.ai_family, info.ai_socktype, info.ai_protocol)
            guard fd >= 0 else {
                let code = errno
                lastError = AppError.message("无法创建 TCP socket（errno \(code)）")
                continue
            }

            func closeAttempt(_ error: Error) -> Error {
                setPendingFD(-1)
                Darwin.close(fd)
                return error
            }

            var noSigPipe: Int32 = 1
            setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
            setSocketTimeouts(fd, seconds: 10)

            let flags = fcntl(fd, F_GETFL, 0)
            let baseFlags = flags < 0 ? Int32(0) : flags
            _ = fcntl(fd, F_SETFL, baseFlags | O_NONBLOCK)
            setPendingFD(fd)

            let result = Darwin.connect(fd, info.ai_addr, info.ai_addrlen)
            if result == 0 {
                _ = fcntl(fd, F_SETFL, baseFlags)
                return fd
            }

            let code = errno
            if isCancelled {
                throw closeAttempt(AppError.cancelled)
            }
            guard code == EINPROGRESS || code == EALREADY else {
                lastError = closeAttempt(AppError.message(
                    "TCP 连接失败：\(String(cString: strerror(code)))（errno \(code)）"
                ))
                continue
            }

            var connected = false
            var candidateError: Error?
            while !connected {
                if isCancelled {
                    throw closeAttempt(AppError.cancelled)
                }
                if Date() >= deadline {
                    candidateError = AppError.message(
                        "连接超时：\(Int(timeout)) 秒内路由器没有响应，请确认手机和路由器在同一网段。"
                    )
                    break
                }
                let sliceMs = max(20, min(200, Int32(deadline.timeIntervalSinceNow * 1000)))
                var descriptor = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
                let ready = poll(&descriptor, 1, sliceMs)
                if ready > 0 {
                    var socketError: Int32 = 0
                    var length = socklen_t(MemoryLayout<Int32>.size)
                    getsockopt(fd, SOL_SOCKET, SO_ERROR, &socketError, &length)
                    if socketError != 0 {
                        candidateError = AppError.message(
                            "TCP 连接失败：\(String(cString: strerror(socketError)))"
                        )
                        break
                    }
                    connected = true
                } else if ready == 0 {
                    if Date() >= deadline {
                        candidateError = AppError.message(
                            "连接超时：\(Int(timeout)) 秒内路由器没有响应，请确认手机和路由器在同一网段。"
                        )
                        break
                    }
                } else {
                    let pollErr = errno
                    if pollErr == EINTR { continue }
                    candidateError = AppError.message(
                        "TCP 连接失败：\(String(cString: strerror(pollErr)))（errno \(pollErr)）"
                    )
                    break
                }
            }

            if connected {
                // 恢复阻塞模式，后续 libssh2 读写靠 SO_RCVTIMEO 控时。
                _ = fcntl(fd, F_SETFL, baseFlags)
                return fd
            } else {
                lastError = closeAttempt(candidateError ?? lastError)
            }
        }

        throw lastError
    }

    /// 改 socket 的收发超时。`probe()` 用它把等待压到零点几秒，探完再恢复成 10 秒。
    private func setSocketTimeouts(_ fd: Int32, seconds: TimeInterval) {
        let whole = Int(seconds)
        var value = timeval(tv_sec: whole,
                            tv_usec: Int32((seconds - Double(whole)) * 1_000_000))
        let size = socklen_t(MemoryLayout<timeval>.size)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &value, size)
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &value, size)
    }

    /// 探一下旧会话还在不在（v3.3.8，回前台复用会话用）。
    ///
    /// 只做两步，任何一步不成就返回 false，让调用方去走完整重连：
    /// ① `getsockopt(SO_ERROR)`：内核要是已经收到过这条连接的死讯（对端 RST、
    ///    网卡已经换掉），这里立刻就能知道，一个字节都不用发、不用等超时；
    /// ② 用 0.45 秒的 socket 超时发一句 `echo -n 1`，答上来才算活着。
    ///
    /// ⚠️ 它本身**不是**「一定能返回」的：libssh2 在阻塞模式下等 socket 用的是
    /// poll/select，不受 SO_RCVTIMEO 约束。所以调用方必须自己加墙钟兜底
    /// （见 `AppModel.probeSessionAlive` 的 0.8 秒竞速 + `interrupt()`）。
    func probe(timeout: TimeInterval = 0.45) async -> Bool {
        await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            queue.async {
                guard self.session != nil, self.socketFD >= 0 else {
                    continuation.resume(returning: false)
                    return
                }
                let fd = self.socketFD
                var socketError: Int32 = 0
                var length = socklen_t(MemoryLayout<Int32>.size)
                getsockopt(fd, SOL_SOCKET, SO_ERROR, &socketError, &length)
                if socketError != 0 {
                    continuation.resume(returning: false)
                    return
                }
                self.setSocketTimeouts(fd, seconds: timeout)
                defer {
                    // 探针期间 socket 已经被换掉的话就别再动新 socket 的超时。
                    if self.socketFD == fd { self.setSocketTimeouts(fd, seconds: 10) }
                }
                let echoed = (try? self.executeLocked("echo -n 1",
                                                      timeout: timeout,
                                                      floor: timeout)) ?? ""
                continuation.resume(returning: echoed.contains("1"))
            }
        }
    }

    /// 跑一条命令，把它的标准输出整段读回来。
    ///
    /// `timeout` 是**整条命令**的读超时（默认 30 秒）：读不到数据时按 EAGAIN
    /// 退避重试，超过这个时间就报「读取 SSH 输出超时」。订阅下载那种要 curl
    /// 几十秒的命令得自己把值放大，否则界面只会看到一条超时错误。
    func execute(_ command: String, timeout: TimeInterval = 30) async throws -> String {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<String, Error>) in
            queue.async {
                do {
                    continuation.resume(returning: try self.executeLocked(command, timeout: timeout))
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    /// 流式执行命令：每收到完整一行就实时回调 `onLine`，同时返回全部输出。
    func executeStreaming(
        _ command: String,
        timeout: TimeInterval = 90,
        onLine: @escaping @Sendable (String) -> Void
    ) async throws -> String {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<String, Error>) in
            queue.async {
                do {
                    let result = try self.executeStreamingLocked(command, timeout: timeout, onLine: onLine)
                    continuation.resume(returning: result)
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    /// 执行命令并返回原始二进制 stdout（不走 UTF-8 解码，也不做 base64 膨胀）。
    func executeData(
        _ command: String,
        timeout: TimeInterval = 60,
        onProgress: (@Sendable (Int64) -> Void)? = nil
    ) async throws -> Data {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Data, Error>) in
            queue.async {
                do {
                    let data = try self.executeDataLocked(command, timeout: timeout, onProgress: onProgress)
                    continuation.resume(returning: data)
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    /// 执行命令并将原始二进制 stdout 分块流式写入本地文件（适合大图/大视频，恒定内存占用）。
    func executeToFile(
        _ command: String,
        destination: URL,
        timeout: TimeInterval = 240,
        onProgress: (@Sendable (Int64) -> Void)? = nil
    ) async throws -> Int64 {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Int64, Error>) in
            queue.async {
                do {
                    let written = try self.executeToFileLocked(
                        command,
                        destination: destination,
                        timeout: timeout,
                        onProgress: onProgress
                    )
                    continuation.resume(returning: written)
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    /// 执行命令并通过 stdin 发送原始二进制数据（用于 U 盘高速二进制上传）。
    func executeWithStdin(
        _ command: String,
        input: Data,
        timeout: TimeInterval = 240,
        onProgress: (@Sendable (Int64) -> Void)? = nil
    ) async throws -> String {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<String, Error>) in
            queue.async {
                do {
                    let output = try self.executeWithStdinLocked(
                        command,
                        input: input,
                        timeout: timeout,
                        onProgress: onProgress
                    )
                    continuation.resume(returning: output)
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    /// 同步版 `execute`：调用方保证自己已经在 `queue` 上（probe 直接用它）。
    ///
    /// `floor` 是 EAGAIN 重试窗口的下限，默认 5 秒（普通采集命令至少给 5 秒的余地）；
    /// 探针传自己的短超时，免得探一个死连接还要空转 5 秒。
    private func executeLocked(_ command: String, timeout: TimeInterval,
                               floor: TimeInterval = 5) throws -> String {
        guard let session = self.session else {
            throw AppError.notConnected
        }
        guard let channel = "session".withCString({ channelType in
            libssh2_channel_open_ex(
                session,
                channelType,
                7,
                2 * 1024 * 1024,
                32768,
                nil,
                0
            )
        }) else {
            throw AppError.message("打开 SSH 通道失败：\(Self.lastError(session))")
        }
        defer {
            libssh2_channel_free(channel)
        }
        let execResult = command.withCString { pointer in
            "exec".withCString { request in
                libssh2_channel_process_startup(
                    channel,
                    request,
                    4,
                    pointer,
                    UInt32(command.utf8.count)
                )
            }
        }
        guard execResult == 0 else {
            throw AppError.message("执行 SSH 命令失败：\(Self.lastError(session))")
        }

        var output = Data()
        output.reserveCapacity(16 * 1024)
        var buffer = [CChar](repeating: 0, count: 16 * 1024)
        // Blocking mode should never spin, but a socket timeout can surface
        // as EAGAIN. Back off with a sleep and a hard deadline instead of
        // hammering the channel in a tight loop (that used to burn phone
        // CPU and keep the router's shell busy).
        let deadline = Date().addingTimeInterval(max(timeout, floor))
        while true {
            if Date() >= deadline {
                throw AppError.message("读取 SSH 输出超时")
            }
            let read = buffer.withUnsafeMutableBufferPointer { pointer in
                libssh2_channel_read_ex(
                    channel,
                    0,
                    pointer.baseAddress,
                    pointer.count
                )
            }
            if read > 0 {
                buffer.withUnsafeBufferPointer { ptr in
                    ptr.withMemoryRebound(to: UInt8.self) { bytes in
                        if let base = bytes.baseAddress {
                            output.append(base, count: read)
                        }
                    }
                }
            } else if read == 0 {
                break
            } else if read == Int(LIBSSH2_ERROR_EAGAIN) {
                if Date() >= deadline {
                    throw AppError.message("读取 SSH 输出超时")
                }
                usleep(20_000)
            } else {
                throw AppError.message("读取 SSH 输出失败：\(Self.lastError(session))")
            }
        }
        return String(decoding: output, as: UTF8.self)
    }

    private func openExecChannelLocked(_ command: String) throws -> (OpaquePointer, OpaquePointer) {
        guard let session = self.session else {
            throw AppError.notConnected
        }
        guard let channel = "session".withCString({ channelType in
            libssh2_channel_open_ex(
                session,
                channelType,
                7,
                2 * 1024 * 1024,
                32768,
                nil,
                0
            )
        }) else {
            throw AppError.message("打开 SSH 通道失败：\(Self.lastError(session))")
        }
        let execResult = command.withCString { pointer in
            "exec".withCString { request in
                libssh2_channel_process_startup(
                    channel,
                    request,
                    4,
                    pointer,
                    UInt32(command.utf8.count)
                )
            }
        }
        guard execResult == 0 else {
            libssh2_channel_free(channel)
            throw AppError.message("执行 SSH 命令失败：\(Self.lastError(session))")
        }
        return (session, channel)
    }

    private func executeStreamingLocked(
        _ command: String,
        timeout: TimeInterval,
        onLine: @escaping @Sendable (String) -> Void
    ) throws -> String {
        let (session, channel) = try openExecChannelLocked(command)
        defer { libssh2_channel_free(channel) }

        var output = Data()
        output.reserveCapacity(16 * 1024)
        var lineBuffer = Data()
        var buffer = [CChar](repeating: 0, count: 8 * 1024)
        let deadline = Date().addingTimeInterval(max(timeout, 5))

        while true {
            if Date() >= deadline {
                throw AppError.message("读取 SSH 流式输出超时")
            }
            let read = buffer.withUnsafeMutableBufferPointer { pointer in
                libssh2_channel_read_ex(channel, 0, pointer.baseAddress, pointer.count)
            }
            if read > 0 {
                buffer.withUnsafeBufferPointer { ptr in
                    ptr.withMemoryRebound(to: UInt8.self) { bytes in
                        guard let base = bytes.baseAddress else { return }
                        output.append(base, count: read)
                        lineBuffer.append(base, count: read)
                    }
                }
                while let nl = lineBuffer.firstIndex(of: 0x0A) {
                    let chunk = lineBuffer.subdata(in: 0..<nl)
                    lineBuffer.removeSubrange(0...nl)
                    var line = String(decoding: chunk, as: UTF8.self)
                    if line.hasSuffix("\r") { line.removeLast() }
                    onLine(line)
                }
            } else if read == 0 {
                break
            } else if read == Int(LIBSSH2_ERROR_EAGAIN) {
                if Date() >= deadline {
                    throw AppError.message("读取 SSH 流式输出超时")
                }
                usleep(20_000)
            } else {
                throw AppError.message("读取 SSH 输出失败：\(Self.lastError(session))")
            }
        }

        if !lineBuffer.isEmpty {
            var line = String(decoding: lineBuffer, as: UTF8.self)
            if line.hasSuffix("\r") { line.removeLast() }
            if !line.isEmpty { onLine(line) }
        }
        return String(decoding: output, as: UTF8.self)
    }

    private func executeDataLocked(
        _ command: String,
        timeout: TimeInterval,
        onProgress: (@Sendable (Int64) -> Void)?
    ) throws -> Data {
        let (session, channel) = try openExecChannelLocked(command)
        defer { libssh2_channel_free(channel) }

        var output = Data()
        output.reserveCapacity(64 * 1024)
        var buffer = [CChar](repeating: 0, count: 32 * 1024)
        let deadline = Date().addingTimeInterval(max(timeout, 5))
        var total: Int64 = 0
        var lastReported: Int64 = 0

        while true {
            if Date() >= deadline {
                throw AppError.message("读取 SSH 数据超时")
            }
            let read = buffer.withUnsafeMutableBufferPointer { pointer in
                libssh2_channel_read_ex(channel, 0, pointer.baseAddress, pointer.count)
            }
            if read > 0 {
                buffer.withUnsafeBufferPointer { ptr in
                    ptr.withMemoryRebound(to: UInt8.self) { bytes in
                        if let base = bytes.baseAddress {
                            output.append(base, count: read)
                        }
                    }
                }
                total += Int64(read)
                if let onProgress, total - lastReported >= 32 * 1024 {
                    lastReported = total
                    onProgress(total)
                }
            } else if read == 0 {
                break
            } else if read == Int(LIBSSH2_ERROR_EAGAIN) {
                if Date() >= deadline {
                    throw AppError.message("读取 SSH 数据超时")
                }
                usleep(20_000)
            } else {
                throw AppError.message("读取 SSH 数据失败：\(Self.lastError(session))")
            }
        }
        onProgress?(total)
        return output
    }

    private func executeToFileLocked(
        _ command: String,
        destination: URL,
        timeout: TimeInterval,
        onProgress: (@Sendable (Int64) -> Void)?
    ) throws -> Int64 {
        let (session, channel) = try openExecChannelLocked(command)
        defer { libssh2_channel_free(channel) }

        let dir = destination.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        if FileManager.default.fileExists(atPath: destination.path) {
            try? FileManager.default.removeItem(at: destination)
        }
        FileManager.default.createFile(atPath: destination.path, contents: nil)
        let handle = try FileHandle(forWritingTo: destination)
        defer { try? handle.close() }

        var buffer = [CChar](repeating: 0, count: 32 * 1024)
        let deadline = Date().addingTimeInterval(max(timeout, 10))
        var total: Int64 = 0
        var lastReported: Int64 = 0

        while true {
            if Date() >= deadline {
                throw AppError.message("下载超时")
            }
            let read = buffer.withUnsafeMutableBufferPointer { pointer in
                libssh2_channel_read_ex(channel, 0, pointer.baseAddress, pointer.count)
            }
            if read > 0 {
                let chunk = buffer.withUnsafeBufferPointer { ptr -> Data in
                    ptr.withMemoryRebound(to: UInt8.self) { bytes in
                        guard let base = bytes.baseAddress else { return Data() }
                        return Data(bytes: base, count: read)
                    }
                }
                try handle.write(contentsOf: chunk)
                total += Int64(read)
                if let onProgress, total - lastReported >= 64 * 1024 {
                    lastReported = total
                    onProgress(total)
                }
            } else if read == 0 {
                break
            } else if read == Int(LIBSSH2_ERROR_EAGAIN) {
                if Date() >= deadline {
                    throw AppError.message("下载超时")
                }
                usleep(20_000)
            } else {
                throw AppError.message("下载失败：\(Self.lastError(session))")
            }
        }
        onProgress?(total)
        return total
    }

    private func executeWithStdinLocked(
        _ command: String,
        input: Data,
        timeout: TimeInterval,
        onProgress: (@Sendable (Int64) -> Void)?
    ) throws -> String {
        let (session, channel) = try openExecChannelLocked(command)
        defer { libssh2_channel_free(channel) }

        let deadline = Date().addingTimeInterval(max(timeout, 10))
        let totalCount = input.count
        var offset = 0
        var lastReported: Int64 = 0

        try input.withUnsafeBytes { rawBuf in
            guard let base = rawBuf.bindMemory(to: CChar.self).baseAddress else { return }
            while offset < totalCount {
                if Date() >= deadline {
                    throw AppError.message("上传超时")
                }
                let chunkSize = min(32 * 1024, totalCount - offset)
                let written = libssh2_channel_write_ex(channel, 0, base.advanced(by: offset), chunkSize)
                if written > 0 {
                    offset += written
                    let sent = Int64(offset)
                    if let onProgress, sent - lastReported >= 64 * 1024 {
                        lastReported = sent
                        onProgress(sent)
                    }
                } else if written == Int(LIBSSH2_ERROR_EAGAIN) {
                    usleep(10_000)
                } else {
                    throw AppError.message("上传失败：\(Self.lastError(session))")
                }
            }
        }
        onProgress?(Int64(offset))

        // 通知远端 stdin 结束
        while true {
            let eofRes = libssh2_channel_send_eof(channel)
            if eofRes == 0 { break }
            if eofRes == Int32(LIBSSH2_ERROR_EAGAIN) {
                if Date() >= deadline { throw AppError.message("上传收尾超时") }
                usleep(10_000)
            } else {
                break
            }
        }

        // 读取远端命令返回输出
        var output = Data()
        var buffer = [CChar](repeating: 0, count: 8 * 1024)
        while true {
            if Date() >= deadline {
                throw AppError.message("等待上传确认超时")
            }
            let read = buffer.withUnsafeMutableBufferPointer { pointer in
                libssh2_channel_read_ex(channel, 0, pointer.baseAddress, pointer.count)
            }
            if read > 0 {
                buffer.withUnsafeBufferPointer { ptr in
                    ptr.withMemoryRebound(to: UInt8.self) { bytes in
                        if let base = bytes.baseAddress {
                            output.append(base, count: read)
                        }
                    }
                }
            } else if read == 0 {
                break
            } else if read == Int(LIBSSH2_ERROR_EAGAIN) {
                usleep(20_000)
            } else {
                throw AppError.message("读取上传结果失败：\(Self.lastError(session))")
            }
        }
        return String(decoding: output, as: UTF8.self)
    }

    func disconnect() {
        queue.async {
            self.closeLocked()
        }
    }

    private func closeLocked() {
        let fd = socketFD
        if fd >= 0 {
            Darwin.shutdown(fd, SHUT_RDWR)
        }
        if let session {
            "bye".withCString { description in
                "".withCString { language in
                    libssh2_session_disconnect_ex(session, 11, description, language)
                }
            }
            libssh2_session_free(session)
            self.session = nil
        }
        if fd >= 0 {
            Darwin.close(fd)
            setSocketFD(-1)
        }
    }

    private static func lastError(_ session: OpaquePointer) -> String {
        var message: UnsafeMutablePointer<CChar>?
        var length: Int32 = 0
        let code = libssh2_session_last_error(session, &message, &length, 0)
        if let message {
            return String(cString: message)
        }
        return "libssh2 错误 \(code)"
    }
}

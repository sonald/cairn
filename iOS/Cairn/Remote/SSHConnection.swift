import CSSH2
import Darwin
import Foundation

/// One SSH session per SFTP operation or language server. The LSP bridge owns
/// the session exclusively after launch, including all nonblocking retries.
final class SSHConnection {
    private typealias Failure = SFTPSnapshot.Failure
    private static let initialization = libssh2_init(0)
    private let socket: Int32
    private let session: OpaquePointer

    init(host: String, port: UInt16, user: String, password: String, privateKey: Data?, fingerprint: String?) throws {
        guard Self.initialization == 0 else { throw Failure.connection }
        socket = try Self.dial(host, port)
        guard let ssh = libssh2_session_init_ex(nil, nil, nil, nil) else {
            Darwin.close(socket)
            throw Failure.connection
        }
        session = ssh
        libssh2_session_set_blocking(session, 1)
        libssh2_session_set_timeout(session, 15_000)
        guard libssh2_session_handshake(session, socket) == 0,
              let hash = libssh2_hostkey_hash(session, LIBSSH2_HOSTKEY_HASH_SHA256)
        else { throw Failure.connection }

        // Never offer credentials until the key matches one the user confirmed.
        let key = "SHA256:" + Data(bytes: hash, count: 32).base64EncodedString().replacingOccurrences(of: "=", with: "")
        guard let fingerprint else { throw Failure.verify(key) }
        guard key == fingerprint else { throw Failure.changedKey }
        try Task.checkCancellation()
        let status: Int32
        if let privateKey {
            status = privateKey.withUnsafeBytes { bytes in
                libssh2_userauth_publickey_frommemory(session, user, user.utf8.count, nil, 0,
                                                     bytes.bindMemory(to: CChar.self).baseAddress, bytes.count,
                                                     password)
            }
        } else {
            status = libssh2_userauth_password_ex(session, user, UInt32(user.utf8.count),
                                                 password, UInt32(password.utf8.count), nil)
        }
        guard status == 0 else { throw Failure.authentication }
    }

    deinit {
        Darwin.shutdown(socket, SHUT_RDWR)
        libssh2_session_set_blocking(session, 1)
        libssh2_session_free(session)
        Darwin.close(socket)
    }

    private static func dial(_ host: String, _ port: UInt16) throws -> Int32 {
        var hints = addrinfo()
        hints.ai_socktype = SOCK_STREAM
        hints.ai_protocol = IPPROTO_TCP
        var result: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, String(port), &hints, &result) == 0 else { throw Failure.connection }
        defer { freeaddrinfo(result) }
        var address = result
        while let info = address?.pointee {
            try Task.checkCancellation()
            address = info.ai_next
            let fd = Darwin.socket(info.ai_family, info.ai_socktype, info.ai_protocol)
            guard fd >= 0 else { continue }
            var enabled: Int32 = 1
            var timeout: Int32 = 12
            setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &enabled, 4)
            setsockopt(fd, IPPROTO_TCP, TCP_CONNECTIONTIMEOUT, &timeout, 4)
            if Darwin.connect(fd, info.ai_addr, info.ai_addrlen) == 0 { return fd }
            Darwin.close(fd)
        }
        throw Failure.connection
    }

    func withSFTP<T>(_ body: (OpaquePointer) throws -> T) throws -> T {
        guard let sftp = libssh2_sftp_init(session) else { throw Failure.directory }
        defer { libssh2_sftp_shutdown(sftp) }
        return try body(sftp)
    }

    // Match the Mac bootstrap. User-supplied paths stay on stdin as NUL fields.
    private static let bootstrap = #"bash -c 'IFS= read -r -d "" s;eval "$s"'"#

    private func launch(_ command: String, input: Data, ignoringErrors: Bool) throws -> OpaquePointer {
        guard let channel = libssh2_channel_open_ex(session, "session", 7, 2 << 20, 32_768, nil, 0) else {
            throw Failure.connection
        }
        if ignoringErrors {
            guard libssh2_channel_handle_extended_data2(channel, LIBSSH2_CHANNEL_EXTENDED_DATA_IGNORE) == 0
            else { throw Failure.connection }
        }
        guard libssh2_channel_process_startup(channel, "exec", 4, command, UInt32(command.utf8.count)) == 0
        else { throw Failure.connection }
        try input.withUnsafeBytes { bytes in
            guard let base = bytes.bindMemory(to: CChar.self).baseAddress else { throw Failure.connection }
            var offset = 0
            while offset < input.count {
                try Task.checkCancellation()
                let count = libssh2_channel_write_ex(channel, 0, base.advanced(by: offset), input.count - offset)
                guard count > 0 else { throw Failure.connection }
                offset += count
            }
        }
        return channel
    }

    private func preamble(_ script: String, _ fields: [String]) throws -> Data {
        var data = Data()
        for field in [script] + fields {
            guard !field.utf8.contains(0) else { throw Failure.connection }
            data.append(contentsOf: field.utf8)
            data.append(0)
        }
        return data
    }

    func runScript(_ script: String, fields: [String]) throws -> (output: [UInt8], status: Int32) {
        let input = try preamble(script, fields)
        libssh2_session_set_timeout(session, 50_000)
        let channel = try launch(Self.bootstrap, input: input, ignoringErrors: true)
        guard libssh2_channel_send_eof(channel) == 0 else { throw Failure.connection }
        var output: [UInt8] = []
        var buffer = [UInt8](repeating: 0, count: 16_384)
        let deadline = ContinuousClock.now + .seconds(50)
        while true {
            try Task.checkCancellation()
            guard ContinuousClock.now < deadline else { throw Failure.connection }
            let count = libssh2_channel_read_ex(channel, 0, &buffer, 16_384)
            guard count >= 0, output.count + count <= 512 << 10 else { throw Failure.connection }
            if count == 0 { break }
            output.append(contentsOf: buffer.prefix(count))
        }
        guard libssh2_channel_close(channel) == 0, libssh2_channel_wait_closed(channel) == 0
        else { throw Failure.connection }
        return (output, libssh2_channel_get_exit_status(channel))
    }

    func openLSP(_ script: String, fields: [String]) throws -> (read: FileHandle, write: FileHandle, errors: FileHandle?) {
        let channel = try launch(Self.bootstrap, input: preamble(script, fields), ignoringErrors: false)
        let input = Pipe(), output = Pipe(), errors = Pipe()
        let stdin = input.fileHandleForReading
        let stdout = output.fileHandleForWriting
        let stderr = errors.fileHandleForWriting
        for handle in [stdin, stdout, stderr] {
            let fd = handle.fileDescriptor
            let flags = fcntl(fd, F_GETFL)
            guard flags >= 0, fcntl(fd, F_SETFL, flags | O_NONBLOCK) == 0, fcntl(fd, F_SETNOSIGPIPE, 1) == 0
            else { throw Failure.connection }
        }
        libssh2_session_set_blocking(session, 0)
        let bridge = DispatchWorkItem { [self] in
            defer {
                try? stdin.close()
                try? stdout.close()
                try? stderr.close()
            }
            pump(channel, input: stdin.fileDescriptor, output: stdout.fileDescriptor, errors: stderr.fileDescriptor)
        }
        DispatchQueue.global(qos: .userInitiated).async(execute: bridge)
        return (output.fileHandleForReading, input.fileHandleForWriting, errors.fileHandleForReading)
    }

    /// Keep each unsent chunk intact across LIBSSH2_ERROR_EAGAIN. Read both
    /// streams even when the other is idle. Closing the client writer cancels
    /// the bridge without waiting for a remote process to exit.
    private func pump(_ channel: OpaquePointer, input: Int32, output: Int32, errors: Int32) {
        let streams = [output, errors]
        let capacity = 32_768
        var outgoing = [UInt8](repeating: 0, count: capacity)
        var offset = 0, length = 0
        var pending = [Data(), Data()]
        var buffer = [UInt8](repeating: 0, count: capacity)
        while true {
            var progress = false
            var wantsWrite = false
            if offset == length {
                let n = Darwin.read(input, &outgoing, capacity)
                if n == 0 {
                    libssh2_channel_send_eof(channel)
                    return
                }
                if n < 0 && errno != EAGAIN && errno != EINTR { return }
                if n > 0 { offset = 0; length = n }
            }
            if offset < length {
                let n = outgoing.withUnsafeBytes {
                    libssh2_channel_write_ex(channel, 0, $0.bindMemory(to: CChar.self).baseAddress!.advanced(by: offset),
                                             length - offset)
                }
                if n == LIBSSH2_ERROR_EAGAIN {
                    wantsWrite = libssh2_session_block_directions(session) & LIBSSH2_SESSION_BLOCK_OUTBOUND != 0
                } else if n <= 0 { return }
                else { offset += n; progress = true }
            }

            for stream in streams.indices {
                if pending[stream].isEmpty {
                    let n = libssh2_channel_read_ex(channel, Int32(stream), &buffer, capacity)
                    if n > 0 {
                        pending[stream] = Data(buffer.prefix(n))
                        progress = true
                    } else if n == LIBSSH2_ERROR_EAGAIN {
                        if libssh2_session_block_directions(session) & LIBSSH2_SESSION_BLOCK_OUTBOUND != 0 {
                            wantsWrite = true
                        }
                    } else if n < 0 { return }
                }
                if !pending[stream].isEmpty {
                    let n = pending[stream].withUnsafeBytes { Darwin.write(streams[stream], $0.baseAddress, $0.count) }
                    if n > 0 {
                        pending[stream].removeFirst(n)
                        progress = true
                    } else if errno != EINTR && errno != EAGAIN { return }
                }
            }
            // Reading stderr can take a newly arrived stdout packet off the
            // socket into libssh2's queue. Don't sleep waiting for another
            // packet when the response we need is already buffered.
            if progress || (pending[0].isEmpty && libssh2_poll_channel_read(channel, 0) > 0) { continue }
            if libssh2_channel_eof(channel) != 0 && pending.allSatisfy(\.isEmpty) { return }
            var descriptors = [
                pollfd(fd: socket, events: Int16(POLLIN | (wantsWrite ? POLLOUT : 0)), revents: 0),
                pollfd(fd: input, events: offset < length ? 0 : Int16(POLLIN), revents: 0),
                pollfd(fd: output, events: pending[0].isEmpty ? 0 : Int16(POLLOUT), revents: 0),
                pollfd(fd: errors, events: pending[1].isEmpty ? 0 : Int16(POLLOUT), revents: 0)
            ]
            if Darwin.poll(&descriptors, 4, -1) < 0 && errno != EINTR { return }
            if descriptors.contains(where: { $0.revents & Int16(POLLERR | POLLNVAL) != 0 }) { return }
            if descriptors[1].revents & Int16(POLLHUP) != 0 && offset < length { return }
        }
    }
}

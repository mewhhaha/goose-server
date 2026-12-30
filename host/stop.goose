// Trusted extension to goose-to-wasm's Linux host. The generated platform
// module imports the matching syscall numbers and adds SIGPROCMASK, SIGNALFD4 and SENDMMSG.
import platform;
import calls;

// Standalone wtime programs are single-threaded. One socket can own the
// process's SIGINT and SIGTERM handling. Keep the saved mask in host memory.
var watcher: i64 = -1;
var previous: u8[8] = [0; 8];

export fn server_watch_stop() -> i64 {
    if watcher >= 0 { return -16; } // EBUSY
    var mask: u8[8] = [0; 8];
    put(mask[..], 0, 0x4002); // SIGINT (2), SIGTERM (15)
    let at = host_address(mask[..]);
    let saved = host_address(previous[..]);
    let rc = host_syscall(SIGPROCMASK, 0, at, saved, 8, 0, 0); // SIG_BLOCK
    if rc < 0 { return rc; }
    let fd = host_syscall(SIGNALFD4, -1, at, 8, 0x80800, 0, 0); // CLOEXEC | NONBLOCK
    if fd < 0 {
        let _ = host_syscall(SIGPROCMASK, 2, saved, 0, 8, 0, 0);
        return fd;
    }
    watcher = fd;
    return fd;
}

export fn server_unwatch_stop(fd: i64) {
    if fd < 0 || fd != watcher { return; }
    // Read both pending standard signals before restoring the mask. Leaving
    // them queued would trigger the original signal action during shutdown.
    var events: u8[256] = [0; 256];
    let _ = again(numbers::READ, fd, host_address(events[..]), events.len);
    let _ = linux_close(fd);
    watcher = -1;
    let _ = host_syscall(SIGPROCMASK, 2, host_address(previous[..]), 0, 8, 0, 0); // SIG_SETMASK
}

// Each entry has a sockaddr (28 bytes), packet length (4) and up to
// 1200 bytes of data. Validate the whole region before forming pointers.
// The native iovecs and mmsghdrs never come from the guest.
export fn server_send_batch(ptr: i64, size: i64, fd: i64) -> i64 {
    let stride: i64 = 1232;
    if size <= 0 || size > 64 * stride || size % stride != 0 { return -22; }
    let base = span(ptr, size);
    let count = size / stride;
    var headers: u8[4096] = [0; 4096];
    var iov: u8[1024] = [0; 1024];
    for i in count {
        let row = base + stride * i;
        let family = host_load32(row) & 65535;
        let n = host_load32(row + 28);
        if (family != 2 && family != 10) || n < 1 || n > 1200 { return -22; }
        put(iov[..], 16 * i, row + 32);
        put(iov[..], 16 * i + 8, n);
        put(headers[..], 64 * i, row);
        put(headers[..], 64 * i + 8, if family == 2 { 16 } else { 28 });
        put(headers[..], 64 * i + 16, host_address(iov[..]) + 16 * i);
        put(headers[..], 64 * i + 24, 1);
    }
    return again(SENDMMSG, fd, host_address(headers[..]), count, 0x4040); // MSG_NOSIGNAL | MSG_DONTWAIT
}

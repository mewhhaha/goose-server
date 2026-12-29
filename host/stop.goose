// Trusted extension to goose-to-wasm's Linux host. The generated platform
// module imports the matching syscall numbers and adds SIGPROCMASK and SIGNALFD4.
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

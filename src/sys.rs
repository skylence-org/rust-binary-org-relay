//! What the operating system is asked for the check on the local port (peer.rs),
//! and for the files that its connections take. The only module with `unsafe`:
//! main.rs denies it everywhere else.
#![allow(unsafe_code)]

/// The effective uid of this process.
pub fn euid() -> u32 {
    // SAFETY: geteuid takes nothing, touches no memory of ours and cannot fail.
    unsafe { libc::geteuid() }
}

/// Files this process may have open. launchd gives it 256, and a connection takes
/// two until its verdict (peer.rs), so 130 idle ones shut everybody out. With 1024 a
/// stranger who held 600 and opened more still did. Not without end either: it is also
/// what limits how many can stand in line for a lookup before a client of ours.
const OPEN_FILES: libc::rlim_t = 4096;

/// Raise the soft limit to OPEN_FILES, or to the hard limit when that is lower.
/// A limit that is higher already stays.
pub fn raise_open_files() -> std::io::Result<()> {
    let mut limit = libc::rlimit {
        rlim_cur: 0,
        rlim_max: 0,
    };
    // SAFETY: the pointer is to a rlimit of ours, which the kernel fills in.
    if unsafe { libc::getrlimit(libc::RLIMIT_NOFILE, &mut limit) } != 0 {
        return Err(std::io::Error::last_os_error());
    }
    let wanted = OPEN_FILES.min(limit.rlim_max);
    if limit.rlim_cur >= wanted {
        return Ok(());
    }
    limit.rlim_cur = wanted;
    // SAFETY: the pointer is to a rlimit of ours, which the kernel only reads.
    match unsafe { libc::setrlimit(libc::RLIMIT_NOFILE, &limit) } {
        0 => Ok(()),
        _ => Err(std::io::Error::last_os_error()),
    }
}

#[cfg(target_os = "macos")]
pub use mac::held_by;

/// libproc, the way lsof does it. The kernel shows a process the sockets of its
/// own user only, unless it is root.
#[cfg(target_os = "macos")]
mod mac {
    use std::ffi::{c_int, c_void};
    use std::io;
    use std::net::{IpAddr, Ipv4Addr, Ipv6Addr, SocketAddr};

    // From <sys/proc_info.h>; the libc crate does not have these.
    const PROC_UID_ONLY: u32 = 4;
    const PROC_PIDFDSOCKETINFO: c_int = 3;
    const SOCKINFO_TCP: i32 = 2;
    const INI_IPV4: u8 = 1;
    /// TSI_S_ESTABLISHED to TSI_S_FIN_WAIT_2: connected, or closed by one side.
    /// Not SYN_SENT: that socket has our address and no connection yet.
    const CONNECTED: std::ops::RangeInclusive<i32> = 4..=9;

    /// `struct socket_fdinfo`: its size, and where the fields are that count
    /// here. Measured with offsetof on arm64. All fields have a fixed width, so
    /// x86_64 has the same layout.
    const SOCKET_FDINFO: usize = 792;
    const KIND: usize = 256;
    const FOREIGN_PORT: usize = 264;
    const LOCAL_PORT: usize = 268;
    const VFLAG: usize = 288;
    const FOREIGN_ADDR: usize = 296;
    const LOCAL_ADDR: usize = 312;
    const STATE: usize = 344;

    /// Whether a process with this effective uid has the socket that goes from
    /// `client` to `daemon`. The daemon's own socket goes the other way.
    pub fn held_by(uid: u32, client: SocketAddr, daemon: SocketAddr) -> io::Result<bool> {
        let mut fds = vec![NO_FD; 1024];
        for pid in pids(uid)? {
            for fd in sockets(pid, &mut fds) {
                // The uid again: the pid can be another process by now.
                if ends(pid, fd)? == Some((client, daemon)) && uid_of(pid) == Some(uid) {
                    return Ok(true);
                }
            }
        }
        Ok(false)
    }

    fn pids(uid: u32) -> io::Result<Vec<libc::pid_t>> {
        const PID: usize = size_of::<libc::pid_t>();
        // SAFETY: a null buffer of size 0 asks for the size and writes nothing.
        let bytes = unsafe { libc::proc_listpids(PROC_UID_ONLY, uid, std::ptr::null_mut(), 0) };
        if bytes <= 0 {
            return Err(io::Error::last_os_error());
        }
        // The answer is for all processes, so there is room for new ones.
        let mut pids = vec![0; bytes as usize / PID + 64];
        let size = (pids.len() * PID) as c_int;
        // SAFETY: the buffer is ours, has `size` bytes, and any bytes the kernel
        // puts there are valid pid_t.
        let bytes =
            unsafe { libc::proc_listpids(PROC_UID_ONLY, uid, pids.as_mut_ptr().cast(), size) };
        if bytes >= size {
            return Err(io::Error::other("the list of processes did not fit"));
        }
        pids.truncate(bytes.max(0) as usize / PID);
        Ok(pids)
    }

    const NO_FD: libc::proc_fdinfo = libc::proc_fdinfo {
        proc_fd: 0,
        proc_fdtype: 0,
    };

    /// The sockets of a process; none when it is gone or may not be read.
    fn sockets(pid: libc::pid_t, fds: &mut Vec<libc::proc_fdinfo>) -> Vec<i32> {
        const FD: usize = size_of::<libc::proc_fdinfo>();
        let n = loop {
            let size = (fds.len() * FD) as c_int;
            let buffer = fds.as_mut_ptr().cast();
            // SAFETY: the buffer is ours and has `size` bytes; proc_fdinfo is two
            // integers, so any bytes the kernel puts there are valid.
            let bytes = unsafe { libc::proc_pidinfo(pid, libc::PROC_PIDLISTFDS, 0, buffer, size) };
            if bytes < size {
                break bytes.max(0) as usize / FD;
            }
            // Full, so there may be more.
            fds.resize(fds.len() * 2, NO_FD);
        };
        let sockets = fds[..n]
            .iter()
            .filter(|fd| fd.proc_fdtype == libc::PROX_FDTYPE_SOCKET as u32);
        sockets.map(|fd| fd.proc_fd).collect()
    }

    /// The two ends of a connected TCP socket, its own first. None for any other
    /// socket, and for one that is gone.
    fn ends(pid: libc::pid_t, fd: i32) -> io::Result<Option<(SocketAddr, SocketAddr)>> {
        let mut info = [0u8; SOCKET_FDINFO];
        let buffer: *mut c_void = info.as_mut_ptr().cast();
        let size = SOCKET_FDINFO as c_int;
        // SAFETY: the buffer is ours and has `size` bytes. They are read as bytes
        // below, so nothing depends on their alignment or value.
        let bytes = unsafe { libc::proc_pidfdinfo(pid, fd, PROC_PIDFDSOCKETINFO, buffer, size) };
        if bytes <= 0 {
            return Ok(None);
        }
        if bytes != size {
            return Err(io::Error::other("this macOS describes sockets differently"));
        }
        let int = |at: usize| i32::from_ne_bytes(info[at..at + 4].try_into().unwrap());
        if int(KIND) != SOCKINFO_TCP || !CONNECTED.contains(&int(STATE)) {
            return Ok(None);
        }
        let end = |addr: usize, port: usize| {
            let addr: [u8; 16] = info[addr..addr + 16].try_into().unwrap();
            let ip = if info[VFLAG] & INI_IPV4 != 0 {
                IpAddr::V4(Ipv4Addr::new(addr[12], addr[13], addr[14], addr[15]))
            } else {
                Ipv6Addr::from(addr).to_canonical()
            };
            // The port is an int that holds a u16 in network order.
            SocketAddr::new(ip, u16::from_be(int(port) as u16))
        };
        let (local, foreign) = (end(LOCAL_ADDR, LOCAL_PORT), end(FOREIGN_ADDR, FOREIGN_PORT));
        Ok(Some((local, foreign)))
    }

    fn uid_of(pid: libc::pid_t) -> Option<u32> {
        const SIZE: c_int = size_of::<libc::proc_bsdshortinfo>() as c_int;
        // SAFETY: proc_bsdshortinfo is integers and a char array: all zeros is
        // a valid value.
        let mut info: libc::proc_bsdshortinfo = unsafe { std::mem::zeroed() };
        let buffer = (&raw mut info).cast();
        let what = libc::PROC_PIDT_SHORTBSDINFO;
        // SAFETY: the buffer is ours, has SIZE bytes, and any bytes are valid in it.
        let bytes = unsafe { libc::proc_pidinfo(pid, what, 0, buffer, SIZE) };
        (bytes == SIZE).then_some(info.pbsi_uid)
    }
}

use std::ffi::CStr;
use std::fs::File;
use std::io::{self, Read, Write};
use std::os::fd::{FromRawFd, RawFd};
use std::os::unix::process::CommandExt;
use std::path::Path;
use std::process::{Child, Command, Stdio};
use std::sync::Arc;

use parking_lot::Mutex;

use crate::{LocalError, PtySpawnRequest};

static PTSNAME_LOCK: Mutex<()> = Mutex::new(());

pub struct NativePty {
    master_write: Mutex<Option<File>>,
    master_fd: Mutex<Option<RawFd>>,
    child: Arc<Mutex<Option<Child>>>,
    child_pid: u32,
}

pub struct PtyReader {
    master_read: File,
    child: Arc<Mutex<Option<Child>>>,
}

impl PtyReader {
    pub fn read_chunk(&mut self, buf: &mut [u8]) -> io::Result<usize> {
        loop {
            match self.master_read.read(buf) {
                Ok(n) => return Ok(n),
                // On Linux/Android, reading from PTY master after slave closes returns EIO.
                Err(err) if err.raw_os_error() == Some(libc::EIO) => return Ok(0),
                // A signal delivered to the host must not turn a healthy PTY
                // into an artificial EOF.
                Err(err) if err.raw_os_error() == Some(libc::EINTR) => continue,
                Err(err) => return Err(err),
            }
        }
    }

    pub fn wait_exit_code(&self) -> Option<i32> {
        let mut guard = self.child.lock();
        let child = guard.as_mut()?;
        if let Ok(status) = child.wait() {
            return status.code();
        }
        None
    }
}

impl NativePty {
    pub fn spawn(req: &PtySpawnRequest) -> Result<(Self, PtyReader), LocalError> {
        let cols = req.cols.clamp(10, 500);
        let rows = req.rows.clamp(4, 200);

        unsafe {
            let master_fd = libc::posix_openpt(libc::O_RDWR | libc::O_NOCTTY);
            if master_fd < 0 {
                return Err(LocalError::Spawn(format!(
                    "无法打开本地伪终端 (/dev/ptmx): {}",
                    io::Error::last_os_error()
                )));
            }
            let _ = libc::fcntl(master_fd, libc::F_SETFD, libc::FD_CLOEXEC);

            if libc::grantpt(master_fd) != 0 || libc::unlockpt(master_fd) != 0 {
                let err = io::Error::last_os_error();
                libc::close(master_fd);
                return Err(LocalError::Spawn(format!("初始化伪终端权限失败: {err}")));
            }

            let slave_path = {
                let _guard = PTSNAME_LOCK.lock();
                let ptr = libc::ptsname(master_fd);
                if ptr.is_null() {
                    let err = io::Error::last_os_error();
                    libc::close(master_fd);
                    return Err(LocalError::Spawn(format!("获取从属伪终端路径失败: {err}")));
                }
                CStr::from_ptr(ptr).to_owned()
            };

            let slave_fd = libc::open(
                slave_path.as_ptr(),
                libc::O_RDWR | libc::O_NOCTTY | libc::O_CLOEXEC,
            );
            if slave_fd < 0 {
                let err = io::Error::last_os_error();
                libc::close(master_fd);
                return Err(LocalError::Spawn(format!("打开从属伪终端失败: {err}")));
            }

            let ws = libc::winsize {
                ws_row: rows,
                ws_col: cols,
                ws_xpixel: 0,
                ws_ypixel: 0,
            };
            let _ = libc::ioctl(master_fd, libc::TIOCSWINSZ as _, &ws);

            let slave_stdin = libc::fcntl(slave_fd, libc::F_DUPFD_CLOEXEC, 0);
            let slave_stdout = libc::fcntl(slave_fd, libc::F_DUPFD_CLOEXEC, 0);
            let slave_stderr = libc::fcntl(slave_fd, libc::F_DUPFD_CLOEXEC, 0);
            if slave_stdin < 0 || slave_stdout < 0 || slave_stderr < 0 {
                let err = io::Error::last_os_error();
                if slave_stdin >= 0 {
                    libc::close(slave_stdin);
                }
                if slave_stdout >= 0 {
                    libc::close(slave_stdout);
                }
                if slave_stderr >= 0 {
                    libc::close(slave_stderr);
                }
                libc::close(slave_fd);
                libc::close(master_fd);
                return Err(LocalError::Spawn(format!("复制伪终端描述符失败: {err}")));
            }

            let mut cmd = Command::new(&req.executable);
            cmd.args(&req.args);
            if let Some(cwd) = req
                .cwd
                .as_deref()
                .filter(|p| !p.trim().is_empty() && Path::new(p).is_dir())
            {
                cmd.current_dir(cwd);
            }
            cmd.env("TERM", "xterm-256color");
            cmd.env("COLORTERM", "truecolor");
            cmd.env("TERM_PROGRAM", "JianLai");
            if std::env::var_os("LANG").is_none() {
                cmd.env("LANG", "C.UTF-8");
            }
            for (k, v) in &req.env {
                cmd.env(k, v);
            }

            cmd.stdin(Stdio::from_raw_fd(slave_stdin));
            cmd.stdout(Stdio::from_raw_fd(slave_stdout));
            cmd.stderr(Stdio::from_raw_fd(slave_stderr));

            cmd.pre_exec(move || {
                // Restore default SIGPIPE so child pipelines (e.g. `yes | head`)
                // do not inherit SIG_IGN from the GTK/Flutter host process.
                libc::signal(libc::SIGPIPE, libc::SIG_DFL);
                if libc::setsid() < 0 {
                    return Err(io::Error::last_os_error());
                }
                let _ = libc::ioctl(0, libc::TIOCSCTTY as _, 0);
                Ok(())
            });

            let child = match cmd.spawn() {
                Ok(c) => c,
                Err(err) => {
                    libc::close(slave_fd);
                    libc::close(master_fd);
                    return Err(LocalError::Spawn(format!(
                        "启动本地终端进程失败 ({}): {err}",
                        req.executable
                    )));
                }
            };

            // Close parent's copy of slave_fd so master observes EOF when child exits.
            libc::close(slave_fd);

            let read_fd = libc::fcntl(master_fd, libc::F_DUPFD_CLOEXEC, 0);
            if read_fd < 0 {
                let err = io::Error::last_os_error();
                libc::close(master_fd);
                return Err(LocalError::Spawn(format!("复制主伪终端读描述符失败: {err}")));
            }

            let child_pid = child.id();
            let child_arc = Arc::new(Mutex::new(Some(child)));
            let reader = PtyReader {
                master_read: File::from_raw_fd(read_fd),
                child: Arc::clone(&child_arc),
            };
            let writer_file = File::from_raw_fd(master_fd);

            Ok((
                Self {
                    master_write: Mutex::new(Some(writer_file)),
                    master_fd: Mutex::new(Some(master_fd)),
                    child: child_arc,
                    child_pid,
                },
                reader,
            ))
        }
    }

    pub fn write_all(&self, data: &[u8]) -> Result<(), LocalError> {
        let mut guard = self.master_write.lock();
        let Some(file) = guard.as_mut() else {
            return Err(LocalError::Io("本地终端输入通道已关闭".into()));
        };
        file.write_all(data)
            .map_err(|e| LocalError::Io(format!("写入本地终端失败: {e}")))?;
        let _ = file.flush();
        Ok(())
    }

    pub fn resize(&self, cols: u16, rows: u16) -> Result<(), LocalError> {
        let guard = self.master_fd.lock();
        let Some(fd) = *guard else {
            return Ok(());
        };
        let ws = libc::winsize {
            ws_row: rows.clamp(4, 200),
            ws_col: cols.clamp(10, 500),
            ws_xpixel: 0,
            ws_ypixel: 0,
        };
        let rc = unsafe { libc::ioctl(fd, libc::TIOCSWINSZ as _, &ws) };
        if rc != 0 {
            return Err(LocalError::Io(format!(
                "调整本地伪终端尺寸失败: {}",
                io::Error::last_os_error()
            )));
        }
        Ok(())
    }

    pub fn close(&self) {
        self.master_fd.lock().take();

        if self.child_pid > 0 {
            unsafe {
                let _ = libc::kill(-(self.child_pid as libc::pid_t), libc::SIGHUP);
            }
        }
        if let Some(mut child) = self.child.lock().take() {
            let _ = child.kill();
            let _ = child.wait();
        }
        // Terminate the child before waiting for a blocked write.
        self.master_write.lock().take();
    }
}

impl Drop for NativePty {
    fn drop(&mut self) {
        self.close();
    }
}

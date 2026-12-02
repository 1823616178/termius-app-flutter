use std::collections::BTreeMap;
use std::ffi::{c_void, OsStr};
use std::io;
use std::mem::{size_of, zeroed};
use std::os::windows::ffi::OsStrExt;
use std::path::Path;
use std::ptr::{null, null_mut};
use std::sync::Arc;

use parking_lot::Mutex;
use windows_sys::Win32::Foundation::{
    CloseHandle, GetLastError, ERROR_BROKEN_PIPE, ERROR_NO_DATA, HANDLE, INVALID_HANDLE_VALUE,
    STILL_ACTIVE,
};
use windows_sys::Win32::Storage::FileSystem::{ReadFile, WriteFile};
use windows_sys::Win32::System::Console::{
    ClosePseudoConsole, CreatePseudoConsole, ResizePseudoConsole, COORD, HPCON,
};
use windows_sys::Win32::System::Pipes::CreatePipe;
use windows_sys::Win32::System::Threading::{
    CreateProcessW, DeleteProcThreadAttributeList, GetExitCodeProcess,
    InitializeProcThreadAttributeList, TerminateProcess, UpdateProcThreadAttribute,
    WaitForSingleObject, CREATE_UNICODE_ENVIRONMENT, EXTENDED_STARTUPINFO_PRESENT, INFINITE,
    LPPROC_THREAD_ATTRIBUTE_LIST, PROCESS_INFORMATION, PROC_THREAD_ATTRIBUTE_PSEUDOCONSOLE,
    STARTF_USESTDHANDLES, STARTUPINFOEXW,
};

use crate::{LocalError, PtySpawnRequest};

struct SendHandle(HANDLE);
unsafe impl Send for SendHandle {}
unsafe impl Sync for SendHandle {}

struct SendHpcon(HPCON);
unsafe impl Send for SendHpcon {}
unsafe impl Sync for SendHpcon {}

fn to_wide_null(s: &OsStr) -> Vec<u16> {
    s.encode_wide().chain(std::iter::once(0)).collect()
}

/// Quotes a single Windows command-line argument according to Microsoft's
/// `CommandLineToArgvW` rules.
pub fn quote_windows_arg(arg: &str) -> String {
    if !arg.is_empty() && !arg.bytes().any(|b| matches!(b, b' ' | b'\t' | b'\n' | b'\x0b' | b'"')) {
        return arg.to_string();
    }
    let mut out = String::with_capacity(arg.len() + 2);
    out.push('"');
    let mut backslashes = 0usize;
    for ch in arg.chars() {
        if ch == '\\' {
            backslashes += 1;
        } else if ch == '"' {
            for _ in 0..(backslashes * 2 + 1) {
                out.push('\\');
            }
            out.push('"');
            backslashes = 0;
        } else {
            for _ in 0..backslashes {
                out.push('\\');
            }
            backslashes = 0;
            out.push(ch);
        }
    }
    for _ in 0..(backslashes * 2) {
        out.push('\\');
    }
    out.push('"');
    out
}

pub fn build_windows_command_line(executable: &str, args: &[String]) -> String {
    let mut parts = Vec::with_capacity(1 + args.len());
    parts.push(quote_windows_arg(executable));
    for arg in args {
        parts.push(quote_windows_arg(arg));
    }
    parts.join(" ")
}

fn build_env_block(extra: &BTreeMap<String, String>) -> Vec<u16> {
    // Merge current process environment with terminal & profile overrides.
    // Windows CreateProcessW expects case-insensitive sorted keys for
    // CREATE_UNICODE_ENVIRONMENT.
    let mut merged: BTreeMap<String, (String, String)> = BTreeMap::new();
    for (k, v) in std::env::vars() {
        if k.is_empty() || k.contains('=') {
            continue;
        }
        merged.insert(k.to_ascii_uppercase(), (k, v));
    }
    for (k, v) in [
        ("TERM", "xterm-256color"),
        ("COLORTERM", "truecolor"),
        ("TERM_PROGRAM", "JianLai"),
        ("WSL_UTF8", "1"),
    ] {
        merged.insert(k.to_ascii_uppercase(), (k.to_string(), v.to_string()));
    }
    for (k, v) in extra {
        if !k.is_empty() && !k.contains('=') {
            merged.insert(k.to_ascii_uppercase(), (k.clone(), v.clone()));
        }
    }

    let mut block: Vec<u16> = Vec::new();
    for (_, (k, v)) in merged {
        block.extend(OsStr::new(&k).encode_wide());
        block.push(b'=' as u16);
        block.extend(OsStr::new(&v).encode_wide());
        block.push(0);
    }
    if block.is_empty() {
        block.push(0);
    }
    block.push(0);
    block
}

pub struct NativePty {
    hpc: Arc<Mutex<Option<SendHpcon>>>,
    process: Arc<Mutex<Option<SendHandle>>>,
    in_write: Arc<Mutex<Option<SendHandle>>>,
    out_read: Mutex<Option<SendHandle>>,
}

pub struct PtyReader {
    out_read: SendHandle,
    process: Arc<Mutex<Option<SendHandle>>>,
}

impl PtyReader {
    /// Reads a chunk from the ConPTY output pipe. Returns `Ok(0)` on clean EOF.
    pub fn read_chunk(&mut self, buf: &mut [u8]) -> io::Result<usize> {
        let mut read_bytes: u32 = 0;
        let ok = unsafe {
            ReadFile(
                self.out_read.0,
                buf.as_mut_ptr(),
                buf.len().min(u32::MAX as usize) as u32,
                &mut read_bytes,
                null_mut(),
            )
        };
        if ok == 0 {
            let err = unsafe { GetLastError() };
            if err == ERROR_BROKEN_PIPE || err == ERROR_NO_DATA {
                return Ok(0);
            }
            return Err(io::Error::from_raw_os_error(err as i32));
        }
        Ok(read_bytes as usize)
    }

    /// Queries the exited child process status code after EOF.
    pub fn wait_exit_code(&self) -> Option<i32> {
        let guard = self.process.lock();
        let handle = guard.as_ref()?.0;
        unsafe {
            let _ = WaitForSingleObject(handle, 400);
            let mut code: u32 = 0;
            if GetExitCodeProcess(handle, &mut code) != 0 && code != STILL_ACTIVE as u32 {
                Some(code as i32)
            } else {
                None
            }
        }
    }
}

impl Drop for PtyReader {
    fn drop(&mut self) {
        if !self.out_read.0.is_null() && self.out_read.0 != INVALID_HANDLE_VALUE {
            unsafe {
                CloseHandle(self.out_read.0);
            }
        }
    }
}

impl NativePty {
    pub fn spawn(req: &PtySpawnRequest) -> Result<(Self, PtyReader), LocalError> {
        let cols = req.cols.clamp(10, 500) as i16;
        let rows = req.rows.clamp(4, 200) as i16;

        let mut in_read: HANDLE = null_mut();
        let mut in_write: HANDLE = null_mut();
        let mut out_read: HANDLE = null_mut();
        let mut out_write: HANDLE = null_mut();

        unsafe {
            if CreatePipe(&mut in_read, &mut in_write, null(), 0) == 0 {
                return Err(LocalError::Spawn(format!(
                    "创建 ConPTY 输入管道失败: {}",
                    io::Error::last_os_error()
                )));
            }
            if CreatePipe(&mut out_read, &mut out_write, null(), 0) == 0 {
                CloseHandle(in_read);
                CloseHandle(in_write);
                return Err(LocalError::Spawn(format!(
                    "创建 ConPTY 输出管道失败: {}",
                    io::Error::last_os_error()
                )));
            }

            let mut hpc: HPCON = 0;
            let hr = CreatePseudoConsole(COORD { X: cols, Y: rows }, in_read, out_write, 0, &mut hpc);
            // ConPTY duplicates both handles; close our copies immediately so EOF
            // propagates cleanly when the child process terminates.
            CloseHandle(in_read);
            CloseHandle(out_write);
            if hr != 0 {
                CloseHandle(in_write);
                CloseHandle(out_read);
                return Err(LocalError::Spawn(format!(
                    "CreatePseudoConsole 失败 (HRESULT=0x{hr:08X})"
                )));
            }

            let mut attr_size: usize = 0;
            InitializeProcThreadAttributeList(null_mut(), 1, 0, &mut attr_size);
            let words = attr_size.div_ceil(size_of::<usize>()).max(1);
            let mut attr_storage = vec![0usize; words];
            let attr_list = attr_storage.as_mut_ptr() as LPPROC_THREAD_ATTRIBUTE_LIST;

            if InitializeProcThreadAttributeList(attr_list, 1, 0, &mut attr_size) == 0 {
                ClosePseudoConsole(hpc);
                CloseHandle(in_write);
                CloseHandle(out_read);
                return Err(LocalError::Spawn(format!(
                    "初始化 ConPTY 属性列表失败: {}",
                    io::Error::last_os_error()
                )));
            }

            if UpdateProcThreadAttribute(
                attr_list,
                0,
                PROC_THREAD_ATTRIBUTE_PSEUDOCONSOLE as usize,
                hpc as *const c_void,
                size_of::<HPCON>(),
                null_mut(),
                null(),
            ) == 0
            {
                DeleteProcThreadAttributeList(attr_list);
                ClosePseudoConsole(hpc);
                CloseHandle(in_write);
                CloseHandle(out_read);
                return Err(LocalError::Spawn(format!(
                    "绑定 ConPTY 伪终端属性失败: {}",
                    io::Error::last_os_error()
                )));
            }

            let mut si: STARTUPINFOEXW = zeroed();
            si.StartupInfo.cb = size_of::<STARTUPINFOEXW>() as u32;
            // Explicitly override standard handles so the child binds to ConPTY
            // rather than inheriting a parent console/test-runner redirected pipe.
            si.StartupInfo.dwFlags = STARTF_USESTDHANDLES;
            si.StartupInfo.hStdInput = null_mut();
            si.StartupInfo.hStdOutput = null_mut();
            si.StartupInfo.hStdError = null_mut();
            si.lpAttributeList = attr_list;

            let cmd_line = build_windows_command_line(&req.executable, &req.args);
            let mut cmd_line_w = to_wide_null(OsStr::new(&cmd_line));
            let env_block = build_env_block(&req.env);
            let cwd_w = req
                .cwd
                .as_deref()
                .filter(|p| !p.trim().is_empty() && Path::new(p).is_dir())
                .map(|p| to_wide_null(OsStr::new(p)));

            let mut pi: PROCESS_INFORMATION = zeroed();
            let created = CreateProcessW(
                null(),
                cmd_line_w.as_mut_ptr(),
                null(),
                null(),
                0,
                EXTENDED_STARTUPINFO_PRESENT | CREATE_UNICODE_ENVIRONMENT,
                env_block.as_ptr() as *const c_void,
                cwd_w.as_ref().map_or(null(), |v| v.as_ptr()),
                &si.StartupInfo,
                &mut pi,
            );

            DeleteProcThreadAttributeList(attr_list);

            if created == 0 {
                let err = io::Error::last_os_error();
                ClosePseudoConsole(hpc);
                CloseHandle(in_write);
                CloseHandle(out_read);
                return Err(LocalError::Spawn(format!(
                    "启动本地终端进程失败 ({}): {err}",
                    req.executable
                )));
            }

            CloseHandle(pi.hThread);

            let hpc_arc = Arc::new(Mutex::new(Some(SendHpcon(hpc))));
            let proc_arc = Arc::new(Mutex::new(Some(SendHandle(pi.hProcess))));
            let in_write_arc = Arc::new(Mutex::new(Some(SendHandle(in_write))));

            // Watch child process termination so ClosePseudoConsole always unblocks
            // the reader pipe even if a detached grandchild inherited console handles.
            let watcher_proc = Arc::clone(&proc_arc);
            let watcher_hpc = Arc::clone(&hpc_arc);
            let raw_proc = SendHandle(pi.hProcess);
            std::thread::Builder::new()
                .name("orbit-conpty-wait".into())
                .spawn(move || {
                    let proc_handle = raw_proc;
                    WaitForSingleObject(proc_handle.0, INFINITE);
                    // Brief drain window so trailing shell output flushes cleanly.
                    std::thread::sleep(std::time::Duration::from_millis(60));
                    if let Some(h) = watcher_hpc.lock().take() {
                        ClosePseudoConsole(h.0);
                    }
                    // Keep watcher_proc alive for exit code query until NativePty drops/closes.
                    let _ = watcher_proc;
                })
                .ok();

            let reader = PtyReader {
                out_read: SendHandle(out_read),
                process: Arc::clone(&proc_arc),
            };

            Ok((
                Self {
                    hpc: hpc_arc,
                    process: proc_arc,
                    in_write: in_write_arc,
                    out_read: Mutex::new(None),
                },
                reader,
            ))
        }
    }

    pub fn write_all(&self, data: &[u8]) -> Result<(), LocalError> {
        let guard = self.in_write.lock();
        let Some(handle) = guard.as_ref() else {
            return Err(LocalError::Io("本地终端输入通道已关闭".into()));
        };
        let mut offset = 0usize;
        while offset < data.len() {
            let chunk = &data[offset..];
            let mut written: u32 = 0;
            let ok = unsafe {
                WriteFile(
                    handle.0,
                    chunk.as_ptr(),
                    chunk.len().min(u32::MAX as usize) as u32,
                    &mut written,
                    null_mut(),
                )
            };
            if ok == 0 {
                return Err(LocalError::Io(format!(
                    "写入本地终端失败: {}",
                    io::Error::last_os_error()
                )));
            }
            if written == 0 {
                break;
            }
            offset += written as usize;
        }
        Ok(())
    }

    pub fn resize(&self, cols: u16, rows: u16) -> Result<(), LocalError> {
        let guard = self.hpc.lock();
        let Some(hpc) = guard.as_ref() else {
            return Ok(());
        };
        let size = COORD {
            X: cols.clamp(10, 500) as i16,
            Y: rows.clamp(4, 200) as i16,
        };
        let hr = unsafe { ResizePseudoConsole(hpc.0, size) };
        if hr != 0 {
            return Err(LocalError::Io(format!(
                "调整 ConPTY 窗口尺寸失败 (HRESULT=0x{hr:08X})"
            )));
        }
        Ok(())
    }

    pub fn close(&self) {
        if let Some(in_h) = self.in_write.lock().take() {
            unsafe {
                CloseHandle(in_h.0);
            }
        }
        if let Some(proc_h) = self.process.lock().take() {
            unsafe {
                let mut code: u32 = 0;
                if GetExitCodeProcess(proc_h.0, &mut code) != 0 && code == STILL_ACTIVE as u32 {
                    TerminateProcess(proc_h.0, 0);
                }
                CloseHandle(proc_h.0);
            }
        }
        if let Some(hpc) = self.hpc.lock().take() {
            unsafe {
                ClosePseudoConsole(hpc.0);
            }
        }
        if let Some(out_h) = self.out_read.lock().take() {
            unsafe {
                CloseHandle(out_h.0);
            }
        }
    }
}

impl Drop for NativePty {
    fn drop(&mut self) {
        self.close();
    }
}

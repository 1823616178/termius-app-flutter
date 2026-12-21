//! Zero-agent remote server monitoring probe builders, output parsers, and
//! stateful delta calculators (CPU %, Network B/s, Disk R/W B/s).

use std::collections::{HashMap, HashSet};
use std::time::{Instant, SystemTime, UNIX_EPOCH};

use serde::{Deserialize, Serialize};

use crate::terminal::shell_quote;

const SEC_SYS: &str = "===ORBIT_MON_SYS===";
const SEC_CPU_BASE: &str = "===ORBIT_MON_CPU_BASE===";
const SEC_CPU: &str = "===ORBIT_MON_CPU===";
const SEC_LOAD: &str = "===ORBIT_MON_LOAD===";
const SEC_MEM: &str = "===ORBIT_MON_MEM===";
const SEC_NET: &str = "===ORBIT_MON_NET===";
const SEC_DISKSTATS: &str = "===ORBIT_MON_DISKSTATS===";
const SEC_DF: &str = "===ORBIT_MON_DF===";
const SEC_DFI: &str = "===ORBIT_MON_DFI===";
const SEC_PS: &str = "===ORBIT_MON_PS===";
const SEC_GPU: &str = "===ORBIT_MON_GPU===";
const SEC_PORTS: &str = "===ORBIT_MON_PORTS===";
const SEC_DOCKER: &str = "===ORBIT_MON_DOCKER===";
const SEC_SYSTEMD: &str = "===ORBIT_MON_SYSTEMD===";

#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct NetInterfaceStat {
    pub name: String,
    pub rx_bytes: u64,
    pub tx_bytes: u64,
    pub rx_bytes_per_sec: f64,
    pub tx_bytes_per_sec: f64,
}

#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct MonitorOverview {
    pub hostname: String,
    pub os_name: String,
    pub kernel: String,
    pub arch: String,
    pub uptime_secs: u64,
    pub cpu_model: String,
    pub cpu_cores: u32,
    pub cpu_percent: f32,
    pub cpu_user_percent: f32,
    pub cpu_system_percent: f32,
    pub cpu_iowait_percent: f32,
    pub per_core_percent: Vec<f32>,
    pub load_1: f32,
    pub load_5: f32,
    pub load_15: f32,
    pub mem_total_bytes: u64,
    pub mem_used_bytes: u64,
    pub mem_available_bytes: u64,
    pub mem_buffers_bytes: u64,
    pub mem_cached_bytes: u64,
    pub mem_percent: f32,
    pub swap_total_bytes: u64,
    pub swap_used_bytes: u64,
    pub swap_percent: f32,
    pub net_rx_bytes_per_sec: f64,
    pub net_tx_bytes_per_sec: f64,
    pub net_rx_total_bytes: u64,
    pub net_tx_total_bytes: u64,
    pub net_interfaces: Vec<NetInterfaceStat>,
    pub disk_read_bytes_per_sec: f64,
    pub disk_write_bytes_per_sec: f64,
}

#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct DiskMountStat {
    pub filesystem: String,
    pub mount_point: String,
    pub fs_type: String,
    pub total_bytes: u64,
    pub used_bytes: u64,
    pub available_bytes: u64,
    pub used_percent: f32,
    pub inodes_total: u64,
    pub inodes_used: u64,
    pub inodes_percent: f32,
}

#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ProcessStat {
    pub pid: u32,
    pub ppid: u32,
    pub user: String,
    pub cpu_percent: f32,
    pub mem_percent: f32,
    pub rss_bytes: u64,
    pub state: String,
    pub elapsed: String,
    pub command: String,
}

#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct GpuStat {
    pub index: u32,
    pub name: String,
    pub util_percent: f32,
    pub mem_used_mb: u64,
    pub mem_total_mb: u64,
    pub temp_c: Option<f32>,
    pub power_w: Option<f32>,
}

#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ListeningPortStat {
    pub protocol: String,
    pub address: String,
    pub port: u16,
    pub pid: Option<u32>,
    pub process: String,
}

#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct DockerContainerStat {
    pub id: String,
    pub name: String,
    pub image: String,
    pub state: String,
    pub status: String,
    pub ports: String,
}

#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SystemdServiceStat {
    pub unit: String,
    pub load: String,
    pub active: String,
    pub sub: String,
    pub description: String,
}

#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ServerMonitorSnapshot {
    pub captured_at_ms: i64,
    pub platform: String,
    pub sections: Vec<String>,
    pub overview: MonitorOverview,
    pub disks: Vec<DiskMountStat>,
    pub processes: Vec<ProcessStat>,
    pub gpus: Vec<GpuStat>,
    pub ports: Vec<ListeningPortStat>,
    pub docker_available: bool,
    pub containers: Vec<DockerContainerStat>,
    pub systemd_available: bool,
    pub services: Vec<SystemdServiceStat>,
}

#[derive(Debug, Clone, Copy, Default)]
struct CpuCounter {
    user: u64,
    nice: u64,
    system: u64,
    idle: u64,
    iowait: u64,
    irq: u64,
    softirq: u64,
    steal: u64,
}

impl CpuCounter {
    fn total(self) -> u64 {
        self.user
            .saturating_add(self.nice)
            .saturating_add(self.system)
            .saturating_add(self.idle)
            .saturating_add(self.iowait)
            .saturating_add(self.irq)
            .saturating_add(self.softirq)
            .saturating_add(self.steal)
    }

    fn active(self) -> u64 {
        self.total()
            .saturating_sub(self.idle.saturating_add(self.iowait))
    }

    fn delta_pct(prev: Self, curr: Self) -> (f32, f32, f32, f32) {
        let dt = curr.total().saturating_sub(prev.total());
        if dt == 0 {
            return (0.0, 0.0, 0.0, 0.0);
        }
        let d_active = curr.active().saturating_sub(prev.active());
        let d_user = curr
            .user
            .saturating_add(curr.nice)
            .saturating_sub(prev.user.saturating_add(prev.nice));
        let d_sys = curr
            .system
            .saturating_add(curr.irq)
            .saturating_add(curr.softirq)
            .saturating_sub(
                prev.system
                    .saturating_add(prev.irq)
                    .saturating_add(prev.softirq),
            );
        let d_iowait = curr.iowait.saturating_sub(prev.iowait);
        let pct = |v: u64| ((v as f64 / dt as f64) * 100.0).clamp(0.0, 100.0) as f32;
        (pct(d_active), pct(d_user), pct(d_sys), pct(d_iowait))
    }
}

#[derive(Debug, Clone, Default)]
pub struct MonitorDeltaState {
    last_sample_at: Option<Instant>,
    prev_cpu_total: Option<CpuCounter>,
    prev_cpu_cores: Vec<CpuCounter>,
    prev_net_totals: HashMap<String, (u64, u64)>,
    prev_disk_sectors: Option<(u64, u64)>,
    cached_sys_info: Option<(String, String, String, String, String, u32)>,
}

impl MonitorDeltaState {
    pub fn has_cpu_baseline(&self) -> bool {
        self.prev_cpu_total.is_some()
    }

    pub fn has_sys_info(&self) -> bool {
        self.cached_sys_info.is_some()
    }
}

/// Builds a single-RTT POSIX/Linux monitoring probe script for the requested sections.
/// Supported section names: `"overview"`, `"disks"`, `"processes"`, `"ports"`, `"services"`, `"gpu"`.
pub fn build_monitor_probe_command(
    sections: &[&str],
    include_sys_info: bool,
    need_cpu_baseline: bool,
) -> String {
    let want: HashSet<&str> = sections.iter().copied().collect();
    let want_overview = want.is_empty() || want.contains("overview") || want.contains("summary");
    let want_disks = want.contains("disks") || want.contains("summary") || want.contains("overview");
    let want_inodes = want.contains("disks");
    let want_processes = want.contains("processes");
    let want_gpu = want.contains("gpu") || want.contains("overview");
    let want_ports = want.contains("ports");
    let want_services = want.contains("services");

    let mut s = String::with_capacity(2048);
    s.push_str("LC_ALL=C; export LC_ALL; ");

    if include_sys_info {
        s.push_str(&format!("printf '{SEC_SYS}\\n'; "));
        s.push_str("printf 'UNAME:%s\\n' \"$(uname -srmn 2>/dev/null || uname -a 2>/dev/null)\"; ");
        s.push_str("if [ -r /etc/os-release ]; then grep -m1 '^PRETTY_NAME=' /etc/os-release 2>/dev/null | sed 's/^PRETTY_NAME=//;s/\"//g' | sed 's/^/OS:/'; fi; ");
        s.push_str("if [ -r /proc/uptime ]; then printf 'UPTIME:%s\\n' \"$(cut -d' ' -f1 /proc/uptime 2>/dev/null)\"; fi; ");
        s.push_str("if [ -r /proc/cpuinfo ]; then grep -m1 -E '^(model name|Hardware|Processor)' /proc/cpuinfo 2>/dev/null | sed 's/^[^:]*:[[:space:]]*/CPUMODEL:/'; printf 'CPUCORES:%s\\n' \"$(nproc 2>/dev/null || grep -c '^processor' /proc/cpuinfo 2>/dev/null || echo 1)\"; fi; ");
    } else if want_overview {
        s.push_str(&format!("printf '{SEC_SYS}\\n'; "));
        s.push_str("if [ -r /proc/uptime ]; then printf 'UPTIME:%s\\n' \"$(cut -d' ' -f1 /proc/uptime 2>/dev/null)\"; fi; ");
    }

    if want_overview {
        if need_cpu_baseline {
            s.push_str(&format!("if [ -r /proc/stat ]; then printf '{SEC_CPU_BASE}\\n'; grep '^cpu' /proc/stat 2>/dev/null; sleep 0.2 2>/dev/null || sleep 1; fi; "));
        }
        s.push_str(&format!("printf '{SEC_CPU}\\n'; [ -r /proc/stat ] && grep '^cpu' /proc/stat 2>/dev/null || true; "));
        s.push_str(&format!("printf '{SEC_LOAD}\\n'; if [ -r /proc/loadavg ]; then cat /proc/loadavg 2>/dev/null; else uptime 2>/dev/null || true; fi; "));
        s.push_str(&format!("printf '{SEC_MEM}\\n'; [ -r /proc/meminfo ] && cat /proc/meminfo 2>/dev/null || true; "));
        s.push_str(&format!("printf '{SEC_NET}\\n'; [ -r /proc/net/dev ] && cat /proc/net/dev 2>/dev/null || true; "));
    }

    if want_overview || want_disks {
        s.push_str(&format!("printf '{SEC_DISKSTATS}\\n'; [ -r /proc/diskstats ] && cat /proc/diskstats 2>/dev/null || true; "));
    }

    if want_disks {
        s.push_str(&format!("printf '{SEC_DF}\\n'; df -PTB1 -x tmpfs -x devtmpfs -x squashfs -x overlay -x devfs 2>/dev/null || df -Pk 2>/dev/null || true; "));
    }
    if want_inodes {
        s.push_str(&format!("printf '{SEC_DFI}\\n'; df -Pi -x tmpfs -x devtmpfs -x squashfs -x overlay 2>/dev/null || df -Pi 2>/dev/null || true; "));
    }

    if want_gpu {
        s.push_str(&format!(
            "printf '{SEC_GPU}\\n'; if command -v nvidia-smi >/dev/null 2>&1; then nvidia-smi --query-gpu=index,name,utilization.gpu,memory.used,memory.total,temperature.gpu,power.draw --format=csv,noheader,nounits 2>/dev/null || true; fi; "
        ));
    }

    if want_processes {
        s.push_str(&format!(
            "printf '{SEC_PS}\\n'; (ps -eo pid=,ppid=,user=,%cpu=,%mem=,rss=,stat=,etime=,args= --sort=-%cpu 2>/dev/null || ps -eo pid=,ppid=,user=,pcpu=,pmem=,rss=,stat=,etime=,args= 2>/dev/null) | head -n 80; "
        ));
    }

    if want_ports {
        s.push_str(&format!(
            "printf '{SEC_PORTS}\\n'; if command -v ss >/dev/null 2>&1; then ss -tulnpH 2>/dev/null || ss -tulnH 2>/dev/null || true; elif command -v netstat >/dev/null 2>&1; then netstat -tulnp 2>/dev/null || netstat -tuln 2>/dev/null || true; fi; "
        ));
    }

    if want_services {
        s.push_str(&format!(
            "printf '{SEC_DOCKER}\\n'; if command -v docker >/dev/null 2>&1; then printf '__DOCKER_OK__\\n'; docker ps -a --format '{{{{.ID}}}}\\t{{{{.Names}}}}\\t{{{{.Image}}}}\\t{{{{.State}}}}\\t{{{{.Status}}}}\\t{{{{.Ports}}}}' 2>/dev/null | head -n 60 || true; fi; "
        ));
        s.push_str(&format!(
            "printf '{SEC_SYSTEMD}\\n'; if command -v systemctl >/dev/null 2>&1; then printf '__SYSTEMD_OK__\\n'; systemctl list-units --type=service --all --no-pager --no-legend 2>/dev/null | head -n 120 || true; fi; "
        ));
    }

    s
}

pub fn parse_monitor_output(
    stdout: &str,
    sections_requested: Vec<String>,
    delta: &mut MonitorDeltaState,
) -> ServerMonitorSnapshot {
    let now_instant = Instant::now();
    let elapsed_secs = delta
        .last_sample_at
        .map(|prev| now_instant.duration_since(prev).as_secs_f64().max(0.1));

    let mut blocks: HashMap<&str, Vec<&str>> = HashMap::new();
    let mut current_sec: Option<&str> = None;

    for raw in stdout.lines() {
        let line = raw.trim_end_matches('\r');
        if line.starts_with("===ORBIT_MON_") && line.ends_with("===") {
            current_sec = Some(line);
            blocks.entry(line).or_default();
            continue;
        }
        if let Some(sec) = current_sec {
            blocks.entry(sec).or_default().push(line);
        }
    }

    let mut snap = ServerMonitorSnapshot {
        captured_at_ms: SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .map(|d| d.as_millis() as i64)
            .unwrap_or(0),
        platform: "linux".into(),
        sections: sections_requested,
        ..Default::default()
    };

    // Restore cached static system info first.
    if let Some((hostname, os_name, kernel, arch, cpu_model, cpu_cores)) = &delta.cached_sys_info {
        snap.overview.hostname = hostname.clone();
        snap.overview.os_name = os_name.clone();
        snap.overview.kernel = kernel.clone();
        snap.overview.arch = arch.clone();
        snap.overview.cpu_model = cpu_model.clone();
        snap.overview.cpu_cores = *cpu_cores;
    }

    // 1. System Info
    if let Some(lines) = blocks.get(SEC_SYS) {
        let mut saw_uname = false;
        for line in lines {
            if let Some(rest) = line.strip_prefix("UNAME:") {
                let parts: Vec<&str> = rest.split_whitespace().collect();
                if !parts.is_empty() {
                    saw_uname = true;
                    let sys = parts[0].to_ascii_lowercase();
                    if sys.contains("darwin") {
                        snap.platform = "darwin".into();
                    } else if !sys.contains("linux") {
                        snap.platform = sys;
                    }
                    if parts.len() >= 4 {
                        // uname -srmn => sysname nodename release machine
                        snap.overview.hostname = parts[1].to_string();
                        snap.overview.kernel = parts[2].to_string();
                        snap.overview.arch = parts[3].to_string();
                    } else if parts.len() >= 3 {
                        snap.overview.hostname = parts[1].to_string();
                        snap.overview.kernel = parts[2].to_string();
                    }
                }
            } else if let Some(os) = line.strip_prefix("OS:") {
                let t = os.trim();
                if !t.is_empty() {
                    snap.overview.os_name = t.to_string();
                }
            } else if let Some(up) = line.strip_prefix("UPTIME:") {
                if let Ok(secs) = up.trim().parse::<f64>() {
                    snap.overview.uptime_secs = secs.max(0.0) as u64;
                }
            } else if let Some(model) = line.strip_prefix("CPUMODEL:") {
                let t = model.trim();
                if !t.is_empty() {
                    snap.overview.cpu_model = t.to_string();
                }
            } else if let Some(cores) = line.strip_prefix("CPUCORES:") {
                if let Ok(n) = cores.trim().parse::<u32>() {
                    snap.overview.cpu_cores = n;
                }
            }
        }
        if saw_uname {
            delta.cached_sys_info = Some((
                snap.overview.hostname.clone(),
                snap.overview.os_name.clone(),
                snap.overview.kernel.clone(),
                snap.overview.arch.clone(),
                snap.overview.cpu_model.clone(),
                snap.overview.cpu_cores,
            ));
        }
    }

    // 2. CPU baseline (if first sample) & current CPU counters
    if let Some(base_lines) = blocks.get(SEC_CPU_BASE) {
        let (base_total, base_cores) = parse_proc_stat_lines(base_lines);
        if base_total.is_some() {
            delta.prev_cpu_total = base_total;
            delta.prev_cpu_cores = base_cores;
        }
    }
    if let Some(cpu_lines) = blocks.get(SEC_CPU) {
        let (curr_total, curr_cores) = parse_proc_stat_lines(cpu_lines);
        if snap.overview.cpu_cores == 0 && !curr_cores.is_empty() {
            snap.overview.cpu_cores = curr_cores.len() as u32;
        }
        if let Some(curr) = curr_total {
            if let Some(prev) = delta.prev_cpu_total {
                let (total_p, user_p, sys_p, io_p) = CpuCounter::delta_pct(prev, curr);
                snap.overview.cpu_percent = round1(total_p);
                snap.overview.cpu_user_percent = round1(user_p);
                snap.overview.cpu_system_percent = round1(sys_p);
                snap.overview.cpu_iowait_percent = round1(io_p);
            }
            delta.prev_cpu_total = Some(curr);
        }
        if !curr_cores.is_empty() {
            if delta.prev_cpu_cores.len() == curr_cores.len() {
                snap.overview.per_core_percent = delta
                    .prev_cpu_cores
                    .iter()
                    .zip(curr_cores.iter())
                    .map(|(p, c)| round1(CpuCounter::delta_pct(*p, *c).0))
                    .collect();
            }
            delta.prev_cpu_cores = curr_cores;
        }
    }

    // 3. Load average
    if let Some(load_lines) = blocks.get(SEC_LOAD) {
        if let Some(first) = load_lines.iter().find(|l| !l.trim().is_empty()) {
            let parts: Vec<&str> = first.split_whitespace().collect();
            if parts.len() >= 3 {
                if let (Ok(l1), Ok(l5), Ok(l15)) = (
                    parts[0].parse::<f32>(),
                    parts[1].parse::<f32>(),
                    parts[2].parse::<f32>(),
                ) {
                    snap.overview.load_1 = l1;
                    snap.overview.load_5 = l5;
                    snap.overview.load_15 = l15;
                }
            }
        }
    }

    // 4. Memory (/proc/meminfo)
    if let Some(mem_lines) = blocks.get(SEC_MEM) {
        let mut kv: HashMap<&str, u64> = HashMap::new();
        for line in mem_lines {
            if let Some((k, rest)) = line.split_once(':') {
                let num = rest
                    .split_whitespace()
                    .next()
                    .and_then(|v| v.parse::<u64>().ok());
                if let Some(kb) = num {
                    kv.insert(k.trim(), kb.saturating_mul(1024));
                }
            }
        }
        let total = kv.get("MemTotal").copied().unwrap_or(0);
        let free = kv.get("MemFree").copied().unwrap_or(0);
        let buffers = kv.get("Buffers").copied().unwrap_or(0);
        let cached = kv
            .get("Cached")
            .copied()
            .unwrap_or(0)
            .saturating_add(kv.get("SReclaimable").copied().unwrap_or(0));
        let available = kv
            .get("MemAvailable")
            .copied()
            .unwrap_or_else(|| free.saturating_add(buffers).saturating_add(cached).min(total));
        let used = total.saturating_sub(available);

        let swap_total = kv.get("SwapTotal").copied().unwrap_or(0);
        let swap_free = kv.get("SwapFree").copied().unwrap_or(0);
        let swap_used = swap_total.saturating_sub(swap_free);

        snap.overview.mem_total_bytes = total;
        snap.overview.mem_available_bytes = available;
        snap.overview.mem_used_bytes = used;
        snap.overview.mem_buffers_bytes = buffers;
        snap.overview.mem_cached_bytes = cached;
        snap.overview.mem_percent = if total > 0 {
            round1(((used as f64 / total as f64) * 100.0) as f32)
        } else {
            0.0
        };
        snap.overview.swap_total_bytes = swap_total;
        snap.overview.swap_used_bytes = swap_used;
        snap.overview.swap_percent = if swap_total > 0 {
            round1(((swap_used as f64 / swap_total as f64) * 100.0) as f32)
        } else {
            0.0
        };
    }

    // 5. Network (/proc/net/dev)
    if let Some(net_lines) = blocks.get(SEC_NET) {
        let mut total_rx_rate = 0.0f64;
        let mut total_tx_rate = 0.0f64;
        let mut total_rx_bytes = 0u64;
        let mut total_tx_bytes = 0u64;
        let mut next_net_map: HashMap<String, (u64, u64)> = HashMap::new();

        for line in net_lines {
            let Some((iface_raw, rest)) = line.split_once(':') else {
                continue;
            };
            let iface = iface_raw.trim();
            if iface.is_empty() || iface == "lo" || iface.starts_with("veth") {
                continue;
            }
            let cols: Vec<&str> = rest.split_whitespace().collect();
            if cols.len() < 10 {
                continue;
            }
            let rx: u64 = cols[0].parse().unwrap_or(0);
            let tx: u64 = cols[8].parse().unwrap_or(0);
            let (rx_rate, tx_rate) = if let (Some(dt), Some(&(prx, ptx))) =
                (elapsed_secs, delta.prev_net_totals.get(iface))
            {
                (
                    rx.saturating_sub(prx) as f64 / dt,
                    tx.saturating_sub(ptx) as f64 / dt,
                )
            } else {
                (0.0, 0.0)
            };
            total_rx_bytes = total_rx_bytes.saturating_add(rx);
            total_tx_bytes = total_tx_bytes.saturating_add(tx);
            total_rx_rate += rx_rate;
            total_tx_rate += tx_rate;
            next_net_map.insert(iface.to_string(), (rx, tx));
            snap.overview.net_interfaces.push(NetInterfaceStat {
                name: iface.to_string(),
                rx_bytes: rx,
                tx_bytes: tx,
                rx_bytes_per_sec: rx_rate,
                tx_bytes_per_sec: tx_rate,
            });
        }
        delta.prev_net_totals = next_net_map;
        snap.overview.net_rx_total_bytes = total_rx_bytes;
        snap.overview.net_tx_total_bytes = total_tx_bytes;
        snap.overview.net_rx_bytes_per_sec = total_rx_rate;
        snap.overview.net_tx_bytes_per_sec = total_tx_rate;
    }

    // 6. Disk I/O (/proc/diskstats)
    if let Some(ds_lines) = blocks.get(SEC_DISKSTATS) {
        let mut read_sectors = 0u64;
        let mut write_sectors = 0u64;
        for line in ds_lines {
            let cols: Vec<&str> = line.split_whitespace().collect();
            if cols.len() < 10 {
                continue;
            }
            let dev = cols[2];
            if !is_primary_block_device(dev) {
                continue;
            }
            read_sectors = read_sectors.saturating_add(cols[5].parse().unwrap_or(0));
            write_sectors = write_sectors.saturating_add(cols[9].parse().unwrap_or(0));
        }
        if let (Some(dt), Some((prev_r, prev_w))) = (elapsed_secs, delta.prev_disk_sectors) {
            snap.overview.disk_read_bytes_per_sec =
                (read_sectors.saturating_sub(prev_r) as f64 * 512.0) / dt;
            snap.overview.disk_write_bytes_per_sec =
                (write_sectors.saturating_sub(prev_w) as f64 * 512.0) / dt;
        }
        delta.prev_disk_sectors = Some((read_sectors, write_sectors));
    }

    // 7. Disk mounts (df -PTB1 / df -Pk) + Inodes (df -Pi)
    if let Some(df_lines) = blocks.get(SEC_DF) {
        let mut inode_map: HashMap<String, (u64, u64, f32)> = HashMap::new();
        if let Some(dfi_lines) = blocks.get(SEC_DFI) {
            for line in dfi_lines.iter().skip(1) {
                let cols: Vec<&str> = line.split_whitespace().collect();
                if cols.len() >= 6 {
                    let mount = cols[5..].join(" ");
                    let itotal = cols[1].parse::<u64>().unwrap_or(0);
                    let iused = cols[2].parse::<u64>().unwrap_or(0);
                    let ipct = cols[4]
                        .trim_end_matches('%')
                        .parse::<f32>()
                        .unwrap_or_else(|_| {
                            if itotal > 0 {
                                round1(((iused as f64 / itotal as f64) * 100.0) as f32)
                            } else {
                                0.0
                            }
                        });
                    inode_map.insert(mount, (itotal, iused, ipct));
                }
            }
        }

        let header = df_lines.first().copied().unwrap_or("");
        let has_type_col = header.contains("Type");
        let is_kib = !header.contains("1B-blocks") && header.contains("1024-blocks");
        let mult: u64 = if is_kib { 1024 } else { 1 };

        let mut seen_mounts: HashSet<String> = HashSet::new();
        for line in df_lines.iter().skip(1) {
            let cols: Vec<&str> = line.split_whitespace().collect();
            let (fs, fs_type, total, used, avail, pct_str, mount) = if has_type_col && cols.len() >= 7 {
                (
                    cols[0],
                    cols[1],
                    cols[2].parse::<u64>().unwrap_or(0).saturating_mul(mult),
                    cols[3].parse::<u64>().unwrap_or(0).saturating_mul(mult),
                    cols[4].parse::<u64>().unwrap_or(0).saturating_mul(mult),
                    cols[5],
                    cols[6..].join(" "),
                )
            } else if !has_type_col && cols.len() >= 6 {
                (
                    cols[0],
                    "",
                    cols[1].parse::<u64>().unwrap_or(0).saturating_mul(mult),
                    cols[2].parse::<u64>().unwrap_or(0).saturating_mul(mult),
                    cols[3].parse::<u64>().unwrap_or(0).saturating_mul(mult),
                    cols[4],
                    cols[5..].join(" "),
                )
            } else {
                continue;
            };

            if total == 0 || !seen_mounts.insert(mount.clone()) {
                continue;
            }
            if matches!(fs_type, "tmpfs" | "devtmpfs" | "squashfs" | "overlay") {
                continue;
            }
            let used_pct = pct_str
                .trim_end_matches('%')
                .parse::<f32>()
                .unwrap_or_else(|_| round1(((used as f64 / total as f64) * 100.0) as f32));
            let (itotal, iused, ipct) = inode_map.get(&mount).copied().unwrap_or((0, 0, 0.0));
            snap.disks.push(DiskMountStat {
                filesystem: fs.to_string(),
                mount_point: mount,
                fs_type: fs_type.to_string(),
                total_bytes: total,
                used_bytes: used,
                available_bytes: avail,
                used_percent: used_pct,
                inodes_total: itotal,
                inodes_used: iused,
                inodes_percent: ipct,
            });
        }
    }

    // 8. GPUs (nvidia-smi)
    if let Some(gpu_lines) = blocks.get(SEC_GPU) {
        for line in gpu_lines {
            let trimmed = line.trim();
            if trimmed.is_empty() {
                continue;
            }
            let cols: Vec<&str> = trimmed.split(',').map(str::trim).collect();
            if cols.len() >= 5 {
                let Ok(index) = cols[0].parse::<u32>() else {
                    continue;
                };
                snap.gpus.push(GpuStat {
                    index,
                    name: cols[1].to_string(),
                    util_percent: cols[2].parse().unwrap_or(0.0),
                    mem_used_mb: cols[3].parse().unwrap_or(0),
                    mem_total_mb: cols[4].parse().unwrap_or(0),
                    temp_c: cols.get(5).and_then(|v| v.parse().ok()),
                    power_w: cols.get(6).and_then(|v| v.parse().ok()),
                });
            }
        }
    }

    // 9. Processes (ps)
    if let Some(ps_lines) = blocks.get(SEC_PS) {
        for line in ps_lines {
            let trimmed = line.trim();
            if trimmed.is_empty() {
                continue;
            }
            let mut it = trimmed.split_whitespace();
            let Some(pid) = it.next().and_then(|s| s.parse::<u32>().ok()) else {
                continue;
            };
            let ppid = it.next().and_then(|s| s.parse::<u32>().ok()).unwrap_or(0);
            let user = it.next().unwrap_or("").to_string();
            let cpu = it.next().and_then(|s| s.parse::<f32>().ok()).unwrap_or(0.0);
            let mem = it.next().and_then(|s| s.parse::<f32>().ok()).unwrap_or(0.0);
            let rss_kb = it.next().and_then(|s| s.parse::<u64>().ok()).unwrap_or(0);
            let state = it.next().unwrap_or("").to_string();
            let elapsed = it.next().unwrap_or("").to_string();
            let command: String = it.collect::<Vec<_>>().join(" ");
            if command.is_empty() {
                continue;
            }
            snap.processes.push(ProcessStat {
                pid,
                ppid,
                user,
                cpu_percent: cpu,
                mem_percent: mem,
                rss_bytes: rss_kb.saturating_mul(1024),
                state,
                elapsed,
                command,
            });
        }
    }

    // 10. Listening Ports (ss -tulnpH or netstat -tulnp)
    if let Some(port_lines) = blocks.get(SEC_PORTS) {
        let mut seen: HashSet<(String, String, u16)> = HashSet::new();
        for line in port_lines {
            if let Some(stat) = parse_port_line(line) {
                let key = (stat.protocol.clone(), stat.address.clone(), stat.port);
                if seen.insert(key) {
                    snap.ports.push(stat);
                }
            }
        }
        snap.ports.sort_by(|a, b| a.port.cmp(&b.port).then_with(|| a.protocol.cmp(&b.protocol)));
    }

    // 11. Docker Containers
    if let Some(docker_lines) = blocks.get(SEC_DOCKER) {
        for line in docker_lines {
            if line.trim() == "__DOCKER_OK__" {
                snap.docker_available = true;
                continue;
            }
            let parts: Vec<&str> = line.split('\t').collect();
            if parts.len() >= 5 {
                snap.containers.push(DockerContainerStat {
                    id: parts[0].to_string(),
                    name: parts[1].to_string(),
                    image: parts[2].to_string(),
                    state: parts[3].to_string(),
                    status: parts[4].to_string(),
                    ports: parts.get(5).copied().unwrap_or("").to_string(),
                });
            }
        }
    }

    // 12. systemd Services
    if let Some(sd_lines) = blocks.get(SEC_SYSTEMD) {
        for line in sd_lines {
            let trimmed = line.trim();
            if trimmed == "__SYSTEMD_OK__" {
                snap.systemd_available = true;
                continue;
            }
            if trimmed.is_empty() {
                continue;
            }
            // Strip leading status glyph (●) if present.
            let clean = trimmed.trim_start_matches('●').trim();
            let mut it = clean.split_whitespace();
            let Some(unit) = it.next() else { continue };
            if !unit.ends_with(".service") {
                continue;
            }
            let load = it.next().unwrap_or("").to_string();
            let active = it.next().unwrap_or("").to_string();
            let sub = it.next().unwrap_or("").to_string();
            let description = it.collect::<Vec<_>>().join(" ");
            snap.services.push(SystemdServiceStat {
                unit: unit.to_string(),
                load,
                active,
                sub,
                description,
            });
        }
    }

    if blocks.contains_key(SEC_CPU) || blocks.contains_key(SEC_NET) || blocks.contains_key(SEC_DISKSTATS) {
        delta.last_sample_at = Some(now_instant);
    }

    snap
}

fn parse_proc_stat_lines(lines: &[&str]) -> (Option<CpuCounter>, Vec<CpuCounter>) {
    let mut total = None;
    let mut cores = Vec::new();
    for line in lines {
        let cols: Vec<&str> = line.split_whitespace().collect();
        if cols.len() < 5 {
            continue;
        }
        let label = cols[0];
        let counter = CpuCounter {
            user: cols[1].parse().unwrap_or(0),
            nice: cols[2].parse().unwrap_or(0),
            system: cols[3].parse().unwrap_or(0),
            idle: cols[4].parse().unwrap_or(0),
            iowait: cols.get(5).and_then(|s| s.parse().ok()).unwrap_or(0),
            irq: cols.get(6).and_then(|s| s.parse().ok()).unwrap_or(0),
            softirq: cols.get(7).and_then(|s| s.parse().ok()).unwrap_or(0),
            steal: cols.get(8).and_then(|s| s.parse().ok()).unwrap_or(0),
        };
        if label == "cpu" {
            total = Some(counter);
        } else if label.starts_with("cpu") && label[3..].chars().all(|c| c.is_ascii_digit()) {
            cores.push(counter);
        }
    }
    (total, cores)
}

fn is_primary_block_device(dev: &str) -> bool {
    if dev.starts_with("loop") || dev.starts_with("ram") || dev.starts_with("dm-") {
        return false;
    }
    // nvme0n1 (not nvme0n1p1)
    if dev.starts_with("nvme") {
        return !dev.contains('p');
    }
    // sdX / vdX / xvdX / hdX (whole disk without trailing digit)
    if dev.starts_with("sd")
        || dev.starts_with("vd")
        || dev.starts_with("xvd")
        || dev.starts_with("hd")
    {
        return !dev.chars().last().is_some_and(|c| c.is_ascii_digit());
    }
    false
}

fn parse_port_line(line: &str) -> Option<ListeningPortStat> {
    let trimmed = line.trim();
    if trimmed.is_empty()
        || trimmed.starts_with("Proto")
        || trimmed.starts_with("Active")
        || trimmed.starts_with("Netid")
    {
        return None;
    }
    let cols: Vec<&str> = trimmed.split_whitespace().collect();
    if cols.len() < 5 {
        return None;
    }
    let proto = cols[0].to_ascii_lowercase();
    if !proto.starts_with("tcp") && !proto.starts_with("udp") {
        return None;
    }

    // `ss -tulnpH`: Netid State Recv-Q Send-Q Local_Address:Port Peer_Address:Port [users:(("proc",pid=123,...))]
    // `netstat -tulnp`: Proto Recv-Q Send-Q Local_Address Foreign_Address [State] [PID/Program]
    let (local_ep, tail) = if cols.len() >= 6 && (cols[1] == "LISTEN" || cols[1] == "UNCONN") {
        // `ss` omits the optional process column for users without the
        // required privileges. In that case there are exactly six columns.
        // Keep parsing the endpoint instead of slicing past the end.
        (cols[4], cols.get(6..).map(|rest| rest.join(" ")).unwrap_or_default())
    } else if cols.len() >= 4 && cols[3].contains(':') {
        let rest_idx = if cols.len() >= 6 && cols[5] == "LISTEN" { 6 } else { 5 };
        (cols[3], cols.get(rest_idx..).map(|s| s.join(" ")).unwrap_or_default())
    } else {
        return None;
    };

    let (address, port) = split_endpoint_host_port(local_ep)?;
    let (pid, process) = extract_port_process(&tail);

    Some(ListeningPortStat {
        protocol: proto,
        address,
        port,
        pid,
        process,
    })
}

fn split_endpoint_host_port(ep: &str) -> Option<(String, u16)> {
    let ep = ep.trim();
    let idx = ep.rfind(':')?;
    let port: u16 = ep[idx + 1..].parse().ok()?;
    let host_raw = ep[..idx].trim_start_matches('[').trim_end_matches(']');
    // Strip interface scope like `127.0.0.53%lo`
    let host_clean = host_raw.split('%').next().unwrap_or(host_raw);
    let normalized = match host_clean {
        "" | "*" | "0.0.0.0" => "0.0.0.0".to_string(),
        "::" => "::".to_string(),
        other => other.to_string(),
    };
    Some((normalized, port))
}

fn extract_port_process(tail: &str) -> (Option<u32>, String) {
    // Format from `ss`: users:(("nginx",pid=1234,fd=6))
    if let Some(q1) = tail.find("((\"") {
        let after = &tail[q1 + 3..];
        let proc_name = after.split('"').next().unwrap_or("").to_string();
        let pid = after
            .find("pid=")
            .and_then(|p| {
                after[p + 4..]
                    .split(|c: char| !c.is_ascii_digit())
                    .next()
                    .and_then(|n| n.parse::<u32>().ok())
            });
        return (pid, proc_name);
    }
    // Format from `netstat`: 1234/nginx
    for token in tail.split_whitespace() {
        if let Some((pid_s, name)) = token.split_once('/') {
            if let Ok(pid) = pid_s.parse::<u32>() {
                return (Some(pid), name.trim_end_matches(':').to_string());
            }
        }
    }
    (None, String::new())
}

fn round1(v: f32) -> f32 {
    (v * 10.0).round() / 10.0
}

pub fn build_kill_process_command(pid: u32, force: bool) -> Result<String, String> {
    if pid <= 1 {
        return Err("禁止终止 PID 0 或 PID 1 系统关键进程".into());
    }
    let sig = if force { "-KILL" } else { "-TERM" };
    Ok(format!("kill {sig} {pid}"))
}

pub fn validate_container_id(id: &str) -> Result<String, String> {
    let trimmed = id.trim();
    if trimmed.is_empty() || trimmed.len() > 128 {
        return Err("无效的容器 ID 或名称".into());
    }
    if !trimmed
        .chars()
        .all(|c| c.is_ascii_alphanumeric() || matches!(c, '_' | '-' | '.'))
    {
        return Err("容器标识包含非法字符".into());
    }
    Ok(trimmed.to_string())
}

pub fn build_docker_action_command(container_id: &str, action: &str) -> Result<String, String> {
    let id = validate_container_id(container_id)?;
    let verb = match action.trim() {
        "start" => "start",
        "stop" => "stop",
        "restart" => "restart",
        other => return Err(format!("不支持的 Docker 操作: {other}")),
    };
    Ok(format!("docker {verb} {}", shell_quote(&id)))
}

pub fn build_docker_logs_exec_command(container_id: &str) -> Result<String, String> {
    let id = validate_container_id(container_id)?;
    Ok(format!(" exec docker logs -f --tail 200 {}", shell_quote(&id)))
}

pub fn build_docker_shell_exec_command(container_id: &str) -> Result<String, String> {
    let id = validate_container_id(container_id)?;
    Ok(format!(
        " exec docker exec -it {} sh -c 'command -v bash >/dev/null 2>&1 && exec bash || exec sh'",
        shell_quote(&id)
    ))
}

pub fn validate_systemd_unit(unit: &str) -> Result<String, String> {
    let trimmed = unit.trim();
    if trimmed.is_empty() || trimmed.len() > 160 {
        return Err("无效的 systemd 服务名".into());
    }
    if !trimmed
        .chars()
        .all(|c| c.is_ascii_alphanumeric() || matches!(c, '.' | '_' | '-' | '@' | ':'))
    {
        return Err("systemd 服务名包含非法字符".into());
    }
    Ok(trimmed.to_string())
}

pub fn build_systemd_action_command(unit: &str, action: &str) -> Result<String, String> {
    let unit = validate_systemd_unit(unit)?;
    let verb = match action.trim() {
        "start" => "start",
        "stop" => "stop",
        "restart" => "restart",
        "reload" => "reload",
        other => return Err(format!("不支持的 systemd 操作: {other}")),
    };
    Ok(format!("systemctl {verb} {}", shell_quote(&unit)))
}

pub fn build_systemd_logs_exec_command(unit: &str) -> Result<String, String> {
    let unit = validate_systemd_unit(unit)?;
    Ok(format!(
        " exec journalctl -u {} -n 200 -f",
        shell_quote(&unit)
    ))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_complete_linux_monitor_probe_output() {
        let sample = concat!(
            "===ORBIT_MON_SYS===\n",
            "UNAME:Linux prod-api 6.8.0-45-generic x86_64\n",
            "OS:Ubuntu 24.04.1 LTS\n",
            "UPTIME:86412.55\n",
            "CPUMODEL:AMD EPYC 7763 64-Core Processor\n",
            "CPUCORES:4\n",
            "===ORBIT_MON_CPU_BASE===\n",
            "cpu  1000 0 500 8500 0 0 0 0 0 0\n",
            "cpu0 500 0 250 4250 0 0 0 0 0 0\n",
            "cpu1 500 0 250 4250 0 0 0 0 0 0\n",
            "===ORBIT_MON_CPU===\n",
            "cpu  1040 0 510 8550 0 0 0 0 0 0\n",
            "cpu0 530 0 260 4260 0 0 0 0 0 0\n",
            "cpu1 510 0 250 4290 0 0 0 0 0 0\n",
            "===ORBIT_MON_LOAD===\n",
            "1.25 0.90 0.75 2/412 12345\n",
            "===ORBIT_MON_MEM===\n",
            "MemTotal:       16384000 kB\n",
            "MemFree:         2048000 kB\n",
            "MemAvailable:    8192000 kB\n",
            "Buffers:          512000 kB\n",
            "Cached:          4096000 kB\n",
            "SwapTotal:       4096000 kB\n",
            "SwapFree:        3072000 kB\n",
            "===ORBIT_MON_NET===\n",
            "Inter-|   Receive\n",
            "    lo: 100 1 0 0 0 0 0 0 100 1 0 0 0 0 0 0\n",
            "  eth0: 1000000 100 0 0 0 0 0 0 500000 50 0 0 0 0 0 0\n",
            "===ORBIT_MON_DISKSTATS===\n",
            " 259 0 nvme0n1 10 0 2000 0 5 0 1000 0 0 0 0\n",
            " 259 1 nvme0n1p1 10 0 2000 0 5 0 1000 0 0 0 0\n",
            "===ORBIT_MON_DF===\n",
            "Filesystem     Type  1B-blocks        Used   Available Capacity Mounted on\n",
            "/dev/nvme0n1p1 ext4 100000000000 45000000000 55000000000      45% /\n",
            "===ORBIT_MON_DFI===\n",
            "Filesystem     Inodes  IUsed   IFree IUse% Mounted on\n",
            "/dev/nvme0n1p1 1000000 120000 880000   12% /\n",
            "===ORBIT_MON_GPU===\n",
            "0, NVIDIA RTX 4090, 68, 12288, 24576, 64, 285.4\n",
            "===ORBIT_MON_PS===\n",
            "  1234     1 root     42.5  3.2 524288 Ssl  03:12:00 /usr/bin/python3 train.py --epochs 10\n",
            "===ORBIT_MON_PORTS===\n",
            "tcp LISTEN 0 511 0.0.0.0:8080 0.0.0.0:* users:((\"nginx\",pid=421,fd=6))\n",
            "tcp LISTEN 0 128 [::1]:5432 [::]:* users:((\"postgres\",pid=902,fd=5))\n",
            "===ORBIT_MON_DOCKER===\n",
            "__DOCKER_OK__\n",
            "a1b2c3d4\tredis-cache\tredis:7-alpine\trunning\tUp 3 days\t0.0.0.0:6379->6379/tcp\n",
            "===ORBIT_MON_SYSTEMD===\n",
            "__SYSTEMD_OK__\n",
            "nginx.service loaded active running A high performance web server\n",
        );

        let mut delta = MonitorDeltaState::default();
        let snap = parse_monitor_output(sample, vec!["full".into()], &mut delta);

        assert_eq!(snap.overview.hostname, "prod-api");
        assert_eq!(snap.overview.os_name, "Ubuntu 24.04.1 LTS");
        assert_eq!(snap.overview.uptime_secs, 86412);
        assert_eq!(snap.overview.cpu_cores, 4);
        assert!((snap.overview.cpu_percent - 50.0).abs() < 0.2);
        assert_eq!(snap.overview.per_core_percent.len(), 2);
        assert!((snap.overview.load_1 - 1.25).abs() < 0.01);
        assert!((snap.overview.mem_percent - 50.0).abs() < 0.2);
        assert!((snap.overview.swap_percent - 25.0).abs() < 0.2);
        assert_eq!(snap.overview.net_interfaces.len(), 1);
        assert_eq!(snap.overview.net_interfaces[0].name, "eth0");

        assert_eq!(snap.disks.len(), 1);
        assert_eq!(snap.disks[0].mount_point, "/");
        assert!((snap.disks[0].used_percent - 45.0).abs() < 0.1);
        assert_eq!(snap.disks[0].inodes_used, 120000);
        assert!((snap.disks[0].inodes_percent - 12.0).abs() < 0.1);

        assert_eq!(snap.gpus.len(), 1);
        assert_eq!(snap.gpus[0].name, "NVIDIA RTX 4090");
        assert_eq!(snap.gpus[0].mem_used_mb, 12288);

        assert_eq!(snap.processes.len(), 1);
        assert_eq!(snap.processes[0].pid, 1234);
        assert!(snap.processes[0].command.contains("train.py"));

        assert_eq!(snap.ports.len(), 2);
        assert_eq!(snap.ports[0].port, 5432);
        assert_eq!(snap.ports[0].process, "postgres");
        assert_eq!(snap.ports[1].port, 8080);
        assert_eq!(snap.ports[1].pid, Some(421));

        assert!(snap.docker_available);
        assert_eq!(snap.containers.len(), 1);
        assert_eq!(snap.containers[0].name, "redis-cache");

        assert!(snap.systemd_available);
        assert_eq!(snap.services.len(), 1);
        assert_eq!(snap.services[0].unit, "nginx.service");
    }

    #[test]
    fn validates_action_command_builders_strictly() {
        assert!(build_kill_process_command(0, false).is_err());
        assert!(build_kill_process_command(1, true).is_err());
        assert_eq!(build_kill_process_command(4242, false).unwrap(), "kill -TERM 4242");
        assert_eq!(build_kill_process_command(4242, true).unwrap(), "kill -KILL 4242");

        assert!(build_docker_action_command("bad;id", "restart").is_err());
        assert!(build_docker_action_command("redis-1", "rm").is_err());
        assert_eq!(
            build_docker_action_command("redis-1", "restart").unwrap(),
            "docker restart 'redis-1'"
        );

        assert!(build_systemd_action_command("nginx;rm", "restart").is_err());
        assert_eq!(
            build_systemd_action_command("nginx.service", "reload").unwrap(),
            "systemctl reload 'nginx.service'"
        );
    }

    #[test]
    fn parses_ss_lines_without_optional_process_columns() {
        let sample = concat!(
            "===ORBIT_MON_PORTS===\n",
            // `ss -tulnpH` emits six columns when the process metadata is not
            // available to the current user.
            "udp UNCONN 0 0 127.0.0.54:53 0.0.0.0:*\n",
        );
        let mut delta = MonitorDeltaState::default();
        let snapshot = parse_monitor_output(sample, vec!["ports".into()], &mut delta);

        assert_eq!(snapshot.ports.len(), 1);
        assert_eq!(snapshot.ports[0].protocol, "udp");
        assert_eq!(snapshot.ports[0].address, "127.0.0.54");
        assert_eq!(snapshot.ports[0].port, 53);
        assert_eq!(snapshot.ports[0].pid, None);
    }
}

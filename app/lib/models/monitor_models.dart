class NetInterfaceStatModel {
  const NetInterfaceStatModel({
    required this.name,
    required this.rxBytes,
    required this.txBytes,
    required this.rxBytesPerSec,
    required this.txBytesPerSec,
  });

  final String name;
  final int rxBytes;
  final int txBytes;
  final double rxBytesPerSec;
  final double txBytesPerSec;

  factory NetInterfaceStatModel.fromJson(Map<String, dynamic> j) =>
      NetInterfaceStatModel(
        name: j['name'] as String? ?? '',
        rxBytes: (j['rxBytes'] as num?)?.toInt() ?? 0,
        txBytes: (j['txBytes'] as num?)?.toInt() ?? 0,
        rxBytesPerSec: (j['rxBytesPerSec'] as num?)?.toDouble() ?? 0,
        txBytesPerSec: (j['txBytesPerSec'] as num?)?.toDouble() ?? 0,
      );
}

class MonitorOverviewModel {
  const MonitorOverviewModel({
    this.hostname = '',
    this.osName = '',
    this.kernel = '',
    this.arch = '',
    this.uptimeSecs = 0,
    this.cpuModel = '',
    this.cpuCores = 0,
    this.cpuPercent = 0,
    this.cpuUserPercent = 0,
    this.cpuSystemPercent = 0,
    this.cpuIowaitPercent = 0,
    this.perCorePercent = const [],
    this.load1 = 0,
    this.load5 = 0,
    this.load15 = 0,
    this.memTotalBytes = 0,
    this.memUsedBytes = 0,
    this.memAvailableBytes = 0,
    this.memBuffersBytes = 0,
    this.memCachedBytes = 0,
    this.memPercent = 0,
    this.swapTotalBytes = 0,
    this.swapUsedBytes = 0,
    this.swapPercent = 0,
    this.netRxBytesPerSec = 0,
    this.netTxBytesPerSec = 0,
    this.netRxTotalBytes = 0,
    this.netTxTotalBytes = 0,
    this.netInterfaces = const [],
    this.diskReadBytesPerSec = 0,
    this.diskWriteBytesPerSec = 0,
  });

  final String hostname;
  final String osName;
  final String kernel;
  final String arch;
  final int uptimeSecs;
  final String cpuModel;
  final int cpuCores;
  final double cpuPercent;
  final double cpuUserPercent;
  final double cpuSystemPercent;
  final double cpuIowaitPercent;
  final List<double> perCorePercent;
  final double load1;
  final double load5;
  final double load15;
  final int memTotalBytes;
  final int memUsedBytes;
  final int memAvailableBytes;
  final int memBuffersBytes;
  final int memCachedBytes;
  final double memPercent;
  final int swapTotalBytes;
  final int swapUsedBytes;
  final double swapPercent;
  final double netRxBytesPerSec;
  final double netTxBytesPerSec;
  final int netRxTotalBytes;
  final int netTxTotalBytes;
  final List<NetInterfaceStatModel> netInterfaces;
  final double diskReadBytesPerSec;
  final double diskWriteBytesPerSec;

  factory MonitorOverviewModel.fromJson(
    Map<String, dynamic> j,
  ) => MonitorOverviewModel(
    hostname: j['hostname'] as String? ?? '',
    osName: j['osName'] as String? ?? '',
    kernel: j['kernel'] as String? ?? '',
    arch: j['arch'] as String? ?? '',
    uptimeSecs: (j['uptimeSecs'] as num?)?.toInt() ?? 0,
    cpuModel: j['cpuModel'] as String? ?? '',
    cpuCores: (j['cpuCores'] as num?)?.toInt() ?? 0,
    cpuPercent: (j['cpuPercent'] as num?)?.toDouble() ?? 0,
    cpuUserPercent: (j['cpuUserPercent'] as num?)?.toDouble() ?? 0,
    cpuSystemPercent: (j['cpuSystemPercent'] as num?)?.toDouble() ?? 0,
    cpuIowaitPercent: (j['cpuIowaitPercent'] as num?)?.toDouble() ?? 0,
    perCorePercent: (j['perCorePercent'] as List<dynamic>? ?? const [])
        .whereType<num>()
        .map((e) => e.toDouble())
        .toList(),
    load1: (j['load1'] as num?)?.toDouble() ?? 0,
    load5: (j['load5'] as num?)?.toDouble() ?? 0,
    load15: (j['load15'] as num?)?.toDouble() ?? 0,
    memTotalBytes: (j['memTotalBytes'] as num?)?.toInt() ?? 0,
    memUsedBytes: (j['memUsedBytes'] as num?)?.toInt() ?? 0,
    memAvailableBytes: (j['memAvailableBytes'] as num?)?.toInt() ?? 0,
    memBuffersBytes: (j['memBuffersBytes'] as num?)?.toInt() ?? 0,
    memCachedBytes: (j['memCachedBytes'] as num?)?.toInt() ?? 0,
    memPercent: (j['memPercent'] as num?)?.toDouble() ?? 0,
    swapTotalBytes: (j['swapTotalBytes'] as num?)?.toInt() ?? 0,
    swapUsedBytes: (j['swapUsedBytes'] as num?)?.toInt() ?? 0,
    swapPercent: (j['swapPercent'] as num?)?.toDouble() ?? 0,
    netRxBytesPerSec: (j['netRxBytesPerSec'] as num?)?.toDouble() ?? 0,
    netTxBytesPerSec: (j['netTxBytesPerSec'] as num?)?.toDouble() ?? 0,
    netRxTotalBytes: (j['netRxTotalBytes'] as num?)?.toInt() ?? 0,
    netTxTotalBytes: (j['netTxTotalBytes'] as num?)?.toInt() ?? 0,
    netInterfaces: (j['netInterfaces'] as List<dynamic>? ?? const [])
        .whereType<Map<String, dynamic>>()
        .map(NetInterfaceStatModel.fromJson)
        .toList(),
    diskReadBytesPerSec: (j['diskReadBytesPerSec'] as num?)?.toDouble() ?? 0,
    diskWriteBytesPerSec: (j['diskWriteBytesPerSec'] as num?)?.toDouble() ?? 0,
  );
}

class DiskMountModel {
  const DiskMountModel({
    required this.filesystem,
    required this.mountPoint,
    required this.fsType,
    required this.totalBytes,
    required this.usedBytes,
    required this.availableBytes,
    required this.usedPercent,
    this.inodesTotal = 0,
    this.inodesUsed = 0,
    this.inodesPercent = 0,
  });

  final String filesystem;
  final String mountPoint;
  final String fsType;
  final int totalBytes;
  final int usedBytes;
  final int availableBytes;
  final double usedPercent;
  final int inodesTotal;
  final int inodesUsed;
  final double inodesPercent;

  factory DiskMountModel.fromJson(Map<String, dynamic> j) => DiskMountModel(
    filesystem: j['filesystem'] as String? ?? '',
    mountPoint: j['mountPoint'] as String? ?? '',
    fsType: j['fsType'] as String? ?? '',
    totalBytes: (j['totalBytes'] as num?)?.toInt() ?? 0,
    usedBytes: (j['usedBytes'] as num?)?.toInt() ?? 0,
    availableBytes: (j['availableBytes'] as num?)?.toInt() ?? 0,
    usedPercent: (j['usedPercent'] as num?)?.toDouble() ?? 0,
    inodesTotal: (j['inodesTotal'] as num?)?.toInt() ?? 0,
    inodesUsed: (j['inodesUsed'] as num?)?.toInt() ?? 0,
    inodesPercent: (j['inodesPercent'] as num?)?.toDouble() ?? 0,
  );
}

class ProcessModel {
  const ProcessModel({
    required this.pid,
    required this.ppid,
    required this.user,
    required this.cpuPercent,
    required this.memPercent,
    required this.rssBytes,
    required this.state,
    required this.elapsed,
    required this.command,
  });

  final int pid;
  final int ppid;
  final String user;
  final double cpuPercent;
  final double memPercent;
  final int rssBytes;
  final String state;
  final String elapsed;
  final String command;

  factory ProcessModel.fromJson(Map<String, dynamic> j) => ProcessModel(
    pid: (j['pid'] as num?)?.toInt() ?? 0,
    ppid: (j['ppid'] as num?)?.toInt() ?? 0,
    user: j['user'] as String? ?? '',
    cpuPercent: (j['cpuPercent'] as num?)?.toDouble() ?? 0,
    memPercent: (j['memPercent'] as num?)?.toDouble() ?? 0,
    rssBytes: (j['rssBytes'] as num?)?.toInt() ?? 0,
    state: j['state'] as String? ?? '',
    elapsed: j['elapsed'] as String? ?? '',
    command: j['command'] as String? ?? '',
  );
}

class GpuModel {
  const GpuModel({
    required this.index,
    required this.name,
    required this.utilPercent,
    required this.memUsedMb,
    required this.memTotalMb,
    this.tempC,
    this.powerW,
  });

  final int index;
  final String name;
  final double utilPercent;
  final int memUsedMb;
  final int memTotalMb;
  final double? tempC;
  final double? powerW;

  double get memPercent =>
      memTotalMb > 0 ? (memUsedMb / memTotalMb * 100.0).clamp(0.0, 100.0) : 0.0;

  factory GpuModel.fromJson(Map<String, dynamic> j) => GpuModel(
    index: (j['index'] as num?)?.toInt() ?? 0,
    name: j['name'] as String? ?? '',
    utilPercent: (j['utilPercent'] as num?)?.toDouble() ?? 0,
    memUsedMb: (j['memUsedMb'] as num?)?.toInt() ?? 0,
    memTotalMb: (j['memTotalMb'] as num?)?.toInt() ?? 0,
    tempC: (j['tempC'] as num?)?.toDouble(),
    powerW: (j['powerW'] as num?)?.toDouble(),
  );
}

class ListeningPortModel {
  const ListeningPortModel({
    required this.protocol,
    required this.address,
    required this.port,
    this.pid,
    required this.process,
  });

  final String protocol;
  final String address;
  final int port;
  final int? pid;
  final String process;

  bool get isTcp => protocol.toLowerCase().startsWith('tcp');

  factory ListeningPortModel.fromJson(Map<String, dynamic> j) =>
      ListeningPortModel(
        protocol: j['protocol'] as String? ?? 'tcp',
        address: j['address'] as String? ?? '0.0.0.0',
        port: (j['port'] as num?)?.toInt() ?? 0,
        pid: (j['pid'] as num?)?.toInt(),
        process: j['process'] as String? ?? '',
      );
}

class DockerContainerModel {
  const DockerContainerModel({
    required this.id,
    required this.name,
    required this.image,
    required this.state,
    required this.status,
    required this.ports,
  });

  final String id;
  final String name;
  final String image;
  final String state;
  final String status;
  final String ports;

  bool get isRunning => state.toLowerCase() == 'running';

  factory DockerContainerModel.fromJson(Map<String, dynamic> j) =>
      DockerContainerModel(
        id: j['id'] as String? ?? '',
        name: j['name'] as String? ?? '',
        image: j['image'] as String? ?? '',
        state: j['state'] as String? ?? '',
        status: j['status'] as String? ?? '',
        ports: j['ports'] as String? ?? '',
      );
}

class SystemdServiceModel {
  const SystemdServiceModel({
    required this.unit,
    required this.load,
    required this.active,
    required this.sub,
    required this.description,
  });

  final String unit;
  final String load;
  final String active;
  final String sub;
  final String description;

  bool get isActive => active == 'active';
  bool get isFailed => active == 'failed';

  factory SystemdServiceModel.fromJson(Map<String, dynamic> j) =>
      SystemdServiceModel(
        unit: j['unit'] as String? ?? '',
        load: j['load'] as String? ?? '',
        active: j['active'] as String? ?? '',
        sub: j['sub'] as String? ?? '',
        description: j['description'] as String? ?? '',
      );
}

class ServerMonitorSnapshotModel {
  const ServerMonitorSnapshotModel({
    required this.capturedAtMs,
    required this.platform,
    this.sections = const [],
    this.overview = const MonitorOverviewModel(),
    this.disks = const [],
    this.processes = const [],
    this.gpus = const [],
    this.ports = const [],
    this.dockerAvailable = false,
    this.containers = const [],
    this.systemdAvailable = false,
    this.services = const [],
  });

  final int capturedAtMs;
  final String platform;
  final List<String> sections;
  final MonitorOverviewModel overview;
  final List<DiskMountModel> disks;
  final List<ProcessModel> processes;
  final List<GpuModel> gpus;
  final List<ListeningPortModel> ports;
  final bool dockerAvailable;
  final List<DockerContainerModel> containers;
  final bool systemdAvailable;
  final List<SystemdServiceModel> services;

  DiskMountModel? get rootDisk {
    for (final d in disks) {
      if (d.mountPoint == '/') return d;
    }
    return disks.isNotEmpty ? disks.first : null;
  }

  /// Merges a partial section update into a cached snapshot so switching tabs
  /// never flashes empty lists from unrelated sections.
  ServerMonitorSnapshotModel mergeFrom(ServerMonitorSnapshotModel next) {
    final s = next.sections.toSet();
    final hasOverview =
        s.isEmpty ||
        s.contains('summary') ||
        s.contains('overview') ||
        s.contains('full');
    final hasDisks =
        s.contains('disks') ||
        s.contains('summary') ||
        s.contains('overview') ||
        s.contains('full');
    final hasProcesses = s.contains('processes') || s.contains('full');
    final hasPorts = s.contains('ports') || s.contains('full');
    final hasServices = s.contains('services') || s.contains('full');
    final hasGpu =
        s.contains('gpu') || s.contains('overview') || s.contains('full');

    return ServerMonitorSnapshotModel(
      capturedAtMs: next.capturedAtMs,
      platform: next.platform.isNotEmpty ? next.platform : platform,
      sections: next.sections,
      overview: hasOverview ? next.overview : overview,
      // An explicitly requested section can legitimately be empty, for
      // example when a mount disappears. Preserve the old cache only when the
      // section was not part of this response.
      disks: hasDisks ? next.disks : disks,
      processes: hasProcesses ? next.processes : processes,
      gpus: hasGpu ? next.gpus : gpus,
      ports: hasPorts ? next.ports : ports,
      dockerAvailable: hasServices ? next.dockerAvailable : dockerAvailable,
      containers: hasServices ? next.containers : containers,
      systemdAvailable: hasServices ? next.systemdAvailable : systemdAvailable,
      services: hasServices ? next.services : services,
    );
  }

  factory ServerMonitorSnapshotModel.fromJson(Map<String, dynamic> j) =>
      ServerMonitorSnapshotModel(
        capturedAtMs: (j['capturedAtMs'] as num?)?.toInt() ?? 0,
        platform: j['platform'] as String? ?? 'linux',
        sections: (j['sections'] as List<dynamic>? ?? const [])
            .map((e) => e.toString())
            .toList(),
        overview: j['overview'] is Map<String, dynamic>
            ? MonitorOverviewModel.fromJson(
                j['overview'] as Map<String, dynamic>,
              )
            : const MonitorOverviewModel(),
        disks: (j['disks'] as List<dynamic>? ?? const [])
            .whereType<Map<String, dynamic>>()
            .map(DiskMountModel.fromJson)
            .toList(),
        processes: (j['processes'] as List<dynamic>? ?? const [])
            .whereType<Map<String, dynamic>>()
            .map(ProcessModel.fromJson)
            .toList(),
        gpus: (j['gpus'] as List<dynamic>? ?? const [])
            .whereType<Map<String, dynamic>>()
            .map(GpuModel.fromJson)
            .toList(),
        ports: (j['ports'] as List<dynamic>? ?? const [])
            .whereType<Map<String, dynamic>>()
            .map(ListeningPortModel.fromJson)
            .toList(),
        dockerAvailable: j['dockerAvailable'] == true,
        containers: (j['containers'] as List<dynamic>? ?? const [])
            .whereType<Map<String, dynamic>>()
            .map(DockerContainerModel.fromJson)
            .toList(),
        systemdAvailable: j['systemdAvailable'] == true,
        services: (j['services'] as List<dynamic>? ?? const [])
            .whereType<Map<String, dynamic>>()
            .map(SystemdServiceModel.fromJson)
            .toList(),
      );
}

class MonitorHistoryBuffer {
  MonitorHistoryBuffer({this.capacity = 48});

  final int capacity;
  final List<double> cpu = [];
  final List<double> mem = [];
  final List<double> netRx = [];
  final List<double> netTx = [];

  void push(MonitorOverviewModel o) {
    _append(cpu, o.cpuPercent);
    _append(mem, o.memPercent);
    _append(netRx, o.netRxBytesPerSec);
    _append(netTx, o.netTxBytesPerSec);
  }

  void _append(List<double> list, double value) {
    list.add(value);
    if (list.length > capacity) {
      list.removeAt(0);
    }
  }
}

String formatCompactBytes(num bytes) {
  final v = bytes.toDouble().abs();
  if (v >= 1024 * 1024 * 1024 * 1024) {
    return '${(v / (1024 * 1024 * 1024 * 1024)).toStringAsFixed(1)}T';
  }
  if (v >= 1024 * 1024 * 1024) {
    return '${(v / (1024 * 1024 * 1024)).toStringAsFixed(1)}G';
  }
  if (v >= 1024 * 1024) {
    return '${(v / (1024 * 1024)).toStringAsFixed(1)}M';
  }
  if (v >= 1024) {
    return '${(v / 1024).toStringAsFixed(0)}K';
  }
  return '${v.toStringAsFixed(0)}B';
}

String formatCompactRate(double bytesPerSec) =>
    '${formatCompactBytes(bytesPerSec)}/s';

String formatUptime(int seconds) {
  if (seconds <= 0) return '—';
  final days = seconds ~/ 86400;
  final hours = (seconds % 86400) ~/ 3600;
  final mins = (seconds % 3600) ~/ 60;
  if (days > 0) return '${days}d ${hours}h';
  if (hours > 0) return '${hours}h ${mins}m';
  return '${mins}m';
}

import 'package:path/path.dart' as p;

/// Remote paths use POSIX rules. Pass the local path context for the local pane.
int sftpDirectoryDirection(String from, String to, {p.Context? pathContext}) {
  final paths = pathContext ?? p.posix;

  int depth(String path) {
    final normalized = paths.normalize(path);
    if (normalized == '.' || normalized == '~') return 0;
    final root = paths.rootPrefix(normalized);
    return paths.split(normalized).length - (root.isEmpty ? 0 : 1);
  }

  return depth(to) < depth(from) ? -1 : 1;
}

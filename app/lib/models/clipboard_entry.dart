enum ClipboardEntrySource {
  terminal,
  handbook,
  sftp,
  app,
  system;

  static ClipboardEntrySource fromName(String? raw) {
    return switch (raw) {
      'terminal' => ClipboardEntrySource.terminal,
      'handbook' => ClipboardEntrySource.handbook,
      'sftp' => ClipboardEntrySource.sftp,
      'system' => ClipboardEntrySource.system,
      _ => ClipboardEntrySource.app,
    };
  }
}

class ClipboardEntryModel {
  const ClipboardEntryModel({
    required this.id,
    required this.text,
    required this.copiedAt,
    this.source = ClipboardEntrySource.app,
    this.pinned = false,
  });

  final String id;
  final String text;
  final DateTime copiedAt;
  final ClipboardEntrySource source;
  final bool pinned;

  int get charCount => text.length;

  int get lineCount => text.isEmpty ? 0 : '\n'.allMatches(text).length + 1;

  bool get isMultiline => lineCount > 1;

  /// Single-line compact preview with collapsed whitespace for list rows.
  String get preview {
    final collapsed = text.replaceAll(RegExp(r'\s+'), ' ').trim();
    return collapsed.isEmpty ? text : collapsed;
  }

  ClipboardEntryModel copyWith({
    String? id,
    String? text,
    DateTime? copiedAt,
    ClipboardEntrySource? source,
    bool? pinned,
  }) {
    return ClipboardEntryModel(
      id: id ?? this.id,
      text: text ?? this.text,
      copiedAt: copiedAt ?? this.copiedAt,
      source: source ?? this.source,
      pinned: pinned ?? this.pinned,
    );
  }

  factory ClipboardEntryModel.fromJson(Map<String, dynamic> j) {
    final rawTime = j['copiedAt'] as String?;
    final parsed = rawTime != null ? DateTime.tryParse(rawTime) : null;
    return ClipboardEntryModel(
      id: j['id'] as String? ?? '',
      text: j['text'] as String? ?? '',
      copiedAt: (parsed ?? DateTime.now()).toLocal(),
      source: ClipboardEntrySource.fromName(j['source'] as String?),
      pinned: j['pinned'] as bool? ?? false,
    );
  }

  Map<String, dynamic> toJson() => {
        'id': id,
        'text': text,
        'copiedAt': copiedAt.toUtc().toIso8601String(),
        'source': source.name,
        'pinned': pinned,
      };
}

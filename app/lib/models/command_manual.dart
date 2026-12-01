import 'dart:convert';

import 'package:flutter/services.dart';

typedef ManualOption = ({String flag, String description, String? example});
typedef ManualExample = ({
  String title,
  String code,
  String explanation,
  String? note,
});

class CommandManual {
  CommandManual._(Map<String, dynamic> json)
    : command = json['command'] as String,
      category = json['category'] as String,
      summary = json['summary'] as String,
      platform = json['platform'] as String,
      syntax = json['syntax'] as String,
      options = [
        for (final option in json['options'] as List)
          (
            flag: option['flag'] as String,
            description: option['description'] as String,
            example: option['example'] as String?,
          ),
      ],
      examples = [
        for (final example in json['examples'] as List)
          (
            title: example['title'] as String,
            code: example['code'] as String,
            explanation: example['explanation'] as String,
            note: example['note'] as String?,
          ),
      ];

  final String command;
  final String category;
  final String summary;
  final String platform;
  final String syntax;
  final List<ManualOption> options;
  final List<ManualExample> examples;

  static Future<List<CommandManual>> loadAll(AssetBundle bundle) async {
    const directory = 'assets/command_manuals/';
    final manifest = await AssetManifest.loadFromAssetBundle(bundle);
    final paths = manifest.listAssets().where(
      (path) => path.startsWith(directory) && path.endsWith('.json'),
    );
    final manuals = await Future.wait(
      paths.map((path) async {
        final content = await bundle.loadString(path);
        try {
          final manual = CommandManual._(
            jsonDecode(content) as Map<String, dynamic>,
          );
          if (path != '$directory${manual.command}.json' ||
              manual.examples.isEmpty) {
            throw const FormatException(
              'Expected a matching filename and at least one example',
            );
          }
          return manual;
        } catch (error) {
          throw FormatException('$path: $error');
        }
      }),
    );
    manuals.sort((a, b) {
      final byCategory = a.category.compareTo(b.category);
      return byCategory == 0 ? a.command.compareTo(b.command) : byCategory;
    });
    return manuals;
  }
}

import 'dart:convert';

/// The model's own version is independent of the extension release tag.
class SbModelInfo {
  final String title;
  final String version;
  final bool custom;

  const SbModelInfo._(this.title, this.version, this.custom);

  factory SbModelInfo.fromMetadata(
    String? metadata, {
    required bool lite,
    bool custom = false,
  }) {
    String? version;
    if (metadata != null) {
      try {
        final json = jsonDecode(metadata);
        if (json is Map) {
          final raw = json['model_version'] ?? json['version'];
          if (raw is String || raw is num) {
            final value = raw.toString().trim();
            if (value.isNotEmpty && !value.contains('://')) {
              version = RegExp(r'^\d').hasMatch(value) ? 'v$value' : value;
            }
          }
        }
      } on FormatException {
        // Metadata is optional; a usable model need not declare its version.
      }
    }
    final title = custom
        ? '自定义模型'
        : lite
        ? '轻量模型'
        : '完整模型';
    return SbModelInfo._(title, version ?? '版本未知', custom);
  }

  String get description =>
      custom ? '$title · $version' : 'SponsorSkipperNet · $title · $version';
}

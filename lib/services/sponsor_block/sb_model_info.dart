import 'dart:convert';

/// The model's own version is independent of the extension release tag.
class SbModelInfo {
  final String title;
  final String version;
  final bool custom;
  final bool legacy;

  final String? customId;
  final String? downloadUrl;
  const SbModelInfo._(
    this.title,
    this.version,
    this.custom, {
    this.legacy = false,
    this.customId,
    this.downloadUrl,
  });

  factory SbModelInfo.managedRelease(int revision) =>
      SbModelInfo._('内置模型', 'r$revision', false);

  factory SbModelInfo.fromMetadata(
    String? metadata, {
    required bool lite,
    bool custom = false,
    bool legacyOfficial = false,
    String? customId,
    String? downloadUrl,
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
        ? '内置模型'
        : '旧完整模型';
    return SbModelInfo._(
      title,
      version ?? (legacyOfficial ? 'v1-full' : '版本未知'),
      custom,
      legacy: !custom && !lite,
      customId: customId,
      downloadUrl: downloadUrl,
    );
  }

  String get description =>
      custom ? '$title · $version' : 'SponsorSkipperNet · $title · $version';
}

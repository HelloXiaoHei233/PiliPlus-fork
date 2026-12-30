import 'package:dlna_dart/dlna.dart';

/// Resolve once: dlna_dart 0.1.4 otherwise sends the literal "/./" prefix.
void normalizeLegacyDlnaControlUrls(DLNADevice device) {
  for (final service in device.info.serviceList) {
    final path = service['controlURL'];
    if (path is String && path.startsWith('_urn:schemas-upnp-org:service:')) {
      final base = device.info.URLBase;
      final directory = Uri.parse(base.endsWith('/') ? base : '$base/');
      service['controlURL'] = directory.resolve('./$path').toString();
    }
  }
}

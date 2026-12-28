import 'dart:io';
import 'dart:typed_data';

import 'package:PiliPlus/services/sponsor_block/sb_cleanup.dart';
import 'package:PiliPlus/services/sponsor_block/sb_model_manager.dart';
import 'package:PiliPlus/utils/platform_utils.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/services.dart' show MethodChannel;
import 'package:path/path.dart' as path;

Future<bool> exportSbModel({String? customId, required bool legacy}) async {
  final zip = await SbModelManager.instance.exportModel(
    customId: customId,
    legacy: legacy,
  );
  try {
    return await saveSbZip(zip);
  } finally {
    await removeSbTemporary(zip);
  }
}

Future<bool> saveSbZip(File zip) async {
  final name = path.basename(zip.path);
  if (Platform.isAndroid) {
    const channel = MethodChannel('com.example.piliplus/sb_model_export');
    return await channel.invokeMethod<bool>('saveZip', {'name': name}) ?? false;
  }
  final destination = await FilePicker.saveFile(
    fileName: name,
    bytes: PlatformUtils.isDesktop ? Uint8List(0) : await zip.readAsBytes(),
  );
  if (destination == null) return false;
  if (PlatformUtils.isDesktop) await zip.copy(destination.toFilePath());
  return true;
}

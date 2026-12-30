import 'dart:io';

import 'package:PiliPlus/services/logger.dart' show logger;

/// Cleanup must not hide a successful install or mask the original exception.
Future<void> removeSbTemporary(FileSystemEntity entry) async {
  try {
    if (await entry.exists()) await entry.delete(recursive: entry is Directory);
  } on FileSystemException catch (error, stack) {
    logger.w('清理空降助手临时文件失败', error: error, stackTrace: stack);
  }
}

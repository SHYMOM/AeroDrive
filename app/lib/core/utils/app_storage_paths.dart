import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../logger.dart';

/// Centralized utility for resolving robust, crash-resilient storage paths across all platforms.
///
/// On Windows and desktop systems, Windows OneDrive Known Folder redirection can cause
/// `getApplicationDocumentsDirectory()` to fail or return an unresolvable path
/// (e.g. `PathNotFoundException (OS Error: The system cannot find the file specified, errno = 2)`).
/// This helper provides cascading fallbacks to `getApplicationSupportDirectory()`, `%APPDATA%`,
/// `%LOCALAPPDATA%`, or `%USERPROFILE%`, and ensures all parent directories are created recursively.
class AppStoragePaths {
  static Directory? _cachedAppDir;

  /// Returns the root application directory where AeroDrive stores its database,
  /// TDLib sessions, caches, and application state.
  static Future<Directory> getAppDirectory() async {
    if (_cachedAppDir != null && await _cachedAppDir!.exists()) {
      return _cachedAppDir!;
    }

    final candidates = <Future<Directory?> Function()>[
      // 1. Standard application support directory (AppData\Roaming on Windows)
      () async {
        try {
          return await getApplicationSupportDirectory();
        } catch (_) {
          return null;
        }
      },
      // 2. Windows-specific APPDATA environment variable fallback
      () async {
        if (Platform.isWindows) {
          final appData = Platform.environment['APPDATA'];
          if (appData != null && appData.isNotEmpty) {
            return Directory(p.join(appData, 'AeroDrive'));
          }
        }
        return null;
      },
      // 3. Windows-specific LOCALAPPDATA environment variable fallback
      () async {
        if (Platform.isWindows) {
          final localAppData = Platform.environment['LOCALAPPDATA'];
          if (localAppData != null && localAppData.isNotEmpty) {
            return Directory(p.join(localAppData, 'AeroDrive'));
          }
        }
        return null;
      },
      // 4. Application documents directory (Documents/AeroDrive)
      () async {
        try {
          final docs = await getApplicationDocumentsDirectory();
          return Directory(p.join(docs.path, 'AeroDrive'));
        } catch (_) {
          return null;
        }
      },
      // 5. User home directory fallback (~/.aerodrive)
      () async {
        final home = Platform.environment['USERPROFILE'] ?? Platform.environment['HOME'];
        if (home != null && home.isNotEmpty) {
          return Directory(p.join(home, '.aerodrive'));
        }
        return null;
      },
      // 6. Current working directory fallback (portable mode)
      () async => Directory(p.join(Directory.current.path, 'aerodrive_data')),
    ];

    for (final candidate in candidates) {
      try {
        final dir = await candidate();
        if (dir != null) {
          if (!await dir.exists()) {
            await dir.create(recursive: true);
          }
          // Verify write permissions with a temporary probe
          final probe = File(p.join(dir.path, '.write_test'));
          await probe.writeAsString('ok');
          if (await probe.exists()) {
            await probe.delete();
          }
          _cachedAppDir = dir;
          AppLogger.info('AppStoragePaths: Resolved application directory -> ${dir.path}');
          return dir;
        }
      } catch (e) {
        AppLogger.warning('AppStoragePaths: Candidate directory failed: $e');
      }
    }

    // Ultimate fallback if all candidates fail
    final tempDir = Directory.systemTemp.createTempSync('aerodrive_');
    _cachedAppDir = tempDir;
    AppLogger.error('AppStoragePaths: Falling back to system temp directory -> ${tempDir.path}');
    return tempDir;
  }

  /// Returns the SQLite database file path.
  /// If an existing database exists in legacy `Documents/aerodrive.sqlite`, it preserves it;
  /// otherwise it stores it safely inside the resilient application directory.
  static Future<File> getDatabaseFile() async {
    // 1. Check if legacy database exists in Documents/aerodrive.sqlite and is accessible
    try {
      final docDir = await getApplicationDocumentsDirectory();
      final legacyFile = File(p.join(docDir.path, 'aerodrive.sqlite'));
      if (await legacyFile.exists()) {
        AppLogger.info('AppStoragePaths: Using existing database at ${legacyFile.path}');
        return legacyFile;
      }
    } catch (_) {}

    // 2. Resolve safe app directory
    final appDir = await getAppDirectory();
    final dbFile = File(p.join(appDir.path, 'aerodrive.sqlite'));
    if (!await dbFile.parent.exists()) {
      await dbFile.parent.create(recursive: true);
    }
    return dbFile;
  }

  /// Returns the TDLib session directory for a given account.
  static Future<Directory> getTdlibDirectory(String accountId) async {
    final appDir = await getAppDirectory();
    final tdDir = Directory(p.join(appDir.path, 'tdlib', accountId));
    if (!await tdDir.exists()) {
      await tdDir.create(recursive: true);
    }
    return tdDir;
  }
}

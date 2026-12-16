import 'dart:convert';
import 'dart:io';

import 'package:cryptography/cryptography.dart';
import 'package:drift/drift.dart' as drift;
import 'package:flutter/services.dart' show rootBundle;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path_provider/path_provider.dart';

import '../../core/logger.dart';
import '../../core/providers.dart';
import '../../core/providers/repository_providers.dart';
import '../../core/providers/security_providers.dart';
import '../../data/db/database.dart';
import '../../features/drive/providers/drive_providers.dart';
import '../../features/media/media_screen.dart';
import '../../features/telegram/telegram_service.dart';
import '../../features/trash/trash_screen.dart';
import '../drive_operations_service.dart';

enum ConfigStatus {
  synced,
  found_unrestored,
  missing,
  missing_message,
  error
}

class ConfigSyncService {

  ConfigSyncService(this._ref);
  final Ref _ref;
  static const String _configChannelName = 'AeroDrive Config';
  static const String _configWarningText = 
      '⚠️ WARNING: DO NOT DELETE THIS MESSAGE OR CHANNEL ⚠️\n\n'
      'This channel is automatically created by AeroDrive to store your storage configuration across devices. '
      'If you delete this, you may lose the ability to easily restore your files on a new device.\n\n';

  Future<void> syncConfigToChannel() async {
    final telegramService = _ref.read(telegramServiceProvider.notifier);
    final masterKeyBytes = _ref.read(masterKeyProvider);
    final settingsRepo = _ref.read(settingsRepositoryProvider);

    if (masterKeyBytes == null) {
      AppLogger.warning('ConfigSyncService: masterKey is null');
      return;
    }

    final rawChannels = await settingsRepo.getSetting('storage_channels_list');
    if (rawChannels == null || rawChannels.isEmpty || rawChannels == '[]') {
      AppLogger.warning('ConfigSyncService: Refusing to sync empty storage_channels_list to remote channel!');
      return;
    }
    final activeChannel = await settingsRepo.getSetting('active_channel_id');
    final publicShareChannelId = await settingsRepo.getSetting('public_share_channel_id');
    final publicShareChannelUsername = await settingsRepo.getSetting('public_share_channel_username');
    final publicShareChannelInvite = await settingsRepo.getSetting('public_share_channel_invite');
    final tempJoined = await settingsRepo.getSetting('temp_joined_sharing_channels');

    final nowLww = DateTime.now().millisecondsSinceEpoch;
    await settingsRepo.setSetting('config_lww_timestamp', nowLww.toString());

    // Collect currently trashed files and folders
    final db = _ref.read(databaseProvider);
    final trashedFiles = await (db.select(db.files)..where((f) => f.deletedAt.isNotNull())).get();
    final trashedFolders = await (db.select(db.folders)..where((f) => f.deletedAt.isNotNull())).get();

    final Map<String, int> trashedFilesMap = {};
    for (final f in trashedFiles) {
      if (f.deletedAt != null) {
        trashedFilesMap[f.id] = f.deletedAt!.millisecondsSinceEpoch ~/ 1000;
      }
    }

    final Map<String, int> trashedFoldersMap = {};
    for (final f in trashedFolders) {
      if (f.deletedAt != null) {
        trashedFoldersMap[f.id] = f.deletedAt!.millisecondsSinceEpoch ~/ 1000;
      }
    }

    // Read recently deleted IDs (tombstones for permanently purged items)
    final deletedFilesJson = await settingsRepo.getSetting('tombstone_deleted_files');
    final deletedFoldersJson = await settingsRepo.getSetting('tombstone_deleted_folders');
    final List<String> deletedFilesList = deletedFilesJson != null ? List<String>.from(jsonDecode(deletedFilesJson)) : [];
    final List<String> deletedFoldersList = deletedFoldersJson != null ? List<String>.from(jsonDecode(deletedFoldersJson)) : [];

    // Read Starred files & folders for cross-device favorites sync
    final starredFiles = await (db.select(db.files)..where((f) => f.isFavorite.equals(true) & f.deletedAt.isNull())).get();
    final starredFolders = await (db.select(db.folders)..where((f) => f.isFavorite.equals(true) & f.deletedAt.isNull())).get();

    // Custom folder colors & encryption modes
    final coloredFolders = await (db.select(db.folders)..where((f) => f.color.isNotNull() & f.deletedAt.isNull())).get();
    final customFolderColors = {for (final f in coloredFolders) f.id: f.color!};

    final unencryptedFolders = await (db.select(db.folders)..where((f) => f.isEncrypted.equals(false) & f.deletedAt.isNull())).get();
    final folderEncryptionModes = {for (final f in unencryptedFolders) f.id: false};

    // Renamed folder tombstones
    final tombstonesJson = await settingsRepo.getSetting('renamed_folder_tombstones');
    final Map<String, dynamic> tombstonesMap = tombstonesJson != null ? Map<String, dynamic>.from(jsonDecode(tombstonesJson)) : {};

    final configMap = {
      'storage_channels_list': rawChannels ?? '[]',
      'active_channel_id': activeChannel ?? '',
      'public_share_channel_id': publicShareChannelId ?? '',
      'public_share_channel_username': publicShareChannelUsername ?? '',
      'public_share_channel_invite': publicShareChannelInvite ?? '',
      'temp_joined_sharing_channels': tempJoined ?? '[]',
      'trashed_files': trashedFilesMap,
      'trashed_folders': trashedFoldersMap,
      'deleted_file_ids': deletedFilesList,
      'deleted_folder_ids': deletedFoldersList,
      'starred_file_ids': starredFiles.map((f) => f.id).toList(),
      'starred_folder_ids': starredFolders.map((f) => f.id).toList(),
      'folder_colors': customFolderColors,
      'folder_encryption': folderEncryptionModes,
      'renamed_folder_tombstones': tombstonesMap,
      'lww_timestamp': nowLww,
    };
    final String configToSync = jsonEncode(configMap);

    try {
      final masterKey = SecretKey(masterKeyBytes);
      final plaintext = utf8.encode(configToSync);
      
      final algorithm = AesGcm.with256bits();
      final secretBox = await algorithm.encrypt(
        plaintext,
        secretKey: masterKey,
      );

      final encryptedConfig = base64Encode(secretBox.concatenation());
      final fullText = '$_configWarningText$encryptedConfig';

      int? configChatId = await findConfigChannel();

      if (configChatId == null) {
        // Create the channel
        AppLogger.info('ConfigSyncService: Creating config channel');
        final response = await telegramService.createNewChannel(_configChannelName, 'AeroDrive System Channel [AERODRIVE_CONFIG_v1]');
        if (response['@type'] == 'error') {
          AppLogger.error('ConfigSyncService: Failed to create channel: ${response['message']}');
          return;
        }
        configChatId = response['id'];
        
        // Wait a bit for TDLib to process
        await Future.delayed(const Duration(seconds: 1));

        // Archive and mute
        await _archiveAndMute(telegramService, configChatId!);

        // Set channel icon
        await _setChannelIcon(telegramService, configChatId);
      }

      // Send or update the pinned message
      final history = await telegramService.sendRequest({
        "@type": "searchChatMessages",
        "chat_id": configChatId,
        "query": "WARNING: DO NOT DELETE",
        "limit": 10
      });

      int? existingMessageId;
      if (history['messages'] != null) {
        for (final msg in history['messages']) {
          if (msg['content']?['@type'] == 'messageText') {
            final text = msg['content']['text']['text'] as String?;
            if (text != null && text.contains('WARNING: DO NOT DELETE')) {
              existingMessageId = msg['id'];
              break;
            }
          }
        }
      }

      bool editedSuccessfully = false;

      if (existingMessageId != null) {
        // Edit existing message
        final editResult = await telegramService.sendRequest({
          "@type": "editMessageText",
          "chat_id": configChatId,
          "message_id": existingMessageId,
          "input_message_content": {
            "@type": "inputMessageText",
            "text": {
              "@type": "formattedText",
              "text": fullText,
              "entities": []
            },
            "disable_web_page_preview": true,
            "clear_draft": true
          }
        });
        
        if (editResult['@type'] != 'error') {
          editedSuccessfully = true;
        } else {
          AppLogger.warning('ConfigSyncService: editMessageText failed, falling back to new message. Error: ${editResult['message']}');
          // Try to delete the old message if editing failed
          await telegramService.sendRequest({
            "@type": "deleteMessages",
            "chat_id": configChatId,
            "message_ids": [existingMessageId],
            "revoke": true
          });
        }
      }

      if (!editedSuccessfully) {
        // Send new message
        final sentMessage = await telegramService.sendRequest({
          "@type": "sendMessage",
          "chat_id": configChatId,
          "input_message_content": {
            "@type": "inputMessageText",
            "text": {
              "@type": "formattedText",
              "text": fullText,
              "entities": []
            },
            "disable_web_page_preview": true,
            "clear_draft": true
          }
        });
        
        if (sentMessage['@type'] != 'error') {
          // Try to pin it — may fail if channel restricts pinning
          try {
            await telegramService.sendRequest({
              "@type": "pinChatMessage",
              "chat_id": configChatId,
              "message_id": sentMessage['id'],
              "disable_notification": true,
              "only_for_self": false
            });
          } catch (pinError) {
            AppLogger.warning('ConfigSyncService: Could not pin config message (non-fatal): $pinError');
          }
        }
      }

      // Re-archive and mute config channel immediately after message/pin
      // to counteract TDLib's automatic unarchive behavior
      await _archiveAndMute(telegramService, configChatId);

      AppLogger.info('ConfigSyncService: Config successfully synced to channel.');
      await syncTelegramFolder();
    } catch (e, s) {
      AppLogger.error('ConfigSyncService: Error syncing config', e, s);
    }
  }

  /// Records permanent deletion tombstones and syncs config to Telegram.
  Future<void> recordPermanentDeletion({List<String>? fileIds, List<String>? folderIds}) async {
    final settingsRepo = _ref.read(settingsRepositoryProvider);
    if (fileIds != null && fileIds.isNotEmpty) {
      final existingJson = await settingsRepo.getSetting('tombstone_deleted_files');
      final List<String> list = existingJson != null ? List<String>.from(jsonDecode(existingJson)) : [];
      list.addAll(fileIds);
      final capped = list.toSet().toList();
      if (capped.length > 5000) capped.removeRange(0, capped.length - 5000);
      await settingsRepo.setSetting('tombstone_deleted_files', jsonEncode(capped));
    }
    if (folderIds != null && folderIds.isNotEmpty) {
      final existingJson = await settingsRepo.getSetting('tombstone_deleted_folders');
      final List<String> list = existingJson != null ? List<String>.from(jsonDecode(existingJson)) : [];
      list.addAll(folderIds);
      final capped = list.toSet().toList();
      if (capped.length > 5000) capped.removeRange(0, capped.length - 5000);
      await settingsRepo.setSetting('tombstone_deleted_folders', jsonEncode(capped));
    }
    await syncConfigToChannel();
  }

  /// Applies remote drive state (trashed items, restored items, tombstones) to local SQLite.
  Future<bool> applyRemoteDriveState(Map<String, dynamic> configMap) async {
    try {
      final db = _ref.read(databaseProvider);
      var dbChanged = false;

      // 1. Permanently deleted items (tombstones) — cascade folder deletions recursively!
      final deletedFileIds = (configMap['deleted_file_ids'] as List<dynamic>?)?.map((e) => e.toString()).toSet() ?? <String>{};
      final deletedFolderIds = (configMap['deleted_folder_ids'] as List<dynamic>?)?.map((e) => e.toString()).toSet() ?? <String>{};

      if (deletedFolderIds.isNotEmpty) {
        final queue = deletedFolderIds.toList();
        while (queue.isNotEmpty) {
          final batch = queue.toList();
          queue.clear();
          final childFiles = await (db.select(db.files)..where((f) => f.folderId.isIn(batch))).get();
          for (final cf in childFiles) {
            deletedFileIds.add(cf.id);
          }
          final childFolders = await (db.select(db.folders)..where((f) => f.parentId.isIn(batch))).get();
          for (final sub in childFolders) {
            if (deletedFolderIds.add(sub.id)) {
              queue.add(sub.id);
            }
          }
        }
      }

      if (deletedFileIds.isNotEmpty) {
        final idList = deletedFileIds.toList();
        final filesToPurge = await (db.select(db.files)..where((f) => f.id.isIn(idList))).get();
        for (final f in filesToPurge) {
          if (f.thumbnailPath != null) {
            try {
              final tf = File(f.thumbnailPath!);
              if (await tf.exists()) await tf.delete();
            } catch (_) {}
          }
        }
        final deletedChunksCount = await (db.delete(db.chunks)..where((c) => c.fileId.isIn(idList))).go();
        final deletedThumbCount = await (db.delete(db.thumbnails)..where((t) => t.fileId.isIn(idList))).go();
        await (db.delete(db.fileTags)..where((ft) => ft.fileId.isIn(idList))).go();
        await (db.delete(db.photoFaces)..where((pf) => pf.fileId.isIn(idList))).go();
        await (db.delete(db.filePlaces)..where((fp) => fp.fileId.isIn(idList))).go();
        final deletedFilesCount = await (db.delete(db.files)..where((f) => f.id.isIn(idList))).go();
        if (deletedFilesCount > 0 || deletedChunksCount > 0 || deletedThumbCount > 0) {
          dbChanged = true;
          AppLogger.info('ConfigSyncService: Purged $deletedFilesCount files and $deletedChunksCount chunks from tombstones');
        }
      }

      if (deletedFolderIds.isNotEmpty) {
        final count = await (db.delete(db.folders)..where((f) => f.id.isIn(deletedFolderIds.toList()))).go();
        if (count > 0) {
          dbChanged = true;
          AppLogger.info('ConfigSyncService: Purged $count folders from tombstones');
        }
      }

      // 2. Trashed files
      final remoteTrashedFiles = (configMap['trashed_files'] as Map<String, dynamic>?) ?? {};
      for (final entry in remoteTrashedFiles.entries) {
        final fileId = entry.key;
        final int? sec = entry.value as int?;
        final dt = sec != null ? DateTime.fromMillisecondsSinceEpoch(sec * 1000) : DateTime.now();

        final updated = await (db.update(db.files)
          ..where((f) => f.id.equals(fileId) & f.deletedAt.isNull()))
          .write(FilesCompanion(
            deletedAt: drift.Value(dt),
            updatedAt: drift.Value(DateTime.now()),
          ));
        if (updated > 0) {
          dbChanged = true;
          AppLogger.info('ConfigSyncService: File $fileId marked as trashed remotely');
        }
      }

      // 3. Trashed folders (cascade to any local nested children too)
      final remoteTrashedFolders = (configMap['trashed_folders'] as Map<String, dynamic>?) ?? {};
      for (final entry in remoteTrashedFolders.entries) {
        final folderId = entry.key;
        final int? sec = entry.value as int?;
        final dt = sec != null ? DateTime.fromMillisecondsSinceEpoch(sec * 1000) : DateTime.now();

        final updated = await (db.update(db.folders)
          ..where((f) => f.id.equals(folderId) & f.deletedAt.isNull()))
          .write(FoldersCompanion(
            deletedAt: drift.Value(dt),
            updatedAt: drift.Value(DateTime.now()),
          ));
        if (updated > 0) {
          dbChanged = true;
          AppLogger.info('ConfigSyncService: Folder $folderId marked as trashed remotely');
        }

        // Cascade trash to nested files and subfolders locally
        final childFilesUpdated = await (db.update(db.files)
          ..where((f) => f.folderId.equals(folderId) & f.deletedAt.isNull()))
          .write(FilesCompanion(deletedAt: drift.Value(dt)));
        if (childFilesUpdated > 0) dbChanged = true;
      }

      // 4. Restored files/folders — ONLY un-trash if the remote config is strictly newer
      // than both our local config timestamp and the item's local deletedAt timestamp!
      // This prevents a stale remote config (or in-flight syncConfigToChannel) from
      // resurrecting newly trashed items back to Main Drive on Refresh.
      final int remoteLwwMs = (configMap['lww_timestamp'] as num?)?.toInt() ?? 0;
      final settingsRepo = _ref.read(settingsRepositoryProvider);
      final int localLwwMs = int.tryParse(await settingsRepo.getSetting('config_lww_timestamp') ?? '') ?? 0;
      var needsRemotePush = false;

      final localTrashedFiles = await (db.select(db.files)..where((f) => f.deletedAt.isNotNull())).get();
      for (final file in localTrashedFiles) {
        if (!remoteTrashedFiles.containsKey(file.id) && !deletedFileIds.contains(file.id)) {
          final deletedAtMs = file.deletedAt?.millisecondsSinceEpoch ?? 0;
          if (remoteLwwMs > localLwwMs && remoteLwwMs > deletedAtMs + 5000) {
            // File was genuinely restored on another device after we trashed it
            await (db.update(db.files)..where((f) => f.id.equals(file.id)))
                .write(const FilesCompanion(deletedAt: drift.Value(null)));
            dbChanged = true;
            AppLogger.info('ConfigSyncService: File ${file.id} restored remotely');
          } else {
            needsRemotePush = true;
          }
        }
      }

      final localTrashedFolders = await (db.select(db.folders)..where((f) => f.deletedAt.isNotNull())).get();
      for (final folder in localTrashedFolders) {
        if (!remoteTrashedFolders.containsKey(folder.id) && !deletedFolderIds.contains(folder.id)) {
          final deletedAtMs = folder.deletedAt?.millisecondsSinceEpoch ?? 0;
          if (remoteLwwMs > localLwwMs && remoteLwwMs > deletedAtMs + 5000) {
            // Folder was genuinely restored on another device after we trashed it
            await (db.update(db.folders)..where((f) => f.id.equals(folder.id)))
                .write(const FoldersCompanion(deletedAt: drift.Value(null)));
            dbChanged = true;
            AppLogger.info('ConfigSyncService: Folder ${folder.id} restored remotely');
          } else {
            needsRemotePush = true;
          }
        }
      }

      if (needsRemotePush) {
        AppLogger.info('ConfigSyncService: Local trash state is newer than remote config — pushing local trash state to Telegram.');
        Future.microtask(() => syncConfigToChannel());
      }

      // 5. Starred files (Favorites sync across devices)
      if (configMap.containsKey('starred_file_ids')) {
        final remoteStarredFiles = Set<String>.from((configMap['starred_file_ids'] as List<dynamic>?)?.map((e) => e.toString()) ?? []);
        final allFiles = await (db.select(db.files)..where((f) => f.deletedAt.isNull())).get();
        for (final file in allFiles) {
          final shouldBeFav = remoteStarredFiles.contains(file.id);
          if (file.isFavorite != shouldBeFav) {
            await (db.update(db.files)..where((f) => f.id.equals(file.id)))
                .write(FilesCompanion(isFavorite: drift.Value(shouldBeFav)));
            dbChanged = true;
          }
        }
      }

      // 6. Starred folders (Favorites sync across devices)
      if (configMap.containsKey('starred_folder_ids')) {
        final remoteStarredFolders = Set<String>.from((configMap['starred_folder_ids'] as List<dynamic>?)?.map((e) => e.toString()) ?? []);
        final allFolders = await (db.select(db.folders)..where((f) => f.deletedAt.isNull())).get();
        for (final folder in allFolders) {
          final shouldBeFav = remoteStarredFolders.contains(folder.id);
          if (folder.isFavorite != shouldBeFav) {
            await (db.update(db.folders)..where((f) => f.id.equals(folder.id)))
                .write(FoldersCompanion(isFavorite: drift.Value(shouldBeFav)));
            dbChanged = true;
          }
        }
      }

      // 7. Custom folder colors
      if (configMap.containsKey('folder_colors')) {
        final colors = Map<String, dynamic>.from(configMap['folder_colors'] as Map? ?? {});
        for (final entry in colors.entries) {
          final colorVal = entry.value?.toString();
          if (colorVal != null) {
            final count = await (db.update(db.folders)..where((f) => f.id.equals(entry.key) & f.color.isNotValue(colorVal)))
                .write(FoldersCompanion(color: drift.Value(colorVal)));
            if (count > 0) dbChanged = true;
          }
        }
      }

      // 8. Folder encryption modes
      if (configMap.containsKey('folder_encryption')) {
        final encMap = Map<String, dynamic>.from(configMap['folder_encryption'] as Map? ?? {});
        for (final entry in encMap.entries) {
          final isEnc = entry.value == true;
          final count = await (db.update(db.folders)..where((f) => f.id.equals(entry.key) & f.isEncrypted.isNotValue(isEnc)))
              .write(FoldersCompanion(isEncrypted: drift.Value(isEnc)));
          if (count > 0) dbChanged = true;
        }
      }

      // 9. Renamed folder tombstones
      if (configMap.containsKey('renamed_folder_tombstones')) {
        final settingsRepo = _ref.read(settingsRepositoryProvider);
        final remoteTombstones = Map<String, dynamic>.from(configMap['renamed_folder_tombstones'] as Map? ?? {});
        final localTombstonesJson = await settingsRepo.getSetting('renamed_folder_tombstones');
        final Map<String, dynamic> localTombstones = localTombstonesJson != null ? Map<String, dynamic>.from(jsonDecode(localTombstonesJson)) : {};
        localTombstones.addAll(remoteTombstones);
        await settingsRepo.setSetting('renamed_folder_tombstones', jsonEncode(localTombstones));
        DriveOperationsService.loadTombstones(localTombstones.map((k, v) => MapEntry(k, v.toString())));
      }

      if (dbChanged) {
        _ref.read(dbRebuildVersionProvider.notifier).update((v) => v + 1);
        _ref.invalidate(folderContentsProvider);
        _ref.invalidate(trashedItemsProvider);
        _ref.invalidate(exploreDataProvider);
        _ref.invalidate(allMediaFilesProvider);
        _ref.invalidate(allMediaFoldersProvider);
      }
      return dbChanged;
    } catch (e, s) {
      AppLogger.error('ConfigSyncService: Error applying remote drive state', e, s);
      return false;
    }
  }

  /// Automatically purges items that have been in Trash for 30+ days.
  Future<void> purgeExpiredTrash() async {
    try {
      final db = _ref.read(databaseProvider);
      final cutoff = DateTime.now().subtract(const Duration(days: 30));

      final expiredFolders = await (db.select(db.folders)
        ..where((f) => f.deletedAt.isNotNull() & f.deletedAt.isSmallerOrEqualValue(cutoff)))
        .get();
      final expiredFiles = await (db.select(db.files)
        ..where((f) => f.deletedAt.isNotNull() & f.deletedAt.isSmallerOrEqualValue(cutoff)))
        .get();

      if (expiredFolders.isEmpty && expiredFiles.isEmpty) return;

      final expiredFileIds = expiredFiles.map((f) => f.id).toSet();
      final expiredFolderIds = expiredFolders.map((f) => f.id).toSet();

      // Include any nested files/folders inside expired folders
      final queue = expiredFolderIds.toList();
      while (queue.isNotEmpty) {
        final batch = queue.toList();
        queue.clear();
        final childFiles = await (db.select(db.files)..where((f) => f.folderId.isIn(batch))).get();
        for (final cf in childFiles) {
          expiredFileIds.add(cf.id);
        }
        final childFolders = await (db.select(db.folders)..where((f) => f.parentId.isIn(batch))).get();
        for (final sub in childFolders) {
          if (expiredFolderIds.add(sub.id)) {
            queue.add(sub.id);
          }
        }
      }

      // Delete Telegram messages for expired items
      final telegram = _ref.read(telegramServiceProvider.notifier);
      if (telegram.authState == TelegramAuthState.ready) {
        final Map<int, Set<int>> channelMessageMap = {};
        void addMsg(int? cid, int? mid) {
          if (cid != null && mid != null && mid > 0) {
            channelMessageMap.putIfAbsent(cid, () => {}).add(mid);
          }
        }

        if (expiredFolderIds.isNotEmpty) {
          final manifestIds = [...expiredFolderIds, ...expiredFolderIds.map((id) => 'folder_$id')];
          final manifests = await (db.select(db.manifestMessages)..where((m) => m.id.isIn(manifestIds))).get();
          for (final m in manifests) {
            addMsg(m.channelId, m.telegramMessageId);
          }
        }

        if (expiredFileIds.isNotEmpty) {
          final files = await (db.select(db.files)..where((f) => f.id.isIn(expiredFileIds.toList()))).get();
          for (final f in files) {
            final chunks = await (db.select(db.chunks)..where((c) => c.fileId.equals(f.id))).get();
            for (final c in chunks) {
              addMsg(c.channelId, c.messageId);
            }
            if (f.manifestMessageId != null && chunks.isNotEmpty) {
              addMsg(chunks.first.channelId, f.manifestMessageId);
            }
            addMsg(f.thumbnailChannelId, f.thumbnailMessageId);
          }
        }

        for (final entry in channelMessageMap.entries) {
          final mids = entry.value.toList();
          for (var i = 0; i < mids.length; i += 100) {
            final batch = mids.sublist(i, i + 100 > mids.length ? mids.length : i + 100);
            try {
              await telegram.sendRequest({
                '@type': 'deleteMessages',
                'chat_id': entry.key,
                'message_ids': batch,
                'revoke': true,
              });
            } catch (_) {}
          }
        }
      }

      final fIds = expiredFileIds.toList();
      final dIds = expiredFolderIds.toList();
      await db.transaction(() async {
        if (fIds.isNotEmpty) {
          await (db.delete(db.chunks)..where((c) => c.fileId.isIn(fIds))).go();
          await (db.delete(db.thumbnails)..where((t) => t.fileId.isIn(fIds))).go();
          await (db.delete(db.fileTags)..where((ft) => ft.fileId.isIn(fIds))).go();
          await (db.delete(db.photoFaces)..where((pf) => pf.fileId.isIn(fIds))).go();
          await (db.delete(db.filePlaces)..where((fp) => fp.fileId.isIn(fIds))).go();
          await (db.delete(db.files)..where((f) => f.id.isIn(fIds))).go();
        }
        if (dIds.isNotEmpty) {
          final manifestIds = [...dIds, ...dIds.map((id) => 'folder_$id')];
          await (db.delete(db.manifestMessages)..where((m) => m.id.isIn(manifestIds))).go();
          await (db.delete(db.folders)..where((f) => f.id.isIn(dIds))).go();
        }
      });

      await recordPermanentDeletion(fileIds: fIds, folderIds: dIds);
      AppLogger.info('ConfigSyncService: Auto-purged ${fIds.length} files and ${dIds.length} folders older than 30 days in Trash.');
    } catch (e) {
      AppLogger.warning('ConfigSyncService: purgeExpiredTrash error: $e');
    }
  }

  Future<ConfigStatus> checkConfigStatus() async {
    final telegramService = _ref.read(telegramServiceProvider.notifier);
    final masterKeyBytes = _ref.read(masterKeyProvider);
    final settingsRepo = _ref.read(settingsRepositoryProvider);

    if (masterKeyBytes == null) return ConfigStatus.error;

    try {
      final int? configChatId = await findConfigChannel();
      if (configChatId == null) return ConfigStatus.missing;

      final restoredConfig = await restoreConfigFromChannel();
      final localConfig = await settingsRepo.getSetting('storage_channels_list');
      
      bool hasRestored = false;
      if (restoredConfig != null && restoredConfig.isNotEmpty) {
        if (restoredConfig.startsWith('{')) {
          final Map<String, dynamic> configMap = jsonDecode(restoredConfig);
          final rawChannels = configMap['storage_channels_list'] as String? ?? '[]';
          hasRestored = rawChannels != '[]';
        } else {
          hasRestored = restoredConfig != '[]';
        }
      }

      if (hasRestored) {
        if (localConfig == null || localConfig.isEmpty || localConfig == '[]') {
          return ConfigStatus.found_unrestored;
        } else {
          return ConfigStatus.synced;
        }
      } else {
        if (localConfig != null && localConfig.isNotEmpty && localConfig != '[]') {
          return ConfigStatus.missing_message;
        } else {
          return ConfigStatus.missing;
        }
      }
    } catch (e) {
      return ConfigStatus.error;
    }
  }

  Future<String?> restoreConfigFromChannel() async {
    final telegramService = _ref.read(telegramServiceProvider.notifier);
    final masterKeyBytes = _ref.read(masterKeyProvider);

    if (masterKeyBytes == null) return null;

    try {
      final int? configChatId = await findConfigChannel();
      if (configChatId == null) return null;

      final history = await telegramService.sendRequest({
        "@type": "getChatHistory",
        "chat_id": configChatId,
        "from_message_id": 0,
        "offset": 0,
        "limit": 20,
        "only_local": false,
      });

      final List<dynamic> allMessages = [];
      if (history['messages'] != null) {
        allMessages.addAll(history['messages']);
      }

      if (allMessages.isEmpty || !allMessages.any((m) => m['content']?['text']?['text']?.toString().contains('WARNING: DO NOT DELETE') ?? false)) {
        try {
          final searchRes = await telegramService.sendRequest({
            "@type": "searchChatMessages",
            "chat_id": configChatId,
            "query": "WARNING: DO NOT DELETE",
            "limit": 10,
          });
          if (searchRes['messages'] != null) {
            allMessages.addAll(searchRes['messages']);
          }
        } catch (_) {}
      }

      for (final msg in allMessages) {
        if (msg['content']?['@type'] == 'messageText') {
          final text = msg['content']['text']['text'] as String?;
          if (text != null && text.contains('WARNING: DO NOT DELETE')) {
            // Extract base64 encrypted string
            final parts = text.split('\n\n');
            if (parts.isNotEmpty) {
              final encryptedBase64 = parts.last.trim();
              final encryptedBytes = base64Decode(encryptedBase64);
              
              final secretBox = SecretBox.fromConcatenation(
                encryptedBytes,
                nonceLength: 12,
                macLength: 16,
              );
              
              final masterKey = SecretKey(masterKeyBytes);
              final algorithm = AesGcm.with256bits();
              final decryptedBytes = await algorithm.decrypt(
                secretBox,
                secretKey: masterKey,
              );
              
              return utf8.decode(decryptedBytes);
            }
          }
        }
      }
    } catch (e, s) {
      AppLogger.error('ConfigSyncService: Error restoring config', e, s);
    }
    return null;
  }

  Future<int?> findConfigChannel() async {
    final telegramService = _ref.read(telegramServiceProvider.notifier);
    
    // Attempt 1: Search on server (very reliable for finding un-cached channels)
    try {
      final searchResponse = await telegramService.sendRequest({
        "@type": "searchChats",
        "query": "AeroDrive Config",
        "limit": 10
      });
      if (searchResponse['chat_ids'] != null) {
        int? fallbackId;
        for (final id in searchResponse['chat_ids']) {
           final chat = await telegramService.sendRequest({"@type": "getChat", "chat_id": id});
           if (chat['title'] == _configChannelName || chat['title'] == 'AeroDrive Config (Do Not Delete)') {
             final adminCheck = await telegramService.checkAdminStatus(id);
             if (adminCheck['is_admin'] == true) {
                final description = await telegramService.getChannelDescription(id);
                if (description != null && (description.contains('[AERODRIVE_CONFIG_v1]') || description.contains('AERODRIVE_INFRA_v1:'))) {
                   return id; // Exact match found
                }
                fallbackId ??= id; // Save first valid channel as fallback
             }
           }
        }
        if (fallbackId != null) return fallbackId;
      }
    } catch (e) {
      AppLogger.warning('searchChatsOnServer failed: $e');
    }

    // Attempt 2: Fallback to local admin channels (loads both main and archive)
    final channels = await telegramService.getAdminChannels();
    for (final channel in channels) {
      final title = channel['title'] as String?;
      final chatId = channel['id'] as int?;
      if (chatId == null) continue;

      if (title == _configChannelName || title == 'AeroDrive Config (Do Not Delete)') {
        return chatId;
      }

      // Check description marker
      try {
        final description = await telegramService.getChannelDescription(chatId);
        if (description != null && (description.contains('[AERODRIVE_CONFIG_v1]') || description.contains('"p":"config"'))) {
          return chatId;
        }
      } catch (_) {}
    }

    // Attempt 3: Search specifically in archived chats
    final archivedId = await findInArchivedChats();
    if (archivedId != null) return archivedId;

    return null;
  }

  Future<int?> findInArchivedChats() async {
    final telegramService = _ref.read(telegramServiceProvider.notifier);
    try {
      await telegramService.loadChatList({"@type": "chatListArchive"}, maxBatches: 3);
      final response = await telegramService.sendRequest({
        "@type": "getChats",
        "chat_list": {"@type": "chatListArchive"},
        "limit": 200
      });
      if (response['chat_ids'] != null) {
        for (final chatId in response['chat_ids']) {
          final chat = await telegramService.sendRequest({"@type": "getChat", "chat_id": chatId});
          final title = chat['title'] as String?;
          if (title == _configChannelName || title == 'AeroDrive Config (Do Not Delete)') {
            return chatId;
          }
          final description = await telegramService.getChannelDescription(chatId);
          if (description != null && (description.contains('[AERODRIVE_CONFIG_v1]') || description.contains('"p":"config"'))) {
            return chatId;
          }
        }
      }
    } catch (e) {
      AppLogger.warning('findInArchivedChats failed: $e');
    }
    return null;
  }

  Future<void> _archiveAndMute(TelegramService telegramService, int chatId) async {
    // Archive
    await telegramService.sendRequest({
      "@type": "addChatToList",
      "chat_id": chatId,
      "chat_list": {"@type": "chatListArchive"}
    });

    // Mute forever
    await telegramService.sendRequest({
      "@type": "setChatNotificationSettings",
      "chat_id": chatId,
      "notification_settings": {
        "@type": "chatNotificationSettings",
        "use_default_mute_for": false,
        "mute_for": 2147483647,
        "use_default_sound": false,
        "sound_id": 0,
        "use_default_show_preview": false,
        "show_preview": false,
        "use_default_disable_pinned_message_notifications": false,
        "disable_pinned_message_notifications": true,
        "use_default_disable_mention_notifications": false,
        "disable_mention_notifications": true
      }
    });
  }

  Future<void> _setChannelIcon(TelegramService telegramService, int chatId) async {
    try {
      // 1. Load icon from assets
      final byteData = await rootBundle.load('assets/icon.png');
      final buffer = byteData.buffer;

      // 2. Save it to a temporary file
      final tempDir = await getTemporaryDirectory();
      final tempFile = File('${tempDir.path}/aerodrive_icon.png');
      await tempFile.writeAsBytes(buffer.asUint8List(byteData.offsetInBytes, byteData.lengthInBytes));

      // 3. Upload and set as chat photo
      await telegramService.sendRequest({
        "@type": "setChatPhoto",
        "chat_id": chatId,
        "photo": {
          "@type": "inputChatPhotoStatic",
          "photo": {
            "@type": "inputFileLocal",
            "path": tempFile.path
          }
        }
      });
      AppLogger.info('ConfigSyncService: Set channel icon successfully.');
    } catch (e, s) {
      AppLogger.error('ConfigSyncService: Error setting channel icon', e, s);
    }
  }

  /// Synchronizes Telegram Chat Filter Folder grouping all app-related channels.
  Future<void> syncTelegramFolder() async {
    final telegramService = _ref.read(telegramServiceProvider.notifier);
    final settingsRepo = _ref.read(settingsRepositoryProvider);

    final Set<int> chatIds = {};

    // 1. Add storage channels
    final savedChannelsJson = await settingsRepo.getSetting('storage_channels_list');
    if (savedChannelsJson != null && savedChannelsJson.isNotEmpty) {
      try {
        final List<dynamic> decoded = jsonDecode(savedChannelsJson);
        for (final ch in decoded) {
          final id = ch['id'];
          if (id != null) {
            chatIds.add(id is String ? int.parse(id) : id as int);
          }
        }
      } catch (e) {
        AppLogger.error('syncTelegramFolder: failed to parse storage_channels_list', e);
      }
    }

    // 2. Add public share channel
    final publicShareChannelId = await settingsRepo.getSetting('public_share_channel_id');
    if (publicShareChannelId != null && publicShareChannelId.isNotEmpty) {
      final id = int.tryParse(publicShareChannelId);
      if (id != null) chatIds.add(id);
    }

    // 3. Add config channel
    final configChannelId = await findConfigChannel();
    if (configChannelId != null) {
      chatIds.add(configChannelId);
    }

    // Guarantee Telegram folder is created and updated
    await telegramService.updateTelegramFolder(chatIds.toList());

    if (chatIds.isNotEmpty) {
      // Guarantee all storage, config, and shared channels remain archived in chatListArchive and muted
      for (final chatId in chatIds) {
        try {
          await _archiveAndMute(telegramService, chatId);
        } catch (e) {
          AppLogger.warning('syncTelegramFolder: Failed to archive/mute channel $chatId: $e');
        }
      }
    }
  }
}

final configSyncServiceProvider = Provider<ConfigSyncService>(ConfigSyncService.new);

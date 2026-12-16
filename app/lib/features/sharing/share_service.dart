import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' show Random;

import 'package:cryptography/cryptography.dart';
import 'package:drift/drift.dart' as drift;
import 'package:flutter/services.dart' show rootBundle;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path_provider/path_provider.dart';
import 'package:uuid/uuid.dart';

import '../../core/logger.dart';
import '../../core/providers.dart';
import '../../core/providers/security_providers.dart';
import '../../data/db/database.dart';
import '../../core/providers/repository_providers.dart';
import '../../data/crypto/encryption_engine.dart';
import '../../domain/recovery/manifest_encoder.dart';
import '../../domain/sync/config_sync_service.dart';
import '../../features/telegram/telegram_service.dart';
import '../../features/telegram/telegram_manager.dart';

class SharePasswordRequiredException implements Exception {
  final String message;
  SharePasswordRequiredException(this.message);
  @override
  String toString() => message;
}

class ShareRegistryEntry {
  final String id;
  final String name;
  final bool isFolder;
  final int channelId;
  final int manifestMessageId;
  final List<int> messageIds; // Includes chunk messages and manifest message ID for revocation
  final DateTime createdAt;
  final bool revoked;
  final String? sourceId; // Original Drive file/folder ID for live sync & auto-revocation
  final String? manifestKeyBase64; // Owner-only manifest key for live folder updates

  ShareRegistryEntry({
    required this.id,
    required this.name,
    required this.isFolder,
    required this.channelId,
    required this.manifestMessageId,
    required this.messageIds,
    required this.createdAt,
    required this.revoked,
    this.sourceId,
    this.manifestKeyBase64,
  });

  Map<String, dynamic> toJson() => {
    'id': id,
    'name': name,
    'is_folder': isFolder,
    'channel_id': channelId,
    'manifest_message_id': manifestMessageId,
    'message_ids': messageIds,
    'created_at': createdAt.millisecondsSinceEpoch,
    'revoked': revoked,
    if (sourceId != null) 'source_id': sourceId,
    if (manifestKeyBase64 != null) 'manifest_key': manifestKeyBase64,
  };

  factory ShareRegistryEntry.fromJson(Map<String, dynamic> json) => ShareRegistryEntry(
    id: json['id'] as String,
    name: json['name'] as String,
    isFolder: json['is_folder'] as bool? ?? false,
    channelId: json['channel_id'] as int,
    manifestMessageId: json['manifest_message_id'] as int,
    messageIds: (json['message_ids'] as List).cast<int>(),
    createdAt: DateTime.fromMillisecondsSinceEpoch(json['created_at'] as int),
    revoked: json['revoked'] as bool? ?? false,
    sourceId: json['source_id'] as String?,
    manifestKeyBase64: json['manifest_key'] as String?,
  );
}

class ShareService {
  ShareService(this._ref);
  final Ref _ref;
  final Uuid _uuid = const Uuid();

  // Helper encryption methods using AesGcm
  Future<String> _encryptData(String plaintext, List<int> keyBytes) async {
    final cipher = AesGcm.with256bits();
    final secretKey = await cipher.newSecretKeyFromBytes(keyBytes);
    final secretBox = await cipher.encrypt(utf8.encode(plaintext), secretKey: secretKey);
    return base64Encode(secretBox.concatenation());
  }

  Future<String> _decryptData(String ciphertextBase64, List<int> keyBytes) async {
    final cipher = AesGcm.with256bits();
    final secretKey = await cipher.newSecretKeyFromBytes(keyBytes);
    final concatenationBytes = base64Decode(ciphertextBase64);
    final secretBox = SecretBox.fromConcatenation(concatenationBytes, nonceLength: 12, macLength: 16);
    final decryptedBytes = await cipher.decrypt(secretBox, secretKey: secretKey);
    return utf8.decode(decryptedBytes);
  }

  Future<List<int>> _deriveKeyFromPassword(String password) async {
    final bytes = utf8.encode(password);
    final hash = await Sha256().hash(bytes);
    return hash.bytes;
  }

  // --- SHARE REGISTRY READ/WRITE METHODS (Config Channel) ---

  Future<int?> _resolveConfigChannel() async {
    final configSync = _ref.read(configSyncServiceProvider);
    return await configSync.findConfigChannel();
  }

  Future<List<ShareRegistryEntry>> getShareRegistry() async {
    final telegram = _ref.read(telegramServiceProvider.notifier);
    final masterKeyBytes = _ref.read(masterKeyProvider);
    if (masterKeyBytes == null) {
      AppLogger.warning('ShareService: Vault is locked - cannot read Share Registry');
      return [];
    }

    final configChatId = await _resolveConfigChannel();
    if (configChatId == null) {
      AppLogger.warning('ShareService: Config channel not found - registry is empty');
      return [];
    }

    try {
      var searchRes = await telegram.sendRequest({
        "@type": "searchChatMessages",
        "chat_id": configChatId,
        "query": "SHARE_REGISTRY_v2",
        "limit": 5
      });

      List<dynamic> messages = searchRes['messages'] ?? [];
      if (messages.isEmpty) {
        final history = await telegram.sendRequest({
          "@type": "getChatHistory",
          "chat_id": configChatId,
          "from_message_id": 0,
          "offset": 0,
          "limit": 30,
          "only_local": false,
        });
        messages = history['messages'] ?? [];
      }

      for (final msg in messages) {
        final content = msg['content'];
        if (content == null) continue;

        if (content['@type'] == 'messageText') {
          final text = content['text']?['text'] as String?;
          if (text != null && (text.contains('SHARE_REGISTRY_v2') || text.contains('SHARE_REGISTRY_v1'))) {
            final lines = text.split('\n');
            final payloadLine = lines.lastWhere((l) => l.trim().isNotEmpty);
            final decryptedText = await _decryptData(payloadLine.trim(), masterKeyBytes);
            final List decoded = jsonDecode(decryptedText);
            return decoded.map((e) => ShareRegistryEntry.fromJson(e)).toList();
          }
        }

        if (content['@type'] == 'messageDocument') {
          final captionText = content['caption']?['text'] as String?;
          if (captionText != null && (captionText.contains('SHARE_REGISTRY_v2') || captionText.contains('SHARE_REGISTRY_v1'))) {
            final doc = content['document'];
            if (doc != null && doc['document'] != null) {
              final fileId = doc['document']['id'] as int;
              
              await telegram.downloadFile(fileId);
              String? localPath;
              for (var attempt = 0; attempt < 60; attempt++) {
                final fileInfo = await telegram.sendRequest({'@type': 'getFile', 'file_id': fileId});
                final local = fileInfo['local'] as Map<String, dynamic>?;
                if (local != null && local['is_downloading_completed'] == true && local['path'] != null && (local['path'] as String).isNotEmpty) {
                  localPath = local['path'] as String;
                  break;
                }
                await Future.delayed(const Duration(milliseconds: 250));
              }

              if (localPath != null) {
                final file = File(localPath);
                final encryptedContent = await file.readAsString();
                final decryptedText = await _decryptData(encryptedContent.trim(), masterKeyBytes);
                final List decoded = jsonDecode(decryptedText);
                return decoded.map((e) => ShareRegistryEntry.fromJson(e)).toList();
              }
            }
          }
        }
      }
    } catch (e, s) {
      AppLogger.error('ShareService: Error reading Share Registry', e, s);
    }
    return [];
  }

  Future<void> _updateShareRegistry(List<ShareRegistryEntry> registry) async {
    final telegram = _ref.read(telegramServiceProvider.notifier);
    final masterKeyBytes = _ref.read(masterKeyProvider);
    if (masterKeyBytes == null) return;

    final configChatId = await _resolveConfigChannel();
    if (configChatId == null) {
      AppLogger.warning('ShareService: Config channel not found - cannot update registry');
      return;
    }

    try {
      final registryJson = jsonEncode(registry.map((e) => e.toJson()).toList());
      final encryptedBase64 = await _encryptData(registryJson, masterKeyBytes);

      final searchRes = await telegram.sendRequest({
        "@type": "searchChatMessages",
        "chat_id": configChatId,
        "query": "SHARE_REGISTRY_v2",
        "limit": 10
      });
      final List<dynamic> oldMessages = searchRes['messages'] ?? [];
      final List<int> oldMessageIds = oldMessages.map((m) => m['id'] as int).toList();

      if (encryptedBase64.length <= 3500) {
        final fullText = '⚠️ AeroDrive Share Registry [SHARE_REGISTRY_v2] ⚠️\n'
            'DO NOT DELETE OR EDIT THIS MESSAGE\n\n'
            '$encryptedBase64';

        if (oldMessageIds.isNotEmpty) {
          await telegram.sendRequest({
            "@type": "deleteMessages",
            "chat_id": configChatId,
            "message_ids": oldMessageIds,
            "revoke": true
          });
        }

        final sent = await telegram.sendRequest({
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
        
        if (sent['@type'] != 'error') {
          try {
            await telegram.sendRequest({
              "@type": "pinChatMessage",
              "chat_id": configChatId,
              "message_id": sent['id'],
              "disable_notification": true,
              "only_for_self": false
            });
          } catch (pinError) {
            AppLogger.warning('ShareService: Could not pin registry message (non-fatal): $pinError');
          }
        }
      } else {
        final tempDir = await getTemporaryDirectory();
        final tempFile = File('${tempDir.path}/shares_registry.reg');
        await tempFile.writeAsString(encryptedBase64);

        if (oldMessageIds.isNotEmpty) {
          await telegram.sendRequest({
            "@type": "deleteMessages",
            "chat_id": configChatId,
            "message_ids": oldMessageIds,
            "revoke": true
          });
        }

        final sent = await telegram.uploadDocument(
          configChatId,
          tempFile.path,
          caption: 'AeroDrive Share Registry [SHARE_REGISTRY_v2]',
        );

        if (sent['@type'] != 'error') {
          try {
            await telegram.sendRequest({
              "@type": "pinChatMessage",
              "chat_id": configChatId,
              "message_id": sent['id'],
              "disable_notification": true,
              "only_for_self": false
            });
          } catch (pinError) {
            AppLogger.warning('ShareService: Could not pin registry message (non-fatal): $pinError');
          }
        }

        if (await tempFile.exists()) {
          await tempFile.delete();
        }
      }
      AppLogger.info('ShareService: Registry successfully updated.');
    } catch (e, s) {
      AppLogger.error('ShareService: Error updating Share Registry', e, s);
    }
  }

  // --- PUBLIC SHARE CHANNEL SETUP ---

  Future<void> _archiveAndMute(TelegramService telegramService, int chatId) async {
    await telegramService.sendRequest({
      "@type": "addChatToList",
      "chat_id": chatId,
      "chat_list": {"@type": "chatListArchive"}
    });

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
      final byteData = await rootBundle.load('assets/icon.png');
      final buffer = byteData.buffer;

      final tempDir = await getTemporaryDirectory();
      final tempFile = File('${tempDir.path}/aerodrive_icon.png');
      await tempFile.writeAsBytes(buffer.asUint8List(byteData.offsetInBytes, byteData.lengthInBytes));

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
      AppLogger.info('ShareService: Set channel icon successfully.');
    } catch (e, s) {
      AppLogger.error('ShareService: Error setting channel icon', e, s);
    }
  }

  Future<Map<String, dynamic>> _getOrCreatePublicShareChannel() async {
    final telegram = _ref.read(telegramServiceProvider.notifier);
    final settingsRepo = _ref.read(settingsRepositoryProvider);

    final storedId = await settingsRepo.getSetting('public_share_channel_id');
    final storedUser = await settingsRepo.getSetting('public_share_channel_username');
    final storedInvite = await settingsRepo.getSetting('public_share_channel_invite');

    if (storedId != null && storedId.isNotEmpty) {
      try {
        final chatId = int.parse(storedId);
        final check = await telegram.checkAdminStatus(chatId);
        if (check['is_admin'] == true) {
          var invite = storedInvite;
          if (invite == null || invite.isEmpty) {
            try {
              final inviteRes = await telegram.sendRequest({
                "@type": "createChatInviteLink",
                "chat_id": chatId,
                "name": "AeroDrive Public Share",
                "creates_join_request": false,
              });
              invite = inviteRes['invite_link'] as String?;
              if (invite != null && invite.isNotEmpty) {
                await settingsRepo.setSetting('public_share_channel_invite', invite);
              }
            } catch (e) {
              AppLogger.warning('Failed to generate missing invite link: $e');
            }
          }
          return {
            'id': chatId,
            'username': storedUser,
            'invite': invite,
          };
        } else {
          AppLogger.warning('Stored public share channel $storedId is no longer admin-accessible. Re-creating...');
        }
      } catch (e) {
        AppLogger.warning('Failed to verify stored public share channel: $e. Re-creating...');
      }
      // Clear invalid stored channel settings
      await settingsRepo.setSetting('public_share_channel_id', '');
      await settingsRepo.setSetting('public_share_channel_username', '');
      await settingsRepo.setSetting('public_share_channel_invite', '');
    }

    final response = await telegram.createNewChannel(
      "AeroDrive Public Shares",
      "AeroDrive Public Share Storage [AERODRIVE_PUBLIC_SHARES_v1]"
    );

    if (response['@type'] == 'error') {
      throw Exception('Failed to create sharing channel: ${response['message']}');
    }

    final int chatId = response['id'];
    int? supergroupId;
    if (response['type'] != null && response['type']['@type'] == 'chatTypeSupergroup') {
      supergroupId = response['type']['supergroup_id'] as int?;
    }

    if (supergroupId == null) {
      try {
        final chat = await telegram.sendRequest({'@type': 'getChat', 'chat_id': chatId});
        if (chat['type'] != null && chat['type']['@type'] == 'chatTypeSupergroup') {
          supergroupId = chat['type']['supergroup_id'] as int?;
        }
      } catch (e) {
        AppLogger.error('Failed to resolve supergroup_id for chat $chatId', e);
      }
    }

    await Future.delayed(const Duration(seconds: 1));

    await _archiveAndMute(telegram, chatId);
    await _setChannelIcon(telegram, chatId);

    // Keep the supergroup/channel private by default - no username set.
    const String finalUsername = '';

    final inviteRes = await telegram.sendRequest({
      "@type": "createChatInviteLink",
      "chat_id": chatId,
      "name": "AeroDrive Public Share",
      "creates_join_request": false,
    });
    final inviteLink = inviteRes['invite_link'] as String?;

    await settingsRepo.setSetting('public_share_channel_id', chatId.toString());
    await settingsRepo.setSetting('public_share_channel_username', finalUsername);
    if (inviteLink != null) {
      await settingsRepo.setSetting('public_share_channel_invite', inviteLink);
    }

    try {
      final configSync = _ref.read(configSyncServiceProvider);
      await configSync.syncConfigToChannel();
    } catch (e) {
      AppLogger.error('ShareService: Failed to sync configuration to channel', e);
    }

    return {
      'id': chatId,
      'username': null,
      'invite': inviteLink,
    };
  }

  // --- RECURSIVE DEK AND FILE METADATA GATHERING ---

  Future<Map<String, dynamic>> _gatherFolderMetadata(String folderId, AeroDriveDatabase db) async {
    final files = await (db.select(db.files)
      ..where((f) => f.folderId.equals(folderId) & f.deletedAt.isNull())
    ).get();

    final subfolders = await (db.select(db.folders)
      ..where((f) => f.parentId.equals(folderId) & f.deletedAt.isNull())
    ).get();

    final List<Map<String, dynamic>> filesJson = [];
    for (final file in files) {
      final chunks = await (db.select(db.chunks)..where((c) => c.fileId.equals(file.id))).get();
      final keyAndIv = await _decryptFileDekAndIv(file);
      final dekBytes = keyAndIv[0];
      final ctrIvBytes = keyAndIv[1];
      
      filesJson.add({
        'id': file.id,
        'name': file.name,
        'size': file.size,
        'mime_type': file.mimeType,
        'dek': base64Encode(dekBytes!),
        'ctr_iv': ctrIvBytes != null ? base64Encode(ctrIvBytes) : null,
        'chunks': chunks.map((c) => {
          'index': c.chunkIndex,
          'size': c.size,
          'message_id': c.messageId,
          'channel_id': c.channelId,
        }).toList(),
      });
    }

    final List<Map<String, dynamic>> subfoldersJson = [];
    for (final sub in subfolders) {
      final metadata = await _gatherFolderMetadata(sub.id, db);
      subfoldersJson.add(metadata);
    }

    final folder = await (db.select(db.folders)..where((f) => f.id.equals(folderId))).getSingle();

    return {
      'id': folder.id,
      'name': folder.name,
      'files': filesJson,
      'subfolders': subfoldersJson,
    };
  }

  Future<List<List<int>?>> _decryptFileDekAndIv(FileData file) async {
    final masterKey = _ref.read(masterKeyProvider);
    if (masterKey == null) throw Exception("Vault is locked");
    if (file.sha256Hash == null) throw Exception("File key is empty");

    final parts = file.sha256Hash!.contains('|') 
        ? file.sha256Hash!.split('|') 
        : file.sha256Hash!.split(':');

    if (parts.length >= 3) {
      final nonce = base64Decode(parts[0]);
      final mac = Mac(base64Decode(parts[1]));
      final cipherText = base64Decode(parts[2]);
      
      final cipher = AesGcm.with256bits();
      final secretKey = await cipher.newSecretKeyFromBytes(masterKey);
      final dekBytes = await cipher.decrypt(
        SecretBox(cipherText, nonce: nonce, mac: mac),
        secretKey: secretKey,
      );

      List<int>? ctrIv;
      if (parts.length >= 4) {
        ctrIv = base64Decode(parts[3]);
      }
      return [dekBytes, ctrIv];
    }
    
    if (file.sha256Hash!.contains(',')) {
      return [file.sha256Hash!.split(',').map((s) => int.parse(s.trim())).toList(), null];
    }
    return [base64Decode(file.sha256Hash!), null];
  }

  Future<File> _downloadTelegramMessageDocument(int channelId, int messageId) async {
    final telegram = _ref.read(telegramServiceProvider.notifier);
    final message = await telegram.sendRequest({
      "@type": "getMessage",
      "chat_id": channelId,
      "message_id": messageId,
    });

    if (message['@type'] == 'error') {
      throw Exception("Failed to retrieve chunk message. The share link might have been revoked by the owner.");
    }

    final content = message['content'];
    if (content == null || content['@type'] != 'messageDocument') {
      throw Exception("Invalid message format: expected messageDocument.");
    }

    final doc = content['document'];
    if (doc == null || doc['document'] == null) {
      throw Exception("Document object not found in chunk message.");
    }

    final fileId = doc['document']['id'] as int;
    await telegram.downloadFile(fileId);

    String? localPath;
    for (var attempt = 0; attempt < 120; attempt++) {
      final fileInfo = await telegram.sendRequest({'@type': 'getFile', 'file_id': fileId});
      final local = fileInfo['local'] as Map<String, dynamic>?;
      if (local != null && local['is_downloading_completed'] == true && local['path'] != null && (local['path'] as String).isNotEmpty) {
        localPath = local['path'] as String;
        break;
      }
      await Future.delayed(const Duration(milliseconds: 250));
    }

    if (localPath == null) {
      throw Exception("Failed to download chunk file from Telegram.");
    }

    return File(localPath);
  }

  Future<void> _copyAndReEncryptFile(
    Map<String, dynamic> fileJson,
    String? targetFolderId,
    AeroDriveDatabase db,
    List<int> receiverMasterKey,
    int receiverChannelId,
  ) async {
    final fileId = fileJson['id'] as String;
    final fileName = fileJson['name'] as String;
    final fileSize = fileJson['size'] as int?;
    final fileMimeType = fileJson['mime_type'] as String?;
    final senderDekBytes = base64Decode(fileJson['dek'] as String);
    final senderCtrIvBytes = fileJson['ctr_iv'] != null ? base64Decode(fileJson['ctr_iv'] as String) : null;
    final chunks = fileJson['chunks'] as List;

    final random = Random.secure();
    final receiverDekBytes = List<int>.generate(32, (_) => random.nextInt(256));
    final isStreamable = fileMimeType != null && (fileMimeType.startsWith('video/') || fileMimeType.startsWith('audio/'));
    final List<int>? receiverCtrIvBytes = isStreamable ? List<int>.generate(16, (_) => random.nextInt(256)) : null;

    final tempDir = await getTemporaryDirectory();
    final engine = EncryptionEngine();
    final telegram = _ref.read(telegramServiceProvider.notifier);

    final List<Map<String, dynamic>> uploadedChunks = [];
    var globalByteOffset = 0;

    for (var i = 0; i < chunks.length; i++) {
      final chunkJson = chunks[i];
      final senderChannelId = chunkJson['channel_id'] as int;
      final senderMessageId = chunkJson['message_id'] as int;
      final chunkSize = chunkJson['size'] as int?;

      final File senderChunkFile = await _downloadTelegramMessageDocument(senderChannelId, senderMessageId);

      final File tempPlaintextChunkFile = File('${tempDir.path}/temp_plaintext_${fileId}_$i.tmp');
      await engine.decryptDiskToStream(
        encryptedChunkFile: senderChunkFile,
        outputFile: tempPlaintextChunkFile,
        dekBytes: senderDekBytes,
        append: false,
        ctrIv: senderCtrIvBytes,
        globalByteOffset: globalByteOffset,
      );

      final tempEncryptedChunkPaths = await engine.encryptStreamToDisk(
        sourceFile: tempPlaintextChunkFile,
        outputDirectory: tempDir.path,
        dekBytes: receiverDekBytes,
        ctrIv: receiverCtrIvBytes,
      );

      final File receiverChunkFile = File(tempEncryptedChunkPaths.first);

      final cipher = AesGcm.with256bits();
      final secretKey = await cipher.newSecretKeyFromBytes(receiverMasterKey);
      final nonce = cipher.newNonce();
      final secretBox = await cipher.encrypt(
        receiverDekBytes,
        secretKey: secretKey,
        nonce: nonce,
      );
      final wrappedDekBase64 = '${base64Encode(secretBox.nonce)}|${base64Encode(secretBox.mac.bytes)}|${base64Encode(secretBox.cipherText)}';

      final chunkCaption = await ManifestEncoder.encodeFileManifest(
        fileId: fileId,
        fileName: fileName,
        parentFolderId: targetFolderId,
        masterKey: secretKey,
        hash: '',
        size: fileSize ?? 0,
        mime: fileMimeType ?? 'application/octet-stream',
        wrappedDekBase64: wrappedDekBase64,
        ctrIvBase64: receiverCtrIvBytes != null ? base64Encode(receiverCtrIvBytes) : null,
        chunkIndex: i,
        totalChunks: chunks.length,
        isChunked: chunks.length > 1 ? 1 : 0,
      );

      final response = await telegram.uploadDocument(
        receiverChannelId,
        receiverChunkFile.path,
        caption: chunkCaption,
      );

      if (response['@type'] == 'error') {
        throw Exception('Failed to upload chunk to storage: ${response['message']}');
      }

      final int messageId = response['id'];
      final int actualChunkSize = await receiverChunkFile.length();

      uploadedChunks.add({
        'index': i,
        'size': actualChunkSize,
        'message_id': messageId,
        'channel_id': receiverChannelId,
      });

      try {
        if (await senderChunkFile.exists()) await senderChunkFile.delete();
        if (await tempPlaintextChunkFile.exists()) await tempPlaintextChunkFile.delete();
        if (await receiverChunkFile.exists()) await receiverChunkFile.delete();
      } catch (_) {}

      globalByteOffset += chunkSize ?? 0;
    }

    final cipher = AesGcm.with256bits();
    final secretKey = await cipher.newSecretKeyFromBytes(receiverMasterKey);
    final nonce = cipher.newNonce();
    final secretBox = await cipher.encrypt(
      receiverDekBytes,
      secretKey: secretKey,
      nonce: nonce,
    );
    var wrappedDekString = '${base64Encode(secretBox.nonce)}|${base64Encode(secretBox.mac.bytes)}|${base64Encode(secretBox.cipherText)}';
    if (receiverCtrIvBytes != null) {
      wrappedDekString = '$wrappedDekString|${base64Encode(receiverCtrIvBytes)}';
    }

    await db.into(db.files).insert(
      FilesCompanion.insert(
        id: fileId,
        name: fileName,
        folderId: drift.Value(targetFolderId),
        size: drift.Value(fileSize),
        mimeType: drift.Value(fileMimeType),
        sha256Hash: drift.Value(wrappedDekString),
        isEncrypted: const drift.Value(true),
        isChunked: drift.Value(chunks.length > 1),
        totalChunks: drift.Value(chunks.length),
        createdAt: drift.Value(DateTime.now()),
        updatedAt: drift.Value(DateTime.now()),
      ),
      mode: drift.InsertMode.insertOrIgnore,
    );

    for (final chunkInfo in uploadedChunks) {
      await db.into(db.chunks).insert(
        ChunksCompanion.insert(
          id: const Uuid().v4(),
          fileId: drift.Value(fileId),
          chunkIndex: drift.Value(chunkInfo['index'] as int),
          channelId: drift.Value(chunkInfo['channel_id'] as int),
          messageId: drift.Value(chunkInfo['message_id'] as int),
          size: drift.Value(chunkInfo['size'] as int?),
        ),
        mode: drift.InsertMode.insertOrIgnore,
      );
    }
  }

  // --- RECURSIVE METADATA INSERTION ---

  Future<void> _importFolderMetadata(
    Map<String, dynamic> metadata,
    String? parentId,
    AeroDriveDatabase db,
    List<int> receiverMasterKey,
    int receiverChannelId,
  ) async {
    final folderId = metadata['id'] as String;
    final folderName = metadata['name'] as String;

    await db.into(db.folders).insert(
      FoldersCompanion.insert(
        id: folderId,
        name: folderName,
        parentId: drift.Value(parentId),
        createdAt: drift.Value(DateTime.now()),
      ),
      mode: drift.InsertMode.insertOrIgnore,
    );

    final files = metadata['files'] as List;
    for (final fileJson in files) {
      await _copyAndReEncryptFile(
        fileJson as Map<String, dynamic>,
        folderId,
        db,
        receiverMasterKey,
        receiverChannelId,
      );
    }

    final subfolders = metadata['subfolders'] as List;
    for (final subJson in subfolders) {
      await _importFolderMetadata(
        subJson as Map<String, dynamic>,
        folderId,
        db,
        receiverMasterKey,
        receiverChannelId,
      );
    }
  }

  // --- GENERATE AND IMPORT SHARE LINKS (Manifest Pointer Flow) ---

  Future<String> generateShareLink({
    FileData? file,
    FolderData? folder,
    String? password,
  }) async {
    if (file == null && folder == null) {
      throw Exception('Either file or folder must be specified for sharing.');
    }

    final db = _ref.read(databaseProvider);
    final telegram = _ref.read(telegramServiceProvider.notifier);

    // 1. Resolve/Create Public Share Channel
    final shareChanInfo = await _getOrCreatePublicShareChannel();
    final int shareChatId = shareChanInfo['id'];
    final String? inviteLink = shareChanInfo['invite'];

    // 2. Gather source chunks and copy-forward them to the Public Share Channel
    final Map<String, dynamic> manifestPayload;
    final List<int> allForwardedMessageIds = [];
    final String name;

    if (file != null) {
      name = file.name;
      final chunks = await (db.select(db.chunks)
        ..where((c) => c.fileId.equals(file.id))
        ..orderBy([(c) => drift.OrderingTerm.asc(c.chunkIndex)])
      ).get();
      if (chunks.isEmpty) throw Exception('No uploaded chunks found for file: ${file.name}');

      // Group chunks by source channel and forward in batches of max 100
      // (Telegram rejects >100 message_ids in a single forwardMessages call, e.g. 4GB+ videos have 200+ chunks)
      final Map<int, int> forwardedMapping = {};
      final Map<int, List<ChunkData>> channelChunkGroups = {};
      for (final c in chunks) {
        final cid = c.channelId!;
        channelChunkGroups.putIfAbsent(cid, () => []).add(c);
      }

      for (final entry in channelChunkGroups.entries) {
        final sourceChatId = entry.key;
        final chanChunks = entry.value;

        for (var i = 0; i < chanChunks.length; i += 100) {
          final batchChunks = chanChunks.sublist(i, (i + 100) < chanChunks.length ? i + 100 : chanChunks.length);
          final batchMsgIds = batchChunks.map((c) => c.messageId!).toList();

          List<int> batchNewIds = [];
          try {
            final forwardedMsgs = await telegram.sendRequest({
              "@type": "forwardMessages",
              "chat_id": shareChatId,
              "from_chat_id": sourceChatId,
              "message_ids": batchMsgIds,
              "send_copy": true,
            });

            if (forwardedMsgs['@type'] == 'error') {
              AppLogger.warning('forwardMessages batch failed (${forwardedMsgs['message']}), falling back to direct re-send');
              batchNewIds = await _resendChunksDirect(telegram, sourceChatId, batchMsgIds, shareChatId, batchChunks);
            } else {
              final List messagesList = forwardedMsgs['messages'] ?? [];
              batchNewIds = await _waitForMessagesSend(telegram, messagesList);
            }
          } catch (e) {
            AppLogger.warning('forwardMessages batch threw, trying alternative: $e');
            batchNewIds = await _resendChunksDirect(telegram, sourceChatId, batchMsgIds, shareChatId, batchChunks);
          }

          for (var j = 0; j < batchChunks.length && j < batchNewIds.length; j++) {
            forwardedMapping[batchChunks[j].chunkIndex ?? (i + j)] = batchNewIds[j];
            allForwardedMessageIds.add(batchNewIds[j]);
          }
        }
      }

      final List<int> newMsgIds = List<int>.generate(
        chunks.length,
        (idx) => forwardedMapping[chunks[idx].chunkIndex ?? idx]!,
      );

      final keyAndIv = await _decryptFileDekAndIv(file);
      final dekBytes = keyAndIv[0];
      final ctrIvBytes = keyAndIv[1];

      manifestPayload = {
        'type': 'file',
        'id': file.id,
        'name': file.name,
        'size': file.size,
        'mime_type': file.mimeType,
        'dek': base64Encode(dekBytes!),
        'ctr_iv': ctrIvBytes != null ? base64Encode(ctrIvBytes) : null,
        'invite_link': inviteLink,
        'channel_id': shareChatId,
        'chunks': List.generate(chunks.length, (idx) => {
          'index': chunks[idx].chunkIndex,
          'size': chunks[idx].size,
          'message_id': newMsgIds[idx],
          'channel_id': shareChatId,
        }),
      };
    } else {
      name = folder!.name;
      
      // Recursively gather all folders and files metadata
      final folderMetadata = await _gatherFolderMetadata(folder.id, db);

      // Collect all source chunk message IDs for forwarding
      final List<Map<String, dynamic>> allChunksToForward = [];
      
      void collectChunks(Map<String, dynamic> node) {
        final List files = node['files'] ?? [];
        for (final fileJson in files) {
          final List chunks = fileJson['chunks'] ?? [];
          for (final chunk in chunks) {
            allChunksToForward.add(chunk);
          }
        }
        final List subs = node['subfolders'] ?? [];
        for (final sub in subs) {
          collectChunks(sub);
        }
      }
      
      collectChunks(folderMetadata);

      if (allChunksToForward.isEmpty) {
        throw Exception('Folder is empty or contains no uploaded files.');
      }

      // Group chunks by source channel to forward in batches (max 100 per call)
      final Map<int, List<int>> channelGroups = {};
      for (final chunk in allChunksToForward) {
        final chanId = chunk['channel_id'] as int;
        final msgId = chunk['message_id'] as int;
        channelGroups.putIfAbsent(chanId, () => []).add(msgId);
      }

      final Map<int, int> forwardedMapping = {};
      for (final entry in channelGroups.entries) {
        final srcChanId = entry.key;
        final srcMsgIds = entry.value;

        for (var i = 0; i < srcMsgIds.length; i += 100) {
          final batch = srcMsgIds.sublist(i, i + 100 > srcMsgIds.length ? srcMsgIds.length : i + 100);
          final res = await telegram.sendRequest({
            "@type": "forwardMessages",
            "chat_id": shareChatId,
            "from_chat_id": srcChanId,
            "message_ids": batch,
            "send_copy": true,
          });

          if (res['@type'] == 'error') {
            throw Exception('Failed to forward folder batch: ${res['message']}');
          }

          final List messagesList = res['messages'] ?? [];
          final List<int> newMsgIds = await _waitForMessagesSend(telegram, messagesList);
          allForwardedMessageIds.addAll(newMsgIds);

          for (var j = 0; j < batch.length; j++) {
            forwardedMapping[batch[j]] = newMsgIds[j];
          }
        }
      }

      // Re-map the message IDs in the metadata JSON
      void remapChunkIds(Map<String, dynamic> node) {
        final List files = node['files'] ?? [];
        for (final fileJson in files) {
          final List chunks = fileJson['chunks'] ?? [];
          for (final chunk in chunks) {
            final oldMsgId = chunk['message_id'] as int;
            chunk['message_id'] = forwardedMapping[oldMsgId];
            chunk['channel_id'] = shareChatId;
          }
        }
        final List subs = node['subfolders'] ?? [];
        for (final sub in subs) {
          remapChunkIds(sub);
        }
      }

      remapChunkIds(folderMetadata);
      manifestPayload = {
        'type': 'folder',
        'invite_link': inviteLink,
        'channel_id': shareChatId,
        'folder': folderMetadata,
      };
    }

    // 3. Derive Encryption Key & Encrypt the Share Manifest
    final List<int> keyBytes;
    final bool hasPassword = password != null && password.isNotEmpty;

    if (hasPassword) {
      keyBytes = await _deriveKeyFromPassword(password);
    } else {
      keyBytes = List<int>.generate(32, (_) => Random.secure().nextInt(256));
    }

    final encryptedManifestBase64 = await _encryptData(jsonEncode(manifestPayload), keyBytes);
    final String fullManifestText = '⚠️ AeroDrive Share Manifest [SHARE_MANIFEST_v1] ⚠️\n'
        'DO NOT DELETE OR EDIT THIS MESSAGE\n\n'
        '$encryptedManifestBase64';

    // 4. Send Manifest Message to the Public Share Channel
    final sentManifestMsg = await telegram.sendRequest({
      "@type": "sendMessage",
      "chat_id": shareChatId,
      "input_message_content": {
        "@type": "inputMessageText",
        "text": {
          "@type": "formattedText",
          "text": fullManifestText,
          "entities": []
        },
        "disable_web_page_preview": true,
        "clear_draft": true
      }
    });

    if (sentManifestMsg['@type'] == 'error') {
      throw Exception('Failed to post share manifest to Telegram channel: ${sentManifestMsg['message']}');
    }

    final int manifestMessageId = await _waitForMessageSend(
      telegram,
      sentManifestMsg['id'] as int,
      sentManifestMsg,
    );
    
    // Add the manifest message itself to the list of message IDs for revocation
    allForwardedMessageIds.add(manifestMessageId);

    // 5. Generate Zero-Knowledge Share link pointing to this Manifest
    final String shareId = _uuid.v4();
    final String publicUrl;

    final payloadMap = {
      'invite': inviteLink ?? '',
      'channelId': shareChatId,
      'manifest': manifestMessageId,
      'id': shareId,
      if (!hasPassword) 'manifestKey': base64Url.encode(keyBytes),
    };
    final payloadStr = jsonEncode(payloadMap);
    
    // Encrypt the URL query payload map using the global app key!
    final globalAppKey = await _getGlobalAppKey();
    final encryptedPayloadStr = await _encryptData(payloadStr, globalAppKey);
    final pParam = Uri.encodeComponent(encryptedPayloadStr);

    if (hasPassword) {
      publicUrl = 'aerodrive://share?p=$pParam&hasPassword=1';
    } else {
      publicUrl = 'aerodrive://share?p=$pParam';
    }

    // 6. Update the Config Channel Share Registry Pointer
    final registry = await getShareRegistry();
    registry.add(ShareRegistryEntry(
      id: shareId,
      name: name,
      isFolder: folder != null,
      channelId: shareChatId,
      manifestMessageId: manifestMessageId,
      messageIds: allForwardedMessageIds, // Tiny pointer containing chunk & manifest msg IDs
      createdAt: DateTime.now(),
      revoked: false,
      sourceId: file?.id ?? folder?.id,
      manifestKeyBase64: !hasPassword ? base64Url.encode(keyBytes) : null,
    ));
    await _updateShareRegistry(registry);

    return publicUrl;
  }

  static const String _globalAppPassphrase = "AeroDrive_Global_Secure_Sharing_Key_2026!";
  
  Future<List<int>> _getGlobalAppKey() async {
    final bytes = utf8.encode(_globalAppPassphrase);
    final hash = await Sha256().hash(bytes);
    return hash.bytes;
  }

  Future<void> _addTempJoinedChannel(int chatId) async {
    final settingsRepo = _ref.read(settingsRepositoryProvider);
    final tempJoinedStr = await settingsRepo.getSetting('temp_joined_sharing_channels') ?? '[]';
    final List<dynamic> joinedList = jsonDecode(tempJoinedStr);
    if (!joinedList.contains(chatId)) {
      joinedList.add(chatId);
      await settingsRepo.setSetting('temp_joined_sharing_channels', jsonEncode(joinedList));
      try {
        await _ref.read(configSyncServiceProvider).syncConfigToChannel();
      } catch (_) {}
    }
  }

  Future<void> _removeTempJoinedChannel(int chatId) async {
    final settingsRepo = _ref.read(settingsRepositoryProvider);
    final tempJoinedStr = await settingsRepo.getSetting('temp_joined_sharing_channels') ?? '[]';
    final List<dynamic> joinedList = jsonDecode(tempJoinedStr);
    if (joinedList.contains(chatId)) {
      joinedList.remove(chatId);
      await settingsRepo.setSetting('temp_joined_sharing_channels', jsonEncode(joinedList));
      try {
        await _ref.read(configSyncServiceProvider).syncConfigToChannel();
      } catch (_) {}
    }
  }

  Future<void> _saveImportState(String taskId, Map<String, dynamic> state) async {
    final settingsRepo = _ref.read(settingsRepositoryProvider);
    await settingsRepo.setSetting('import_task_${taskId}_state', jsonEncode(state));

    final activeTasksStr = await settingsRepo.getSetting('active_import_tasks') ?? '[]';
    final List<dynamic> activeTasks = jsonDecode(activeTasksStr);
    if (!activeTasks.contains(taskId)) {
      activeTasks.add(taskId);
      await settingsRepo.setSetting('active_import_tasks', jsonEncode(activeTasks));
    }
    try {
      await _ref.read(configSyncServiceProvider).syncConfigToChannel();
    } catch (_) {}
  }

  Future<void> discardImportTask(String taskId) async {
    final settingsRepo = _ref.read(settingsRepositoryProvider);
    final stateStr = await settingsRepo.getSetting('import_task_${taskId}_state');
    if (stateStr != null) {
      try {
        final Map<String, dynamic> state = jsonDecode(stateStr);
        final int? shareChannelId = state['channelId'] as int?;
        if (shareChannelId != null) {
          final readyClients = _ref.read(telegramManagerProvider)
              .where((c) => c.authState == TelegramAuthState.ready)
              .toList();
          for (final client in readyClients) {
            try {
              await client.sendRequest({
                "@type": "leaveChat",
                "chat_id": shareChannelId,
              });
            } catch (_) {}
          }
          await _removeTempJoinedChannel(shareChannelId);
        }
      } catch (_) {}
    }

    await settingsRepo.setSetting('import_task_${taskId}_state', '');
    final activeTasksStr = await settingsRepo.getSetting('active_import_tasks') ?? '[]';
    final List<dynamic> activeTasks = jsonDecode(activeTasksStr);
    if (activeTasks.contains(taskId)) {
      activeTasks.remove(taskId);
      await settingsRepo.setSetting('active_import_tasks', jsonEncode(activeTasks));
    }
    try {
      await _ref.read(configSyncServiceProvider).syncConfigToChannel();
    } catch (_) {}
  }

  Future<Map<String, dynamic>?> getInterruptedImportTask() async {
    final settingsRepo = _ref.read(settingsRepositoryProvider);
    final activeTasksStr = await settingsRepo.getSetting('active_import_tasks') ?? '[]';
    final List<dynamic> activeTasks = jsonDecode(activeTasksStr);
    if (activeTasks.isEmpty) return null;

    final String taskId = activeTasks.first as String;
    final stateStr = await settingsRepo.getSetting('import_task_${taskId}_state');
    if (stateStr == null || stateStr.isEmpty) return null;

    final Map<String, dynamic> state = jsonDecode(stateStr);
    if (state['status'] == 'running' || state['status'] == 'interrupted') {
      state['status'] = 'interrupted';
      return state;
    }
    return null;
  }

  Future<void> cleanupInterruptedTempChannels() async {
    final settingsRepo = _ref.read(settingsRepositoryProvider);
    try {
      final tempJoinedStr = await settingsRepo.getSetting('temp_joined_sharing_channels');
      if (tempJoinedStr != null && tempJoinedStr.isNotEmpty) {
        final List<dynamic> joinedIds = jsonDecode(tempJoinedStr);
        if (joinedIds.isNotEmpty) {
          AppLogger.info('ShareService: Cleaning up ${joinedIds.length} interrupted temporary channels...');
          final readyClients = _ref.read(telegramManagerProvider)
              .where((c) => c.authState == TelegramAuthState.ready)
              .toList();

          for (final chatId in joinedIds) {
            for (final client in readyClients) {
              try {
                await client.sendRequest({
                  "@type": "leaveChat",
                  "chat_id": chatId,
                });
              } catch (_) {}
            }
          }
          await settingsRepo.setSetting('temp_joined_sharing_channels', '[]');
          try {
            await _ref.read(configSyncServiceProvider).syncConfigToChannel();
          } catch (_) {}
        }
      }
    } catch (e) {
      AppLogger.error('ShareService: Failed to clean up temp sharing channels', e);
    }
  }

  Future<void> importShareLink(
    String url, {
    String? password,
    String? targetFolderId,
    String? localDownloadDir,
    Future<bool> Function(int totalSize, double speedBytesPerSec)? onConfirm,
  }) async {
    final uri = Uri.parse(url);
    if (uri.scheme != 'aerodrive' || uri.host != 'share') {
      if (!url.startsWith('aerodrive://share')) {
        throw Exception("Invalid share link format");
      }
    }

    final pParam = uri.queryParameters['p'];
    if (pParam == null) {
      throw Exception("Invalid link: missing encrypted data payload");
    }

    final encryptedPayloadStr = Uri.decodeComponent(pParam);
    final hasPassword = uri.queryParameters['hasPassword'] == '1';

    // 1. Decrypt Payload using the global app key
    final globalAppKey = await _getGlobalAppKey();
    final String decryptedPayloadJson;
    try {
      decryptedPayloadJson = await _decryptData(encryptedPayloadStr, globalAppKey);
    } catch (_) {
      throw Exception("Failed to decrypt share link. Link might be corrupted or generated by an incompatible version.");
    }

    final Map<String, dynamic> payload = jsonDecode(decryptedPayloadJson);
    final inviteLink = payload['invite'] as String?;
    final int shareChannelId = payload['channelId'] as int;
    final int manifestMessageId = payload['manifest'] as int;
    final String shareId = payload['id'] as String;

    // 2. Resolve Decryption Key
    final List<int> keyBytes;
    if (hasPassword) {
      if (password == null || password.isEmpty) {
        throw SharePasswordRequiredException("This link is password protected. Enter password to decrypt.");
      }
      keyBytes = await _deriveKeyFromPassword(password);
    } else {
      final manifestKeyBase64 = payload['manifestKey'] as String?;
      if (manifestKeyBase64 == null) {
        throw Exception("Invalid link: missing manifest key");
      }
      keyBytes = base64Url.decode(manifestKeyBase64);
    }

    // 3. Auto-Join Telegram Channel with all ready accounts
    final readyClients = _ref.read(telegramManagerProvider)
        .where((c) => c.authState == TelegramAuthState.ready)
        .toList();
    if (readyClients.isEmpty) {
      throw Exception("No active Telegram accounts logged in.");
    }

    if (inviteLink != null && inviteLink.isNotEmpty) {
      for (final client in readyClients) {
        try {
          final joinRes = await client.sendRequest({
            "@type": "joinChatByInviteLink",
            "invite_link": inviteLink,
          });
          if (joinRes['@type'] != 'error') {
            await _archiveAndMute(client, shareChannelId);
          }
        } catch (e) {
          AppLogger.warning('ShareService: Account failed to join sharing channel: $e');
        }
      }
      await _addTempJoinedChannel(shareChannelId);
    }

    try {
      // 4. Fetch the Share Manifest message from the Public Share Channel
      final primaryClient = readyClients.first;
      try {
        await primaryClient.sendRequest({
          "@type": "getChat",
          "chat_id": shareChannelId,
        });
      } catch (_) {}
      await primaryClient.openChat(shareChannelId);

      Map<String, dynamic>? manifestMsg;

      // 4a. Check local cache via getMessages / getMessage
      try {
        final res = await primaryClient.getMessages(shareChannelId, [manifestMessageId]);
        final messages = res['messages'] as List<dynamic>?;
        if (messages != null && messages.isNotEmpty && messages.first != null && messages.first['@type'] != 'error') {
          manifestMsg = messages.first as Map<String, dynamic>;
        }
      } catch (e) {
        AppLogger.warning('ShareService: getMessages failed for manifest: $e');
      }

      if (manifestMsg == null || manifestMsg['@type'] == 'error') {
        try {
          final res = await primaryClient.sendRequest({
            "@type": "getMessage",
            "chat_id": shareChannelId,
            "message_id": manifestMessageId,
          });
          if (res['@type'] != 'error') {
            manifestMsg = res;
          }
        } catch (e) {
          AppLogger.warning('ShareService: getMessage failed: $e');
        }
      }

      // 4b. Query Telegram server via getChatHistory around manifestMessageId
      if (manifestMsg == null || manifestMsg['@type'] == 'error') {
        try {
          final historyRes = await primaryClient.sendRequest({
            "@type": "getChatHistory",
            "chat_id": shareChannelId,
            "from_message_id": manifestMessageId,
            "offset": -5,
            "limit": 15,
            "only_local": false,
          });
          final msgs = historyRes['messages'] as List<dynamic>?;
          if (msgs != null && msgs.isNotEmpty) {
            manifestMsg = msgs.firstWhere(
              (m) => m != null && m['id'] == manifestMessageId,
              orElse: () => null,
            ) as Map<String, dynamic>?;
          }
        } catch (e) {
          AppLogger.warning('ShareService: getChatHistory from manifestMessageId failed: $e');
        }
      }

      // 4c. Server scan fallback: query latest chat history and match ID or decrypt candidate payload
      if (manifestMsg == null || manifestMsg['@type'] == 'error') {
        for (var attempt = 0; attempt < 2 && (manifestMsg == null || manifestMsg['@type'] == 'error'); attempt++) {
          if (attempt > 0) {
            await Future.delayed(const Duration(milliseconds: 1500));
          }
          try {
            final historyRes = await primaryClient.sendRequest({
              "@type": "getChatHistory",
              "chat_id": shareChannelId,
              "from_message_id": 0,
              "offset": 0,
              "limit": 50,
              "only_local": false,
            });
            final msgs = historyRes['messages'] as List<dynamic>?;
            if (msgs != null && msgs.isNotEmpty) {
              // 1. Direct ID match
              manifestMsg = msgs.firstWhere(
                (m) => m != null && m['id'] == manifestMessageId,
                orElse: () => null,
              ) as Map<String, dynamic>?;

              // 2. Cryptographic payload match
              if (manifestMsg == null) {
                for (final m in msgs) {
                  if (m == null) continue;
                  final content = m['content'];
                  if (content != null && content['@type'] == 'messageText') {
                    final text = content['text']?['text'] as String?;
                    if (text != null && text.contains('SHARE_MANIFEST_v1')) {
                      final lines = text.split('\n');
                      final candidateCipher = lines.lastWhere((l) => l.trim().isNotEmpty).trim();
                      try {
                        final candidateJson = await _decryptData(candidateCipher, keyBytes);
                        final candidateMap = jsonDecode(candidateJson);
                        if (candidateMap is Map) {
                          AppLogger.info('ShareService: Successfully matched manifest payload from channel history (Msg ID: ${m['id']})');
                          manifestMsg = m as Map<String, dynamic>;
                          break;
                        }
                      } catch (_) {
                        // Not matching this key/share
                      }
                    }
                  }
                }
              }
            }
          } catch (e) {
            AppLogger.warning('ShareService: Fallback getChatHistory attempt $attempt failed: $e');
          }
        }
      }

      if (manifestMsg == null || manifestMsg['@type'] == 'error') {
        throw Exception("Failed to retrieve share manifest. The share link might have been revoked by the owner.");
      }

      final content = manifestMsg['content'];
      if (content == null || content['@type'] != 'messageText') {
        throw Exception("Invalid manifest message format on Telegram.");
      }

      final text = content['text']?['text'] as String?;
      if (text == null || !text.contains('SHARE_MANIFEST_v1')) {
        throw Exception("The message retrieved is not a valid AeroDrive share manifest.");
      }

      final lines = text.split('\n');
      final manifestPayloadCipher = lines.lastWhere((l) => l.trim().isNotEmpty).trim();

      // 5. Decrypt Manifest using keyBytes
      final String decryptedJson;
      try {
        decryptedJson = await _decryptData(manifestPayloadCipher, keyBytes);
      } catch (_) {
        throw Exception("Failed to decrypt share manifest.");
      }

      final Map<String, dynamic> manifest = jsonDecode(decryptedJson);

      // 6. Gather target structures and confirm with user
      final type = manifest['type'] as String;
      final String name = type == 'file' ? manifest['name'] as String : manifest['folder']['name'] as String;
      
      final List<Map<String, dynamic>> foldersToCreate = [];
      final Map<String, Map<String, dynamic>> filesToCopy = {};

      if (type == 'file') {
        final fileId = manifest['id'] as String;
        final chunks = (manifest['chunks'] as List? ?? []).map((c) {
          final cMap = Map<String, dynamic>.from(c as Map);
          return {
            'index': cMap['index'],
            'size': cMap['size'],
            'message_id': cMap['message_id'],
            'channel_id': cMap['channel_id'],
            'status': 'pending',
            'receiver_message_id': null,
            'receiver_channel_id': null,
          };
        }).toList();

        filesToCopy[fileId] = {
          'id': fileId,
          'name': manifest['name'],
          'size': manifest['size'],
          'mime_type': manifest['mime_type'],
          'dek': manifest['dek'],
          'ctr_iv': manifest['ctr_iv'],
          'folderId': targetFolderId,
          'chunks': chunks,
          'status': 'pending',
        };
      } else {
        final folderMetadata = manifest['folder'] as Map<String, dynamic>;
        _buildFlatImportList(folderMetadata, targetFolderId, foldersToCreate, filesToCopy);
      }

      // Calculate total size
      var totalSize = 0;
      for (final f in filesToCopy.values) {
        totalSize += (f['size'] as int? ?? 0);
      }

      // Measure internet speed (capped to max 3 seconds)
      double speedBytesPerSec = 1.5 * 1024 * 1024; // Default: 1.5 MB/s
      if (onConfirm != null) {
        try {
          await Future.sync(() async {
            final stopwatch = Stopwatch()..start();
            final client = HttpClient();
            client.connectionTimeout = const Duration(seconds: 2);
            try {
              final request = await client.getUrl(Uri.parse('https://cdnjs.cloudflare.com/ajax/libs/pdf.js/2.16.105/pdf.worker.min.js'))
                  .timeout(const Duration(seconds: 2));
              final response = await request.close().timeout(const Duration(seconds: 2));
              if (response.statusCode == 200) {
                var bytesRead = 0;
                await for (final chunk in response) {
                  bytesRead += chunk.length;
                  if (bytesRead >= 250 * 1024) break; // 250KB is plenty for a quick sample
                }
                stopwatch.stop();
                final durationMs = stopwatch.elapsedMilliseconds;
                if (durationMs > 0) {
                  speedBytesPerSec = (bytesRead / durationMs) * 1000;
                }
              }
            } finally {
              client.close(force: true);
            }
          }).timeout(const Duration(seconds: 3));
        } catch (e) {
          AppLogger.warning('ShareService: Speed test skipped or timed out: $e');
        }

        final confirmed = await onConfirm(totalSize, speedBytesPerSec);
        if (!confirmed) {
          // Leave channels and abort
          for (final client in readyClients) {
            try {
              await client.sendRequest({
                "@type": "leaveChat",
                "chat_id": shareChannelId,
              });
            } catch (_) {}
          }
          await _removeTempJoinedChannel(shareChannelId);
          return;
        }
      }

      // Save initial state to resume later if interrupted
      final Map<String, dynamic> state = {
        'taskId': shareId,
        'inviteLink': inviteLink ?? '',
        'channelId': shareChannelId,
        'manifestMessageId': manifestMessageId,
        'targetFolderId': targetFolderId,
        'localDownloadDir': localDownloadDir,
        'name': name,
        'totalSize': totalSize,
        'bytesTransferred': 0,
        'manifestKey': base64Url.encode(keyBytes),
        'status': 'running',
        'foldersToCreate': foldersToCreate,
        'filesToCopy': filesToCopy,
      };
      final settingsRepo = _ref.read(settingsRepositoryProvider);

      if (localDownloadDir != null && localDownloadDir.isNotEmpty) {
        // Direct Local Download Mode (no cloud re-encryption or re-upload)
        await _executeLocalDownloadLoop(state, localDownloadDir);
      } else {
        await _saveImportState(shareId, state);

        // Reconstruct Database records and download/re-encrypt chunks
        final db = _ref.read(databaseProvider);
        final receiverMasterKey = _ref.read(masterKeyProvider);
        if (receiverMasterKey == null) throw Exception("Vault is locked. Cannot import.");

        var activeChannelStr = await settingsRepo.getSetting('active_channel_id');
        if (activeChannelStr == null || activeChannelStr.isEmpty) {
          final storageListJson = await settingsRepo.getSetting('storage_channels_list');
          if (storageListJson != null && storageListJson.isNotEmpty) {
            try {
              final List<dynamic> list = jsonDecode(storageListJson);
              if (list.isNotEmpty && list.first['id'] != null) {
                activeChannelStr = list.first['id'].toString();
                await settingsRepo.setSetting('active_channel_id', activeChannelStr);
              }
            } catch (_) {}
          }
        }
        if (activeChannelStr == null || activeChannelStr.isEmpty) {
          throw Exception("No active storage channel configured. Cannot import file.");
        }
        final int receiverChannelId = int.parse(activeChannelStr);

        // Execute import loop
        await _executeImportLoop(state, db, receiverMasterKey, receiverChannelId);

        // Success cleanup
        state['status'] = 'completed';
        await settingsRepo.setSetting('import_task_${shareId}_state', '');
        final activeTasksStr = await settingsRepo.getSetting('active_import_tasks') ?? '[]';
        final List<dynamic> activeTasks = jsonDecode(activeTasksStr);
        activeTasks.remove(shareId);
        await settingsRepo.setSetting('active_import_tasks', jsonEncode(activeTasks));
      }

      // Leave channel
      for (final client in readyClients) {
        try {
          await client.sendRequest({
            "@type": "leaveChat",
            "chat_id": shareChannelId,
          });
        } catch (_) {}
      }
      await _removeTempJoinedChannel(shareChannelId);
      
    } catch (e) {
      // Clean up temp joined channel on failure
      for (final client in readyClients) {
        try {
          await client.sendRequest({
            "@type": "leaveChat",
            "chat_id": shareChannelId,
          });
        } catch (_) {}
      }
      await _removeTempJoinedChannel(shareChannelId);
      rethrow;
    }
  }

  Future<void> resumeImport(String taskId) async {
    final settingsRepo = _ref.read(settingsRepositoryProvider);
    final stateStr = await settingsRepo.getSetting('import_task_${taskId}_state');
    if (stateStr == null || stateStr.isEmpty) return;

    final Map<String, dynamic> state = jsonDecode(stateStr);
    state['status'] = 'running';
    await _saveImportState(taskId, state);

    final db = _ref.read(databaseProvider);
    final receiverMasterKey = _ref.read(masterKeyProvider);
    if (receiverMasterKey == null) throw Exception("Vault is locked. Cannot import.");

    var activeChannelStr = await settingsRepo.getSetting('active_channel_id');
    if (activeChannelStr == null || activeChannelStr.isEmpty) {
      final storageListJson = await settingsRepo.getSetting('storage_channels_list');
      if (storageListJson != null && storageListJson.isNotEmpty) {
        try {
          final List<dynamic> list = jsonDecode(storageListJson);
          if (list.isNotEmpty && list.first['id'] != null) {
            activeChannelStr = list.first['id'].toString();
            await settingsRepo.setSetting('active_channel_id', activeChannelStr);
          }
        } catch (_) {}
      }
    }
    if (activeChannelStr == null || activeChannelStr.isEmpty) {
      throw Exception("No active storage channel configured. Cannot import file.");
    }
    final int receiverChannelId = int.parse(activeChannelStr);

    final inviteLink = state['inviteLink'] as String?;
    final int shareChannelId = state['channelId'] as int;

    // Join channels again in case we left
    final readyClients = _ref.read(telegramManagerProvider)
        .where((c) => c.authState == TelegramAuthState.ready)
        .toList();
    if (readyClients.isEmpty) throw Exception("No active Telegram accounts logged in.");

    if (inviteLink != null && inviteLink.isNotEmpty) {
      for (final client in readyClients) {
        try {
          final joinRes = await client.sendRequest({
            "@type": "joinChatByInviteLink",
            "invite_link": inviteLink,
          });
          if (joinRes['@type'] != 'error') {
            await _archiveAndMute(client, shareChannelId);
          }
        } catch (_) {}
      }
      await _addTempJoinedChannel(shareChannelId);
    }

    try {
      await _executeImportLoop(state, db, receiverMasterKey, receiverChannelId);

      // Clean up state
      state['status'] = 'completed';
      await settingsRepo.setSetting('import_task_${taskId}_state', '');
      final activeTasksStr = await settingsRepo.getSetting('active_import_tasks') ?? '[]';
      final List<dynamic> activeTasks = jsonDecode(activeTasksStr);
      activeTasks.remove(taskId);
      await settingsRepo.setSetting('active_import_tasks', jsonEncode(activeTasks));

      // Leave channel
      for (final client in readyClients) {
        try {
          await client.sendRequest({
            "@type": "leaveChat",
            "chat_id": shareChannelId,
          });
        } catch (_) {}
      }
      await _removeTempJoinedChannel(shareChannelId);
    } catch (e) {
      // Keep state as interrupted to resume later
      state['status'] = 'interrupted';
      await _saveImportState(taskId, state);
      
      // Leave chat so we don't sit in it when not active
      for (final client in readyClients) {
        try {
          await client.sendRequest({
            "@type": "leaveChat",
            "chat_id": shareChannelId,
          });
        } catch (_) {}
      }
      await _removeTempJoinedChannel(shareChannelId);
      rethrow;
    }
  }

  Future<void> _executeImportLoop(
    Map<String, dynamic> state,
    AeroDriveDatabase db,
    List<int> receiverMasterKey,
    int receiverChannelId,
  ) async {
    final taskId = state['taskId'] as String;
    final foldersToCreate = state['foldersToCreate'] as List;
    final filesToCopy = state['filesToCopy'] as Map<String, dynamic>;

    // 1. Create folders in the DB (insertOrIgnore)
    for (final folderObj in foldersToCreate) {
      final fMap = folderObj as Map<String, dynamic>;
      await db.into(db.folders).insert(
        FoldersCompanion.insert(
          id: fMap['id'] as String,
          name: fMap['name'] as String,
          parentId: drift.Value(fMap['parentId'] as String?),
          createdAt: drift.Value(DateTime.now()),
        ),
        mode: drift.InsertMode.insertOrIgnore,
      );
    }

    // 2. Copy files one by one with throttled processing
    for (final entry in filesToCopy.entries) {
      final fileId = entry.key;
      final fileData = entry.value as Map<String, dynamic>;

      if (fileData['status'] == 'completed') continue;

      await _copyAndReEncryptFileResumable(
        taskId,
        fileId,
        state,
        db,
        receiverMasterKey,
        receiverChannelId,
      );

      fileData['status'] = 'completed';
      await _saveImportState(taskId, state);
    }
  }

  /// Direct Local Download Mode: downloads and decrypts shared files straight to [localDownloadDir]
  /// without re-encrypting or re-uploading to the recipient's Telegram cloud.
  Future<void> _executeLocalDownloadLoop(
    Map<String, dynamic> state,
    String localDownloadDir,
  ) async {
    final foldersToCreate = state['foldersToCreate'] as List;
    final filesToCopy = state['filesToCopy'] as Map<String, dynamic>;
    final rootDir = Directory(localDownloadDir);
    if (!await rootDir.exists()) {
      await rootDir.create(recursive: true);
    }

    // Build folderId -> local Directory path mapping
    final Map<String, String> folderPathMap = {};
    for (final folderObj in foldersToCreate) {
      final fMap = folderObj as Map<String, dynamic>;
      final id = fMap['id'] as String;
      final safeFolderName = (fMap['name'] as String).replaceAll(RegExp(r'[\\/:*?"<>|]'), '_');
      final parentId = fMap['parentId'] as String?;
      final parentPath = (parentId != null && folderPathMap.containsKey(parentId))
          ? folderPathMap[parentId]!
          : rootDir.path;
      final dirPath = '$parentPath${Platform.pathSeparator}$safeFolderName';
      await Directory(dirPath).create(recursive: true);
      folderPathMap[id] = dirPath;
    }

    final engine = EncryptionEngine();
    final readyClients = _ref.read(telegramManagerProvider)
        .where((c) => c.authState == TelegramAuthState.ready)
        .toList();
    if (readyClients.isEmpty) throw Exception("No active Telegram accounts logged in.");
    final primaryClient = readyClients.first;

    for (final entry in filesToCopy.entries) {
      final fileData = entry.value as Map<String, dynamic>;
      final rawName = fileData['name'] as String;
      final safeName = rawName.replaceAll(RegExp(r'[\\/:*?"<>|]'), '_');
      final folderId = fileData['folderId'] as String?;
      final targetDir = (folderId != null && folderPathMap.containsKey(folderId))
          ? folderPathMap[folderId]!
          : rootDir.path;

      // Avoid overwriting existing file by appending counter if needed
      var outputPath = '$targetDir${Platform.pathSeparator}$safeName';
      var outFile = File(outputPath);
      if (await outFile.exists()) {
        final dotIdx = safeName.lastIndexOf('.');
        final base = dotIdx > 0 ? safeName.substring(0, dotIdx) : safeName;
        final ext = dotIdx > 0 ? safeName.substring(dotIdx) : '';
        var counter = 1;
        while (await outFile.exists()) {
          outputPath = '$targetDir${Platform.pathSeparator}${base}_($counter)$ext';
          outFile = File(outputPath);
          counter++;
        }
      }

      final senderDekBytes = base64Decode(fileData['dek'] as String);
      final senderCtrIvBytes = fileData['ctr_iv'] != null ? base64Decode(fileData['ctr_iv'] as String) : null;
      final chunks = fileData['chunks'] as List;

      var globalByteOffset = 0;
      for (var i = 0; i < chunks.length; i++) {
        final chunkData = chunks[i] as Map<String, dynamic>;
        final chunkSize = chunkData['size'] as int? ?? 0;
        final senderChannelId = chunkData['channel_id'] as int;
        final senderMessageId = chunkData['message_id'] as int;

        File? senderChunkFile;
        Exception? lastErr;
        final preferredClient = readyClients[i % readyClients.length];
        final clientsToTry = [
          preferredClient,
          if (preferredClient != primaryClient) primaryClient,
        ];

        for (final client in clientsToTry) {
          try {
            senderChunkFile = await _downloadTelegramMessageDocumentWithClient(
              client,
              senderChannelId,
              senderMessageId,
              expectedSize: chunkSize,
              chunkIndex: i,
              totalChunks: chunks.length,
            );
            break;
          } catch (e) {
            lastErr = e is Exception ? e : Exception(e.toString());
          }
        }

        if (senderChunkFile == null) {
          throw lastErr ?? Exception("Failed to retrieve chunk message: Message not found");
        }

        try {
          await engine.decryptDiskToStream(
            encryptedChunkFile: senderChunkFile,
            outputFile: outFile,
            dekBytes: senderDekBytes,
            append: i > 0,
            ctrIv: senderCtrIvBytes,
            globalByteOffset: globalByteOffset,
          );
        } finally {
          try {
            if (await senderChunkFile.exists()) await senderChunkFile.delete();
          } catch (_) {}
        }

        globalByteOffset += chunkSize;
      }

      AppLogger.info('ShareService: Direct local download complete -> $outputPath');
    }
  }

  void _buildFlatImportList(
    Map<String, dynamic> node,
    String? currentParentId,
    List<Map<String, dynamic>> foldersToCreate,
    Map<String, Map<String, dynamic>> filesToCopy,
  ) {
    final folderId = node['id'] as String;
    final folderName = node['name'] as String;
    foldersToCreate.add({
      'id': folderId,
      'name': folderName,
      'parentId': currentParentId,
    });

    final files = node['files'] as List? ?? [];
    for (final f in files) {
      final fJson = Map<String, dynamic>.from(f as Map);
      final fileId = fJson['id'] as String;
      
      final chunks = (fJson['chunks'] as List? ?? []).map((c) {
        final cMap = Map<String, dynamic>.from(c as Map);
        return {
          'index': cMap['index'],
          'size': cMap['size'],
          'message_id': cMap['message_id'],
          'channel_id': cMap['channel_id'],
          'status': 'pending',
          'receiver_message_id': null,
          'receiver_channel_id': null,
          'receiver_size': null,
        };
      }).toList();

      filesToCopy[fileId] = {
        'id': fileId,
        'name': fJson['name'],
        'size': fJson['size'],
        'mime_type': fJson['mime_type'],
        'dek': fJson['dek'],
        'ctr_iv': fJson['ctr_iv'],
        'folderId': folderId,
        'chunks': chunks,
        'status': 'pending',
      };
    }

    final subs = node['subfolders'] as List? ?? [];
    for (final sub in subs) {
      _buildFlatImportList(
        Map<String, dynamic>.from(sub as Map),
        folderId,
        foldersToCreate,
        filesToCopy,
      );
    }
  }

  Future<void> _copyAndReEncryptFileResumable(
    String taskId,
    String fileId,
    Map<String, dynamic> state,
    AeroDriveDatabase db,
    List<int> receiverMasterKey,
    int receiverChannelId,
  ) async {
    final filesToCopy = state['filesToCopy'] as Map<String, dynamic>;
    final fileData = filesToCopy[fileId] as Map<String, dynamic>;
    final fileName = fileData['name'] as String;
    final fileSize = fileData['size'] as int?;
    final fileMimeType = fileData['mime_type'] as String?;
    final senderDekBytes = base64Decode(fileData['dek'] as String);
    final senderCtrIvBytes = fileData['ctr_iv'] != null ? base64Decode(fileData['ctr_iv'] as String) : null;
    final chunks = fileData['chunks'] as List;

    final random = Random.secure();
    final receiverDekBytes = List<int>.generate(32, (_) => random.nextInt(256));
    final isStreamable = fileMimeType != null && (fileMimeType.startsWith('video/') || fileMimeType.startsWith('audio/'));
    final List<int>? receiverCtrIvBytes = isStreamable ? List<int>.generate(16, (_) => random.nextInt(256)) : null;

    final tempDir = await getTemporaryDirectory();
    final engine = EncryptionEngine();

    final readyClients = _ref.read(telegramManagerProvider)
        .where((c) => c.authState == TelegramAuthState.ready)
        .toList();
    if (readyClients.isEmpty) throw Exception("No active Telegram accounts logged in.");

    var globalByteOffset = 0;

    for (var i = 0; i < chunks.length; i++) {
      final chunkData = chunks[i] as Map<String, dynamic>;
      final chunkSize = chunkData['size'] as int? ?? 0;

      if (chunkData['status'] == 'completed') {
        globalByteOffset += chunkSize;
        continue;
      }

      // Concurrency Throttling: chunk-by-chunk processing keeps local storage bounded.
      final client = readyClients[i % readyClients.length];
      final senderChannelId = chunkData['channel_id'] as int;
      final senderMessageId = chunkData['message_id'] as int;

      File? senderChunkFile;
      Exception? lastErr;
      final primaryClient = readyClients.first;
      final clientsToTry = [
        client,
        if (client != primaryClient) primaryClient,
      ];

      for (final downloadClient in clientsToTry) {
        try {
          senderChunkFile = await _downloadTelegramMessageDocumentWithClient(
            downloadClient,
            senderChannelId,
            senderMessageId,
            expectedSize: chunkSize,
            chunkIndex: i,
            totalChunks: chunks.length,
          );
          if (senderChunkFile != null) break;
        } catch (e) {
          lastErr = e is Exception ? e : Exception(e.toString());
        }
      }

      if (senderChunkFile == null) {
        throw lastErr ?? Exception("Failed to retrieve chunk message: Message not found");
      }

      final File tempPlaintextChunkFile = File('${tempDir.path}/temp_plaintext_${fileId}_$i.tmp');
      final File receiverChunkFile = File('${tempDir.path}/temp_encrypted_${fileId}_$i.tmp');

      try {
        await engine.decryptDiskToStream(
          encryptedChunkFile: senderChunkFile,
          outputFile: tempPlaintextChunkFile,
          dekBytes: senderDekBytes,
          append: false,
          ctrIv: senderCtrIvBytes,
          globalByteOffset: globalByteOffset,
        );

        final encryptedPaths = await engine.encryptStreamToDisk(
          sourceFile: tempPlaintextChunkFile,
          outputDirectory: tempDir.path,
          dekBytes: receiverDekBytes,
          ctrIv: receiverCtrIvBytes,
        );

        if (encryptedPaths.isEmpty) {
          throw Exception("Failed to encrypt chunk.");
        }
        
        final File outputEncFile = File(encryptedPaths.first);
        if (outputEncFile.path != receiverChunkFile.path) {
          if (await receiverChunkFile.exists()) await receiverChunkFile.delete();
          await outputEncFile.rename(receiverChunkFile.path);
        }
      } on FileSystemException catch (e) {
        if (e.message.contains('No space left') || e.osError?.errorCode == 28 || e.osError?.errorCode == 112) {
          throw Exception("Import failed: Insufficient storage space on your device.");
        }
        rethrow;
      }

      // Encrypt and encode chunk caption manifest
      final cipher = AesGcm.with256bits();
      final secretKey = await cipher.newSecretKeyFromBytes(receiverMasterKey);
      final nonce = cipher.newNonce();
      final secretBox = await cipher.encrypt(
        receiverDekBytes,
        secretKey: secretKey,
        nonce: nonce,
      );
      final wrappedDekBase64 = '${base64Encode(secretBox.nonce)}|${base64Encode(secretBox.mac.bytes)}|${base64Encode(secretBox.cipherText)}';

      final chunkCaption = await ManifestEncoder.encodeFileManifest(
        fileId: fileId,
        fileName: fileName,
        parentFolderId: fileData['folderId'],
        masterKey: secretKey,
        hash: '',
        size: fileSize ?? 0,
        mime: fileMimeType ?? 'application/octet-stream',
        wrappedDekBase64: wrappedDekBase64,
        ctrIvBase64: receiverCtrIvBytes != null ? base64Encode(receiverCtrIvBytes) : null,
        chunkIndex: i,
        totalChunks: chunks.length,
        isChunked: chunks.length > 1 ? 1 : 0,
      );

      final response = await client.uploadDocument(
        receiverChannelId,
        receiverChunkFile.path,
        caption: chunkCaption,
      );

      if (response['@type'] == 'error') {
        throw Exception('Failed to upload chunk to storage: ${response['message']}');
      }

      final int messageId = response['id'];
      final int actualChunkSize = await receiverChunkFile.length();

      // Clean up temp files immediately
      try {
        if (await senderChunkFile.exists()) await senderChunkFile.delete();
        if (await tempPlaintextChunkFile.exists()) await tempPlaintextChunkFile.delete();
        if (await receiverChunkFile.exists()) await receiverChunkFile.delete();
      } catch (_) {}

      // Update state
      chunkData['status'] = 'completed';
      chunkData['receiver_message_id'] = messageId;
      chunkData['receiver_channel_id'] = receiverChannelId;
      chunkData['receiver_size'] = actualChunkSize;

      state['bytesTransferred'] = (state['bytesTransferred'] as int) + chunkSize;
      await _saveImportState(taskId, state);

      globalByteOffset += chunkSize;
    }

    // Now, write to database (File & all its Chunks) under a single SQLite transaction
    final cipher = AesGcm.with256bits();
    final secretKey = await cipher.newSecretKeyFromBytes(receiverMasterKey);
    final nonce = cipher.newNonce();
    final secretBox = await cipher.encrypt(
      receiverDekBytes,
      secretKey: secretKey,
      nonce: nonce,
    );
    var wrappedDekString = '${base64Encode(secretBox.nonce)}|${base64Encode(secretBox.mac.bytes)}|${base64Encode(secretBox.cipherText)}';
    if (receiverCtrIvBytes != null) {
      wrappedDekString = '$wrappedDekString|${base64Encode(receiverCtrIvBytes)}';
    }

    await db.transaction(() async {
      await db.into(db.files).insert(
        FilesCompanion.insert(
          id: fileId,
          name: fileName,
          folderId: drift.Value(fileData['folderId']),
          size: drift.Value(fileSize),
          mimeType: drift.Value(fileMimeType),
          sha256Hash: drift.Value(wrappedDekString),
          isEncrypted: const drift.Value(true),
          isChunked: drift.Value(chunks.length > 1),
          totalChunks: drift.Value(chunks.length),
          createdAt: drift.Value(DateTime.now()),
          updatedAt: drift.Value(DateTime.now()),
        ),
        mode: drift.InsertMode.insertOrIgnore,
      );

      for (final chunkInfo in chunks) {
        await db.into(db.chunks).insert(
          ChunksCompanion.insert(
            id: const Uuid().v4(),
            fileId: drift.Value(fileId),
            chunkIndex: drift.Value(chunkInfo['index'] as int),
            channelId: drift.Value(chunkInfo['receiver_channel_id'] as int),
            messageId: drift.Value(chunkInfo['receiver_message_id'] as int),
            size: drift.Value(chunkInfo['receiver_size'] as int?),
          ),
          mode: drift.InsertMode.insertOrIgnore,
        );
      }
    });
  }

  Future<File> _downloadTelegramMessageDocumentWithClient(
    TelegramService client,
    int channelId,
    int messageId, {
    int? expectedSize,
    int? chunkIndex,
    int? totalChunks,
  }) async {
    Map<String, dynamic>? message;
    try {
      message = await client.sendRequest({
        "@type": "getMessage",
        "chat_id": channelId,
        "message_id": messageId,
      });
      if (message['@type'] == 'error') message = null;
    } catch (_) {}

    if (message == null) {
      try {
        await client.openChat(channelId);
        final res = await client.getMessages(channelId, [messageId]);
        final messages = res['messages'] as List<dynamic>?;
        if (messages != null && messages.isNotEmpty && messages.first != null && messages.first['@type'] != 'error') {
          message = messages.first as Map<String, dynamic>;
        }
      } catch (e) {
        AppLogger.warning('ShareService: openChat/getMessages failed for chunk: $e');
      }
    }

    if (message == null || message['@type'] == 'error') {
      try {
        final historyRes = await client.sendRequest({
          "@type": "getChatHistory",
          "chat_id": channelId,
          "from_message_id": messageId,
          "offset": -5,
          "limit": 10,
          "only_local": false,
        });
        final msgs = historyRes['messages'] as List<dynamic>?;
        if (msgs != null && msgs.isNotEmpty) {
          message = msgs.firstWhere(
            (m) => m != null && m['id'] == messageId,
            orElse: () => null,
          ) as Map<String, dynamic>?;
        }
      } catch (e) {
        AppLogger.warning('ShareService: getChatHistory failed for chunk: $e');
      }
    }

    // Full channel scan fallback if messageId was temporary or not found by ID
    if (message == null || message['@type'] == 'error') {
      try {
        final historyRes = await client.sendRequest({
          "@type": "getChatHistory",
          "chat_id": channelId,
          "from_message_id": 0,
          "offset": 0,
          "limit": 100,
          "only_local": false,
        });
        final msgs = historyRes['messages'] as List<dynamic>?;
        if (msgs != null && msgs.isNotEmpty) {
          // 1. Direct ID match first
          message = msgs.firstWhere(
            (m) => m != null && m['id'] == messageId,
            orElse: () => null,
          ) as Map<String, dynamic>?;

          // 2. Match document by size
          if (message == null) {
            final docMsgs = msgs.where((m) => m != null && m['content']?['@type'] == 'messageDocument').toList();
            if (expectedSize != null && expectedSize > 0) {
              final sizeMatches = docMsgs.where((m) {
                final doc = m['content']?['document']?['document'];
                final size = doc?['size'] as int?;
                return size == expectedSize;
              }).toList();

              if (sizeMatches.length == 1) {
                message = sizeMatches.first as Map<String, dynamic>;
                AppLogger.info('ShareService: Recovered chunk message by exact size match ($expectedSize bytes, ID: ${message['id']})');
              } else if (sizeMatches.isNotEmpty && chunkIndex != null) {
                final ordered = sizeMatches.reversed.toList();
                if (chunkIndex < ordered.length) {
                  message = ordered[chunkIndex] as Map<String, dynamic>;
                  AppLogger.info('ShareService: Recovered chunk message by size + index ($chunkIndex, ID: ${message['id']})');
                }
              }
            }

            // 3. Match by chronological document index
            if (message == null && docMsgs.isNotEmpty) {
              if (chunkIndex != null && totalChunks != null && docMsgs.length >= totalChunks) {
                final orderedDocs = docMsgs.reversed.toList();
                if (chunkIndex < orderedDocs.length) {
                  message = orderedDocs[chunkIndex] as Map<String, dynamic>;
                  AppLogger.info('ShareService: Recovered chunk message by sequential index ($chunkIndex/${orderedDocs.length}, ID: ${message['id']})');
                }
              } else if (docMsgs.length == 1) {
                message = docMsgs.first as Map<String, dynamic>;
                AppLogger.info('ShareService: Recovered single chunk message in channel (ID: ${message['id']})');
              }
            }
          }
        }
      } catch (e) {
        AppLogger.warning('ShareService: Full channel history scan failed: $e');
      }
    }

    if (message == null || message['@type'] == 'error') {
      throw Exception("Failed to retrieve chunk message: ${message?['message'] ?? 'Message not found'}");
    }

    final content = message['content'];
    if (content == null || content['@type'] != 'messageDocument') {
      throw Exception("Invalid message format: expected messageDocument.");
    }

    final doc = content['document'];
    if (doc == null || doc['document'] == null) {
      throw Exception("Document object not found in chunk message.");
    }

    final fileId = doc['document']['id'] as int;
    await client.downloadFile(fileId);

    String? localPath;
    for (var attempt = 0; attempt < 240; attempt++) {
      final fileInfo = await client.sendRequest({'@type': 'getFile', 'file_id': fileId});
      final local = fileInfo['local'] as Map<String, dynamic>?;
      if (local != null && local['is_downloading_completed'] == true && local['path'] != null && (local['path'] as String).isNotEmpty) {
        localPath = local['path'] as String;
        break;
      }
      await Future.delayed(const Duration(milliseconds: 250));
    }

    if (localPath == null) {
      throw Exception("Failed to download chunk file from Telegram.");
    }

    return File(localPath);
  }

  Future<void> revokeShare(String shareId) async {
    final telegram = _ref.read(telegramServiceProvider.notifier);
    final registry = await getShareRegistry();

    final entryIndex = registry.indexWhere((e) => e.id == shareId);
    if (entryIndex == -1) {
      throw Exception('Share entry not found in Registry.');
    }

    final entry = registry[entryIndex];

    try {
      // Delete chunk messages and manifest message from Public Share Channel
      if (entry.messageIds.isNotEmpty) {
        await telegram.sendRequest({
          "@type": "deleteMessages",
          "chat_id": entry.channelId,
          "message_ids": entry.messageIds,
          "revoke": true,
        });
      }
    } catch (e) {
      AppLogger.warning('ShareService: Failed to delete messages on Telegram during revocation: $e');
    }

    // Remove the tiny pointer from the Config Channel Registry
    registry.removeAt(entryIndex);
    await _updateShareRegistry(registry);
  }

  /// Automatically revokes shares or removes deleted files/subfolders from active
  /// shared folder manifests in the Public Share Channel when source items are deleted.
  Future<void> handleSourceItemsDeleted({
    List<String> fileIds = const [],
    List<String> folderIds = const [],
  }) async {
    if (fileIds.isEmpty && folderIds.isEmpty) return;
    final deletedFileSet = fileIds.toSet();
    final deletedFolderSet = folderIds.toSet();

    try {
      final registry = await getShareRegistry();
      if (registry.isEmpty) return;

      final telegram = _ref.read(telegramServiceProvider.notifier);
      if (telegram.authState != TelegramAuthState.ready) return;

      var registryChanged = false;
      final List<String> toRevokeIds = [];

      for (final entry in registry) {
        if (entry.revoked || entry.sourceId == null) continue;

        // If the root shared file or folder itself was deleted -> revoke entire share
        if ((!entry.isFolder && deletedFileSet.contains(entry.sourceId)) ||
            (entry.isFolder && deletedFolderSet.contains(entry.sourceId))) {
          toRevokeIds.add(entry.id);
          continue;
        }

        // If a shared folder has a stored manifestKey, prune deleted child items from its manifest
        if (entry.isFolder && entry.manifestKeyBase64 != null) {
          try {
            final keyBytes = base64Url.decode(entry.manifestKeyBase64!);
            final manifest = await _fetchAndDecryptShareManifest(telegram, entry.channelId, entry.manifestMessageId, keyBytes);
            if (manifest == null || manifest['folder'] == null) continue;

            final List<int> removedChunkMsgIds = [];
            final changed = _pruneManifestTree(
              manifest['folder'] as Map<String, dynamic>,
              deletedFileSet,
              deletedFolderSet,
              removedChunkMsgIds,
            );

            if (changed) {
              if (removedChunkMsgIds.isNotEmpty) {
                for (var i = 0; i < removedChunkMsgIds.length; i += 100) {
                  final batch = removedChunkMsgIds.sublist(
                    i,
                    i + 100 > removedChunkMsgIds.length ? removedChunkMsgIds.length : i + 100,
                  );
                  try {
                    await telegram.sendRequest({
                      "@type": "deleteMessages",
                      "chat_id": entry.channelId,
                      "message_ids": batch,
                      "revoke": true,
                    });
                  } catch (_) {}
                }
                entry.messageIds.removeWhere((id) => removedChunkMsgIds.contains(id));
              }

              await _updateEncryptedShareManifest(
                telegram,
                entry.channelId,
                entry.manifestMessageId,
                manifest,
                keyBytes,
              );
              registryChanged = true;
              AppLogger.info('ShareService: Pruned deleted items from shared folder "${entry.name}"');
            }
          } catch (e) {
            AppLogger.warning('ShareService: Failed to prune shared folder ${entry.id}: $e');
          }
        }
      }

      for (final shareId in toRevokeIds) {
        try {
          await revokeShare(shareId);
          AppLogger.info('ShareService: Auto-revoked share $shareId because source item was deleted');
        } catch (e) {
          AppLogger.warning('ShareService: Failed to auto-revoke share $shareId: $e');
        }
      }

      if (registryChanged && toRevokeIds.isEmpty) {
        await _updateShareRegistry(registry);
      }
    } catch (e) {
      AppLogger.warning('ShareService: handleSourceItemsDeleted error: $e');
    }
  }

  /// Automatically copy-forwards a newly uploaded file into any active shared folder
  /// that contains it (or an ancestor folder), updating the shared manifest in-place
  /// with the same encryption key so existing share links receive the new file.
  Future<void> syncNewFileToActiveFolderShares(String fileId) async {
    try {
      final db = _ref.read(databaseProvider);
      final file = await (db.select(db.files)..where((f) => f.id.equals(fileId))).getSingleOrNull();
      if (file == null || file.folderId == null || file.deletedAt != null) return;

      final registry = await getShareRegistry();
      final activeFolderShares = registry.where((e) => !e.revoked && e.isFolder && e.sourceId != null && e.manifestKeyBase64 != null).toList();
      if (activeFolderShares.isEmpty) return;

      // Walk ancestor folder chain from file.folderId up to root
      final List<FolderData> ancestorChain = [];
      String? currentId = file.folderId;
      final Set<String> visited = {};
      while (currentId != null && visited.add(currentId)) {
        final folder = await (db.select(db.folders)..where((f) => f.id.equals(currentId!))).getSingleOrNull();
        if (folder == null) break;
        ancestorChain.add(folder);
        currentId = folder.parentId;
      }

      final ancestorIds = ancestorChain.map((f) => f.id).toSet();
      final matchingShares = activeFolderShares.where((e) => ancestorIds.contains(e.sourceId)).toList();
      if (matchingShares.isEmpty) return;

      final chunks = await (db.select(db.chunks)
        ..where((c) => c.fileId.equals(file.id))
        ..orderBy([(c) => drift.OrderingTerm.asc(c.chunkIndex)])
      ).get();
      if (chunks.isEmpty) return;

      final telegram = _ref.read(telegramServiceProvider.notifier);
      if (telegram.authState != TelegramAuthState.ready) return;

      final keyAndIv = await _decryptFileDekAndIv(file);
      final dekBytes = keyAndIv[0];
      final ctrIvBytes = keyAndIv[1];

      var registryChanged = false;

      for (final entry in matchingShares) {
        try {
          final keyBytes = base64Url.decode(entry.manifestKeyBase64!);
          final manifest = await _fetchAndDecryptShareManifest(telegram, entry.channelId, entry.manifestMessageId, keyBytes);
          if (manifest == null || manifest['folder'] == null) continue;

          // Forward chunks to the share channel in batches of 100
          final Map<int, int> forwardedMapping = {};
          final Map<int, List<ChunkData>> channelChunkGroups = {};
          for (final c in chunks) {
            if (c.channelId != null && c.messageId != null) {
              channelChunkGroups.putIfAbsent(c.channelId!, () => []).add(c);
            }
          }

          final List<int> newForwardedIds = [];
          for (final grp in channelChunkGroups.entries) {
            final sourceChatId = grp.key;
            final chanChunks = grp.value;
            for (var i = 0; i < chanChunks.length; i += 100) {
              final batchChunks = chanChunks.sublist(i, i + 100 > chanChunks.length ? chanChunks.length : i + 100);
              final batchMsgIds = batchChunks.map((c) => c.messageId!).toList();
              List<int> batchNewIds = [];
              try {
                final fwd = await telegram.sendRequest({
                  "@type": "forwardMessages",
                  "chat_id": entry.channelId,
                  "from_chat_id": sourceChatId,
                  "message_ids": batchMsgIds,
                  "send_copy": true,
                });
                if (fwd['@type'] == 'error') {
                  batchNewIds = await _resendChunksDirect(telegram, sourceChatId, batchMsgIds, entry.channelId, batchChunks);
                } else {
                  batchNewIds = await _waitForMessagesSend(telegram, fwd['messages'] ?? []);
                }
              } catch (_) {
                batchNewIds = await _resendChunksDirect(telegram, sourceChatId, batchMsgIds, entry.channelId, batchChunks);
              }

              for (var j = 0; j < batchChunks.length && j < batchNewIds.length; j++) {
                forwardedMapping[batchChunks[j].chunkIndex ?? (i + j)] = batchNewIds[j];
                newForwardedIds.add(batchNewIds[j]);
              }
            }
          }

          final fileJson = {
            'id': file.id,
            'name': file.name,
            'size': file.size,
            'mime_type': file.mimeType,
            'dek': base64Encode(dekBytes!),
            'ctr_iv': ctrIvBytes != null ? base64Encode(ctrIvBytes) : null,
            'chunks': List.generate(chunks.length, (idx) => {
              'index': chunks[idx].chunkIndex,
              'size': chunks[idx].size,
              'message_id': forwardedMapping[chunks[idx].chunkIndex ?? idx],
              'channel_id': entry.channelId,
            }),
          };

          // Build relative path from entry.sourceId down to file.folderId
          final rootIdx = ancestorChain.indexWhere((f) => f.id == entry.sourceId);
          final relativeFolders = ancestorChain.sublist(0, rootIdx).reversed.toList();
          _insertFileIntoManifestTree(manifest['folder'] as Map<String, dynamic>, relativeFolders, fileJson);

          await _updateEncryptedShareManifest(
            telegram,
            entry.channelId,
            entry.manifestMessageId,
            manifest,
            keyBytes,
          );

          entry.messageIds.addAll(newForwardedIds);
          registryChanged = true;
          AppLogger.info('ShareService: Auto-synced new file "${file.name}" into shared folder "${entry.name}"');
        } catch (e) {
          AppLogger.warning('ShareService: Failed to sync new file ${file.id} to share ${entry.id}: $e');
        }
      }

      if (registryChanged) {
        await _updateShareRegistry(registry);
      }
    } catch (e) {
      AppLogger.warning('ShareService: syncNewFileToActiveFolderShares error: $e');
    }
  }

  Future<Map<String, dynamic>?> _fetchAndDecryptShareManifest(
    TelegramService telegram,
    int channelId,
    int manifestMessageId,
    List<int> keyBytes,
  ) async {
    await telegram.openChat(channelId);
    Map<String, dynamic>? msg;
    try {
      final res = await telegram.getMessages(channelId, [manifestMessageId]);
      final list = res['messages'] as List<dynamic>?;
      if (list != null && list.isNotEmpty && list.first != null && list.first['@type'] != 'error') {
        msg = list.first as Map<String, dynamic>;
      }
    } catch (_) {}

    if (msg == null) {
      try {
        final history = await telegram.sendRequest({
          "@type": "getChatHistory",
          "chat_id": channelId,
          "from_message_id": manifestMessageId,
          "offset": -2,
          "limit": 5,
          "only_local": false,
        });
        final msgs = history['messages'] as List<dynamic>?;
        msg = msgs?.firstWhere((m) => m != null && m['id'] == manifestMessageId, orElse: () => null) as Map<String, dynamic>?;
      } catch (_) {}
    }

    final text = msg?['content']?['text']?['text'] as String?;
    if (text == null || !text.contains('SHARE_MANIFEST_v1')) return null;
    final cipher = text.split('\n').lastWhere((l) => l.trim().isNotEmpty).trim();
    final jsonStr = await _decryptData(cipher, keyBytes);
    return jsonDecode(jsonStr) as Map<String, dynamic>;
  }

  Future<void> _updateEncryptedShareManifest(
    TelegramService telegram,
    int channelId,
    int manifestMessageId,
    Map<String, dynamic> manifest,
    List<int> keyBytes,
  ) async {
    final encryptedBase64 = await _encryptData(jsonEncode(manifest), keyBytes);
    final fullText = '⚠️ AeroDrive Share Manifest [SHARE_MANIFEST_v1] ⚠️\n'
        'DO NOT DELETE OR EDIT THIS MESSAGE\n\n'
        '$encryptedBase64';
    await telegram.sendRequest({
      "@type": "editMessageText",
      "chat_id": channelId,
      "message_id": manifestMessageId,
      "input_message_content": {
        "@type": "inputMessageText",
        "text": {
          "@type": "formattedText",
          "text": fullText,
          "entities": [],
        },
        "disable_web_page_preview": true,
        "clear_draft": true,
      },
    });
  }

  bool _pruneManifestTree(
    Map<String, dynamic> node,
    Set<String> deletedFileIds,
    Set<String> deletedFolderIds,
    List<int> removedChunkMsgIds,
  ) {
    var changed = false;

    void collectNodeChunkIds(Map<String, dynamic> n) {
      for (final f in (n['files'] as List? ?? [])) {
        for (final c in (f['chunks'] as List? ?? [])) {
          final mid = c['message_id'] as int?;
          if (mid != null) removedChunkMsgIds.add(mid);
        }
      }
      for (final s in (n['subfolders'] as List? ?? [])) {
        collectNodeChunkIds(s as Map<String, dynamic>);
      }
    }

    final files = (node['files'] as List?)?.cast<Map<String, dynamic>>() ?? [];
    final keptFiles = <Map<String, dynamic>>[];
    for (final f in files) {
      if (deletedFileIds.contains(f['id'])) {
        changed = true;
        for (final c in (f['chunks'] as List? ?? [])) {
          final mid = c['message_id'] as int?;
          if (mid != null) removedChunkMsgIds.add(mid);
        }
      } else {
        keptFiles.add(f);
      }
    }
    node['files'] = keptFiles;

    final subs = (node['subfolders'] as List?)?.cast<Map<String, dynamic>>() ?? [];
    final keptSubs = <Map<String, dynamic>>[];
    for (final sub in subs) {
      if (deletedFolderIds.contains(sub['id'])) {
        changed = true;
        collectNodeChunkIds(sub);
      } else {
        if (_pruneManifestTree(sub, deletedFileIds, deletedFolderSetOrEmpty(deletedFolderIds), removedChunkMsgIds)) {
          changed = true;
        }
        keptSubs.add(sub);
      }
    }
    node['subfolders'] = keptSubs;
    return changed;
  }

  Set<String> deletedFolderSetOrEmpty(Set<String> s) => s;

  void _insertFileIntoManifestTree(
    Map<String, dynamic> rootNode,
    List<FolderData> relativePath,
    Map<String, dynamic> fileJson,
  ) {
    var current = rootNode;
    for (final folder in relativePath) {
      final subs = (current['subfolders'] as List?)?.cast<Map<String, dynamic>>() ?? [];
      current['subfolders'] = subs;
      var match = subs.where((s) => s['id'] == folder.id).firstOrNull;
      if (match == null) {
        match = {
          'id': folder.id,
          'name': folder.name,
          'files': <Map<String, dynamic>>[],
          'subfolders': <Map<String, dynamic>>[],
        };
        subs.add(match);
      }
      current = match;
    }

    final files = (current['files'] as List?)?.cast<Map<String, dynamic>>() ?? [];
    files.removeWhere((f) => f['id'] == fileJson['id']);
    files.add(fileJson);
    current['files'] = files;
  }

  /// Fallback when forwardMessages fails (e.g., 400 error from archived channels).
  /// Re-sends each chunk's content by getting the original message and sending it as a copy.
  Future<List<int>> _resendChunksDirect(
    TelegramService telegram,
    int sourceChatId,
    List<int> sourceMessageIds,
    int targetChatId,
    List<ChunkData> chunks,
  ) async {
    final List<int> newIds = [];
    for (var i = 0; i < sourceMessageIds.length && i < chunks.length; i++) {
      try {
        final msg = await telegram.sendRequest({
          "@type": "getMessage",
          "chat_id": sourceChatId,
          "message_id": sourceMessageIds[i],
        });
        if (msg['@type'] == 'error') {
          AppLogger.warning('Could not retrieve message ${sourceMessageIds[i]}: ${msg['message']}');
          continue;
        }
        // Forward as a copy via getMessage content — re-send the document
        final content = msg['content'];
        if (content == null || content['@type'] != 'messageDocument') continue;

        final document = content['document'];
        if (document == null) continue;

        final fileInfo = document['document'];
        final remoteFileId = fileInfo?['id'];

        if (remoteFileId == null) continue;

        final sent = await telegram.sendRemoteDocument(
          targetChatId,
          remoteFileId.toString(),
          caption: chunks[i].hash,
        );
        if (sent['@type'] != 'error' && sent['id'] != null) {
          final realId = await _waitForMessageSend(telegram, sent['id'] as int, sent);
          newIds.add(realId);
        }
        await Future.delayed(const Duration(milliseconds: 250)); // Rate limiting
      } catch (e) {
        AppLogger.warning('Failed to resend chunk ${sourceMessageIds[i]}: $e');
      }
    }
    if (newIds.isEmpty) {
      throw Exception('Failed to forward or resend any chunks to the share channel.');
    }
    return newIds;
  }

  Future<int> _waitForMessageSend(TelegramService telegram, int messageId, Map<String, dynamic> msgObj) async {
    if (msgObj['sending_state'] == null) return messageId;
    try {
      final confirmed = await telegram.tdlibEvents.firstWhere((e) {
        if (e['@type'] == 'updateMessageSendSucceeded') {
          final oldId = e['old_message_id'] as int?;
          final m = e['message'] as Map<String, dynamic>?;
          return oldId == messageId || m?['id'] == messageId;
        }
        return false;
      }).timeout(const Duration(seconds: 8));
      return confirmed['message']?['id'] as int? ?? messageId;
    } catch (e) {
      AppLogger.warning('ShareService: Timeout waiting for message send confirmation for $messageId: $e');
      return messageId;
    }
  }

  Future<List<int>> _waitForMessagesSend(TelegramService telegram, List<dynamic> messagesList) async {
    final resultIds = <int>[];
    final pendingOldIds = <int>{};
    final oldToNew = <int, int>{};

    for (final m in messagesList) {
      final id = m['id'] as int;
      if (m['sending_state'] != null) {
        pendingOldIds.add(id);
      } else {
        oldToNew[id] = id;
      }
    }

    if (pendingOldIds.isNotEmpty) {
      final completer = Completer<void>();
      late final StreamSubscription sub;
      Timer? timer;

      timer = Timer(const Duration(seconds: 30), () {
        if (!completer.isCompleted) completer.complete();
      });

      sub = telegram.tdlibEvents.listen((e) {
        if (e['@type'] == 'updateMessageSendSucceeded') {
          final oldId = e['old_message_id'] as int?;
          final newId = e['message']?['id'] as int?;
          if (oldId != null && newId != null && pendingOldIds.contains(oldId)) {
            oldToNew[oldId] = newId;
            pendingOldIds.remove(oldId);
            if (pendingOldIds.isEmpty && !completer.isCompleted) {
              completer.complete();
            }
          }
        }
      });

      try {
        await completer.future;
      } finally {
        timer.cancel();
        await sub.cancel();
      }
    }

    for (final m in messagesList) {
      final id = m['id'] as int;
      resultIds.add(oldToNew[id] ?? id);
    }
    return resultIds;
  }
}

final shareServiceProvider = Provider<ShareService>(ShareService.new);

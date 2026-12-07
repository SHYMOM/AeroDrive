import 'dart:async';
import 'dart:io';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path_provider/path_provider.dart';

import '../../core/providers.dart';
import '../../core/theme/app_colors.dart';
import '../drive/providers/drive_providers.dart';
import '../drive/widgets/folder_picker_dialog.dart';
import 'share_service.dart';

enum _ImportStep {
  input,
  passwordPrompt,
  fetchingMetadata,
  confirm,
  importing,
  error,
}

class ImportLinkDialog extends ConsumerStatefulWidget {
  const ImportLinkDialog({super.key, this.initialUrl});
  final String? initialUrl;

  @override
  ConsumerState<ImportLinkDialog> createState() => _ImportLinkDialogState();
}

class _ImportLinkDialogState extends ConsumerState<ImportLinkDialog> {
  final _urlController = TextEditingController();
  final _passwordController = TextEditingController();

  _ImportStep _currentStep = _ImportStep.input;
  bool _downloadToLocalOnly = false;
  String? _localDownloadDir;
  String? _targetFolderId;
  String _targetFolderName = 'My Drive';
  String? _errorMessage;

  int _totalSize = 0;
  double _speedBytesPerSec = 0.0;
  Completer<bool>? _confirmCompleter;
  bool _isCancelled = false;

  @override
  void initState() {
    super.initState();
    if (widget.initialUrl != null && widget.initialUrl!.isNotEmpty) {
      _urlController.text = widget.initialUrl!;
    }
    _initDefaultDownloadsDir();
  }

  Future<void> _initDefaultDownloadsDir() async {
    try {
      final dir = await getDownloadsDirectory();
      if (dir != null && mounted) {
        setState(() {
          _localDownloadDir = dir.path;
        });
      }
    } catch (_) {}
  }

  @override
  void dispose() {
    _urlController.dispose();
    _passwordController.dispose();
    if (_confirmCompleter != null && !_confirmCompleter!.isCompleted) {
      _confirmCompleter!.complete(false);
    }
    super.dispose();
  }

  Future<void> _resolveFolderName(String folderId) async {
    final db = ref.read(databaseProvider);
    final folder = await (db.select(db.folders)..where((f) => f.id.equals(folderId))).getSingleOrNull();
    if (folder != null && mounted) {
      setState(() {
        _targetFolderName = folder.name;
      });
    }
  }

  Future<void> _startImportFlow() async {
    final url = _urlController.text.trim();
    if (url.isEmpty) return;

    final uri = Uri.tryParse(url);
    if (uri == null || (!url.startsWith('aerodrive://share') && uri.scheme != 'aerodrive')) {
      setState(() {
        _errorMessage = 'Invalid link format. Please provide a valid aerodrive://share link.';
        _currentStep = _ImportStep.error;
      });
      return;
    }

    final hasPassword = uri.queryParameters['hasPassword'] == '1';
    if (hasPassword && _passwordController.text.trim().isEmpty) {
      setState(() {
        _currentStep = _ImportStep.passwordPrompt;
      });
      return;
    }

    await _executeImport(url);
  }

  Future<void> _executeImport(String url) async {
    setState(() {
      _currentStep = _ImportStep.fetchingMetadata;
      _errorMessage = null;
      _isCancelled = false;
    });

    final password = _passwordController.text.trim().isNotEmpty ? _passwordController.text.trim() : null;
    final localDir = _downloadToLocalOnly ? _localDownloadDir : null;

    if (_downloadToLocalOnly && (localDir == null || localDir.isEmpty)) {
      setState(() {
        _errorMessage = 'Please select a local folder to save the downloaded file(s).';
        _currentStep = _ImportStep.error;
      });
      return;
    }

    try {
      await ref.read(shareServiceProvider).importShareLink(
        url,
        password: password,
        targetFolderId: _targetFolderId,
        localDownloadDir: localDir,
        onConfirm: (totalSize, speedBytesPerSec) async {
          if (_isCancelled || !mounted) return false;

          _confirmCompleter = Completer<bool>();
          setState(() {
            _totalSize = totalSize;
            _speedBytesPerSec = speedBytesPerSec;
            _currentStep = _ImportStep.confirm;
          });

          final confirmed = await _confirmCompleter!.future;
          if (confirmed && mounted) {
            setState(() {
              _currentStep = _ImportStep.importing;
            });
          }
          return confirmed;
        },
      );

      if (mounted) {
        Navigator.of(context).pop();
        if (!_downloadToLocalOnly) {
          ref.invalidate(folderContentsProvider);
        }
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              _downloadToLocalOnly
                  ? 'Downloaded directly to $localDir'
                  : 'Successfully imported shared items to your drive.',
            ),
            backgroundColor: Colors.green,
          ),
        );
      }
    } catch (e) {
      if (mounted && !_isCancelled) {
        setState(() {
          _errorMessage = e.toString().replaceFirst('Exception: ', '');
          _currentStep = _ImportStep.error;
        });
      }
    }
  }

  void _onProceedConfirmed() {
    if (_confirmCompleter != null && !_confirmCompleter!.isCompleted) {
      _confirmCompleter!.complete(true);
    }
  }

  void _onCancelImport() {
    _isCancelled = true;
    if (_confirmCompleter != null && !_confirmCompleter!.isCompleted) {
      _confirmCompleter!.complete(false);
    }
    Navigator.of(context).pop();
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      backgroundColor: AppColors.surface,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
      title: _buildTitle(),
      content: _buildContent(),
      actions: _buildActions(),
    );
  }

  Widget _buildTitle() {
    switch (_currentStep) {
      case _ImportStep.input:
        return Text('Import Shared Link', style: TextStyle(color: Theme.of(context).colorScheme.onSurface, fontWeight: FontWeight.bold));
      case _ImportStep.passwordPrompt:
        return Row(
          children: [
            const Icon(Icons.lock_outline, color: Colors.amberAccent, size: 22),
            const SizedBox(width: 8),
            Text('Password Protected', style: TextStyle(color: Theme.of(context).colorScheme.onSurface, fontWeight: FontWeight.bold)),
          ],
        );
      case _ImportStep.fetchingMetadata:
        return Text('Fetching Metadata', style: TextStyle(color: Theme.of(context).colorScheme.onSurface, fontWeight: FontWeight.bold));
      case _ImportStep.confirm:
        return Text('Confirm Import', style: TextStyle(color: Theme.of(context).colorScheme.onSurface, fontWeight: FontWeight.bold));
      case _ImportStep.importing:
        return Text('Importing Data', style: TextStyle(color: Theme.of(context).colorScheme.onSurface, fontWeight: FontWeight.bold));
      case _ImportStep.error:
        return const Row(
          children: [
            Icon(Icons.error_outline, color: Colors.redAccent, size: 22),
            SizedBox(width: 8),
            Text('Import Failed', style: TextStyle(color: Colors.redAccent, fontWeight: FontWeight.bold)),
          ],
        );
    }
  }

  Widget _buildContent() {
    final colorScheme = Theme.of(context).colorScheme;
    switch (_currentStep) {
      case _ImportStep.input:
        return Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            TextField(
              controller: _urlController,
              style: TextStyle(color: AppColors.onSurface, fontSize: 13.5),
              decoration: InputDecoration(
                hintText: 'aerodrive://share?...',
                hintStyle: TextStyle(color: AppColors.onSurfaceVariant.withValues(alpha: 0.6)),
                filled: true,
                fillColor: AppColors.background,
                contentPadding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
                border: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(12),
                  borderSide: BorderSide(color: AppColors.outline.withValues(alpha: 0.6)),
                ),
                enabledBorder: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(12),
                  borderSide: BorderSide(color: AppColors.outline.withValues(alpha: 0.6)),
                ),
                focusedBorder: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(12),
                  borderSide: BorderSide(color: AppColors.primary, width: 1.5),
                ),
              ),
            ),
            const SizedBox(height: 14),
            SegmentedButton<bool>(
              segments: const [
                ButtonSegment<bool>(
                  value: false,
                  icon: Icon(Icons.cloud_done_outlined, size: 16),
                  label: Text('Cloud Drive', style: TextStyle(fontSize: 12)),
                ),
                ButtonSegment<bool>(
                  value: true,
                  icon: Icon(Icons.download_for_offline_outlined, size: 16),
                  label: Text('Local Disk Only', style: TextStyle(fontSize: 12)),
                ),
              ],
              selected: {_downloadToLocalOnly},
              onSelectionChanged: (val) {
                setState(() {
                  _downloadToLocalOnly = val.first;
                });
              },
            ),
            const SizedBox(height: 12),
            if (!_downloadToLocalOnly)
              Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  Text(
                    'Import to:',
                    style: TextStyle(color: colorScheme.onSurfaceVariant, fontSize: 13),
                  ),
                  TextButton.icon(
                    icon: Icon(Icons.folder_open, size: 16, color: colorScheme.primary),
                    label: Text(
                      _targetFolderName,
                      style: TextStyle(color: colorScheme.primary, fontSize: 13, fontWeight: FontWeight.bold),
                    ),
                    onPressed: () async {
                      final pickedId = await showDialog<String>(
                        context: context,
                        builder: (ctx) => const FolderPickerDialog(
                          title: 'Select Destination Folder',
                        ),
                      );
                      if (pickedId != null) {
                        setState(() {
                          if (pickedId == '__root__') {
                            _targetFolderId = null;
                            _targetFolderName = 'My Drive';
                          } else {
                            _targetFolderId = pickedId;
                            _resolveFolderName(pickedId);
                          }
                        });
                      }
                    },
                  ),
                ],
              )
            else
              Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  Text(
                    'Save to PC:',
                    style: TextStyle(color: colorScheme.onSurfaceVariant, fontSize: 13),
                  ),
                  Flexible(
                    child: TextButton.icon(
                      icon: Icon(Icons.computer, size: 16, color: colorScheme.primary),
                      label: Text(
                        _localDownloadDir != null
                            ? _localDownloadDir!.split(Platform.pathSeparator).where((s) => s.isNotEmpty).last
                            : 'Choose Folder...',
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(color: colorScheme.primary, fontSize: 13, fontWeight: FontWeight.bold),
                      ),
                      onPressed: () async {
                        final dirPath = await FilePicker.getDirectoryPath();
                        if (dirPath != null && mounted) {
                          setState(() {
                            _localDownloadDir = dirPath;
                          });
                        }
                      },
                    ),
                  ),
                ],
              ),
          ],
        );

      case _ImportStep.passwordPrompt:
        return Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              'This link is password-protected. Enter the password set by the sender to decrypt the metadata.',
              style: TextStyle(color: colorScheme.onSurfaceVariant, fontSize: 13),
            ),
            const SizedBox(height: 16),
            TextField(
              controller: _passwordController,
              obscureText: true,
              style: TextStyle(color: AppColors.onSurface, fontSize: 13.5),
              decoration: InputDecoration(
                hintText: 'Enter password or decryption key',
                hintStyle: TextStyle(color: AppColors.onSurfaceVariant.withValues(alpha: 0.6)),
                filled: true,
                fillColor: AppColors.background,
                contentPadding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
                border: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(12),
                  borderSide: BorderSide(color: AppColors.outline.withValues(alpha: 0.6)),
                ),
                enabledBorder: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(12),
                  borderSide: BorderSide(color: AppColors.outline.withValues(alpha: 0.6)),
                ),
                focusedBorder: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(12),
                  borderSide: BorderSide(color: AppColors.primary, width: 1.5),
                ),
              ),
            ),
          ],
        );

      case _ImportStep.fetchingMetadata:
        return Padding(
          padding: const EdgeInsets.symmetric(vertical: 12),
          child: Row(
            children: [
              const SizedBox(
                width: 24,
                height: 24,
                child: CircularProgressIndicator(strokeWidth: 2.5),
              ),
              const SizedBox(width: 16),
              Expanded(
                child: Text(
                  'Measuring internet speed and fetching metadata...',
                  style: TextStyle(color: colorScheme.onSurface, fontSize: 13),
                ),
              ),
            ],
          ),
        );

      case _ImportStep.confirm:
        final sizeStr = _formatBytes(_totalSize);
        final double speedMb = _speedBytesPerSec / (1024 * 1024);
        final speedStr = '${speedMb.toStringAsFixed(1)} MB/s';
        final double totalTransferred = _downloadToLocalOnly ? _totalSize.toDouble() : _totalSize.toDouble() * 2;
        final double durationSec = _speedBytesPerSec > 0 ? totalTransferred / _speedBytesPerSec : 0;
        final int durationMin = (durationSec / 60).ceil();
        final durationStr = '$durationMin minute${durationMin == 1 ? "" : "s"}';

        return Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              _downloadToLocalOnly
                  ? 'Downloading directly to your local folder ($_localDownloadDir). No cloud re-upload will occur.'
                  : 'Importing this shared item will download and re-encrypt the data to your storage channel.',
              style: TextStyle(color: colorScheme.onSurfaceVariant, fontSize: 13),
            ),
            const SizedBox(height: 14),
            _buildDetailRow('Total Size:', sizeStr),
            _buildDetailRow(
              'Internet Data Cost:',
              _downloadToLocalOnly
                  ? '$sizeStr (Download Only)'
                  : '${_formatBytes(_totalSize * 2)} (Download + Upload)',
            ),
            _buildDetailRow('Measured Speed:', speedStr),
            _buildDetailRow('Estimated Time:', durationStr),
          ],
        );

      case _ImportStep.importing:
        return Padding(
          padding: const EdgeInsets.symmetric(vertical: 12),
          child: Row(
            children: [
              const SizedBox(
                width: 24,
                height: 24,
                child: CircularProgressIndicator(strokeWidth: 2.5),
              ),
              const SizedBox(width: 16),
              Expanded(
                child: Text(
                  _downloadToLocalOnly
                      ? 'Downloading and decrypting directly to local disk...'
                      : 'Importing share and re-encrypting chunks to your storage...',
                  style: TextStyle(color: colorScheme.onSurface, fontSize: 13),
                ),
              ),
            ],
          ),
        );

      case _ImportStep.error:
        return Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              _errorMessage ?? 'An unexpected error occurred during import.',
              style: TextStyle(color: colorScheme.onSurfaceVariant, fontSize: 13),
            ),
          ],
        );
    }
  }

  List<Widget> _buildActions() {
    switch (_currentStep) {
      case _ImportStep.input:
        return [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: Text('Cancel', style: TextStyle(color: AppColors.onSurfaceVariant)),
          ),
          FilledButton(
            style: FilledButton.styleFrom(
              backgroundColor: AppColors.primary,
              shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
            ),
            onPressed: _startImportFlow,
            child: Text(
              _downloadToLocalOnly ? 'Download' : 'Import',
              style: const TextStyle(fontWeight: FontWeight.bold),
            ),
          ),
        ];

      case _ImportStep.passwordPrompt:
        return [
          TextButton(
            onPressed: () {
              setState(() {
                _currentStep = _ImportStep.input;
              });
            },
            child: Text('Back', style: TextStyle(color: AppColors.onSurfaceVariant)),
          ),
          FilledButton(
            style: FilledButton.styleFrom(
              backgroundColor: AppColors.primary,
              shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
            ),
            onPressed: () => _executeImport(_urlController.text.trim()),
            child: const Text('Decrypt & Import', style: TextStyle(fontWeight: FontWeight.bold)),
          ),
        ];

      case _ImportStep.fetchingMetadata:
        return [
          TextButton(
            onPressed: _onCancelImport,
            child: Text('Cancel', style: TextStyle(color: AppColors.onSurfaceVariant)),
          ),
        ];

      case _ImportStep.confirm:
        return [
          TextButton(
            onPressed: _onCancelImport,
            child: Text('Cancel', style: TextStyle(color: AppColors.onSurfaceVariant)),
          ),
          FilledButton(
            style: FilledButton.styleFrom(
              backgroundColor: AppColors.primary,
              shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
            ),
            onPressed: _onProceedConfirmed,
            child: const Text('Proceed', style: TextStyle(fontWeight: FontWeight.bold)),
          ),
        ];

      case _ImportStep.importing:
        return [];

      case _ImportStep.error:
        return [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: Text('Close', style: TextStyle(color: AppColors.onSurfaceVariant)),
          ),
          FilledButton(
            style: FilledButton.styleFrom(
              backgroundColor: AppColors.primary,
              shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
            ),
            onPressed: () {
              setState(() {
                _currentStep = _ImportStep.input;
                _errorMessage = null;
              });
            },
            child: const Text('Try Again', style: TextStyle(fontWeight: FontWeight.bold)),
          ),
        ];
    }
  }

  String _formatBytes(int bytes) {
    if (bytes < 1024) return '$bytes B';
    if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(1)} KB';
    if (bytes < 1024 * 1024 * 1024) return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
    return '${(bytes / (1024 * 1024 * 1024)).toStringAsFixed(1)} GB';
  }

  Widget _buildDetailRow(String label, String value) {
    final colorScheme = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 4),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(label, style: TextStyle(color: colorScheme.onSurfaceVariant, fontSize: 13, fontWeight: FontWeight.w500)),
          const SizedBox(width: 8),
          Expanded(child: Text(value, style: TextStyle(color: colorScheme.onSurface, fontSize: 13, fontWeight: FontWeight.bold))),
        ],
      ),
    );
  }
}

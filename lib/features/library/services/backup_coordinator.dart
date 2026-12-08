import 'dart:convert';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:file_picker_linux/file_picker_linux.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/database/app_database.dart';
import '../../../core/database/database_provider.dart';
import '../../../core/services/platform_window_service.dart';
import '../../../core/theme/theme_provider.dart';
import '../../../core/utils/app_info_service.dart';
import '../../reader/providers/reader_settings_provider.dart';
import '../models/library_backup_models.dart';
import '../providers/library_provider.dart';
import 'library_backup_service.dart';

typedef SaveBackupFileFn = Future<Uri?> Function({
  required String fileName,
  required Uint8List bytes,
  String? dialogTitle,
});

typedef PickBackupFileFn = Future<PickedBackupFile?> Function({
  String? dialogTitle,
});

class PickedBackupFile {
  const PickedBackupFile({
    required this.name,
    required this.bytes,
  });

  final String name;
  final Uint8List bytes;
}

/// Overridable save-file transport using `FilePicker.saveFile`.
///
/// `FilePicker.saveFile` writes `bytes` directly via the platform handler
/// (Android SAF content URI, Linux portal file URI, or Windows `GetSaveFileNameW`),
/// so callers must not double-write or assume `savedUri.scheme == 'file'`.
final saveBackupFileProvider = Provider<SaveBackupFileFn>((ref) {
  return ({
    required String fileName,
    required Uint8List bytes,
    String? dialogTitle,
  }) async {
    String? parentWindow;
    if (Platform.isLinux) {
      parentWindow = await PlatformWindowService.getWindowHandle();
    }
    return FilePicker.saveFile(
      fileName: fileName,
      bytes: bytes,
      mimeType: 'application/json',
      dialogTitle: dialogTitle ?? 'Export Kawi Backup',
      type: FileType.custom,
      allowedExtensions: const ['json'],
      linuxOptions: FilePickerLinuxOptions(
        parentWindow: parentWindow,
        lockParentWindow: true,
      ),
    );
  };
});

/// Overridable open-file transport using `FilePicker.pickFile` and `readAsBytes()`
/// so both desktop paths and Android SAF content URIs work uniformly.
final pickBackupFileProvider = Provider<PickBackupFileFn>((ref) {
  return ({String? dialogTitle}) async {
    String? parentWindow;
    if (Platform.isLinux) {
      parentWindow = await PlatformWindowService.getWindowHandle();
    }
    final picked = await FilePicker.pickFile(
      dialogTitle: dialogTitle ?? 'Select Kawi Backup (.json)',
      type: FileType.custom,
      allowedExtensions: const ['json'],
      linuxOptions: FilePickerLinuxOptions(
        parentWindow: parentWindow,
        lockParentWindow: true,
      ),
    );
    if (picked == null) return null;
    final bytes = await picked.readAsBytes();
    return PickedBackupFile(name: picked.name, bytes: bytes);
  };
});

final libraryBackupServiceProvider = Provider<LibraryBackupService>((ref) {
  final db = ref.watch(databaseProvider);
  return LibraryBackupService(db);
});

final libraryDataSummaryProvider =
    FutureProvider.autoDispose<LibraryDataSummary>((ref) {
      final db = ref.watch(databaseProvider);
      return db.getLibraryDataSummary();
    });

sealed class BackupExportResult {
  const BackupExportResult();
}

class BackupExportSuccess extends BackupExportResult {
  const BackupExportSuccess({
    required this.uri,
    required this.fileName,
    required this.preview,
  });

  final Uri uri;
  final String fileName;
  final BackupPreview preview;
}

class BackupExportCancelled extends BackupExportResult {
  const BackupExportCancelled();
}

class ValidatedBackupSelection {
  const ValidatedBackupSelection({
    required this.fileName,
    required this.payload,
  });

  final String fileName;
  final LibraryBackupPayload payload;

  BackupPreview get preview => payload.toPreview();
}

class BackupCoordinator {
  BackupCoordinator(this._ref);

  final Ref _ref;

  Future<BackupExportResult> exportBackup() async {
    final service = _ref.read(libraryBackupServiceProvider);
    final appInfo =
        _ref.read(kawiAppInfoProvider).asData?.value ??
        KawiAppInfo.fallback();
    final payload = await service.createBackupPayload(
      appVersion: appInfo.versionWithBuild,
    );
    final jsonString = service.encodeBackupJson(payload);
    final bytes = Uint8List.fromList(utf8.encode(jsonString));
    final suggestedName = LibraryBackupService.buildSuggestedFileName();

    final saveFn = _ref.read(saveBackupFileProvider);
    final savedUri = await saveFn(
      fileName: suggestedName,
      bytes: bytes,
      dialogTitle: 'Export Kawi Backup',
    );
    if (savedUri == null) {
      return const BackupExportCancelled();
    }

    final lastSegment = savedUri.pathSegments.isNotEmpty
        ? savedUri.pathSegments.last
        : '';
    final resolvedName = lastSegment.isNotEmpty ? lastSegment : suggestedName;

    return BackupExportSuccess(
      uri: savedUri,
      fileName: resolvedName,
      preview: payload.toPreview(),
    );
  }

  Future<ValidatedBackupSelection?> pickAndValidateBackup() async {
    final pickFn = _ref.read(pickBackupFileProvider);
    final picked = await pickFn(dialogTitle: 'Select Kawi Backup (.json)');
    if (picked == null) return null;

    final String rawJson;
    try {
      rawJson = utf8.decode(picked.bytes);
    } on FormatException {
      throw const BackupValidationException(
        'Selected backup file is not valid UTF-8 text.',
      );
    }

    final service = _ref.read(libraryBackupServiceProvider);
    final payload = service.parseAndValidateBackupJson(rawJson);
    return ValidatedBackupSelection(
      fileName: picked.name,
      payload: payload,
    );
  }

  Future<BackupRestoreSummary> applyValidatedBackup(
    LibraryBackupPayload payload,
  ) async {
    final service = _ref.read(libraryBackupServiceProvider);
    final summary = await service.restoreBackup(payload);

    await _ref.read(themePresetProvider.notifier).loadFromDatabase(force: true);
    await _ref.read(readerSettingsProvider.notifier).reloadFromDatabase();
    await _ref.read(librarySortProvider.notifier).loadFromDatabase(force: true);
    _ref.invalidate(libraryDataSummaryProvider);

    return summary;
  }
}

final backupCoordinatorProvider = Provider<BackupCoordinator>((ref) {
  return BackupCoordinator(ref);
});

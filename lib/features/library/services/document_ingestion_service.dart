import 'dart:io';
import 'dart:isolate';

import 'package:crypto/crypto.dart';
import 'package:drift/drift.dart';
import 'package:file_picker/file_picker.dart';
import 'package:file_picker_linux/file_picker_linux.dart';
import 'package:flutter/painting.dart';
import 'package:path/path.dart' as p;

import '../../../core/database/app_database.dart';
import '../../../core/services/platform_window_service.dart';
import '../../../core/utils/app_data_directory.dart';
import '../../../core/utils/bmp_encoder.dart';
import '../../../core/utils/logger.dart';
import '../../reader/models/document_models.dart';
import '../../reader/services/document_extractor.dart';
import '../widgets/book_card.dart';

class DocumentIngestionService {
  DocumentIngestionService(this._database);

  final AppDatabase _database;

  static const supportedExtensions = DocumentFormat.supportedExtensionDots;
  static final Set<String> _healingDocumentIds = {};
  static final Set<String> _healedMetadataDocumentIds = {};

  static ({int pixelOffset, int bytesPerPixel, int numPixels})? _parseBmpHeader(
    Uint8List bytes,
  ) {
    if (bytes.length < 54) return null;
    if (bytes[0] != 0x42 || bytes[1] != 0x4D) return null;

    var pixelOffset =
        bytes[10] | (bytes[11] << 8) | (bytes[12] << 16) | (bytes[13] << 24);
    if (pixelOffset < 54 || pixelOffset >= bytes.length) {
      pixelOffset = 54;
    }

    final pixelBytesLength = bytes.length - pixelOffset;
    if (pixelBytesLength <= 0) return null;

    final bpp = bytes[28] | (bytes[29] << 8);
    final bytesPerPixel = (bpp == 24 || bpp == 32) ? (bpp ~/ 8) : 4;

    final numPixels = pixelBytesLength ~/ bytesPerPixel;
    if (numPixels <= 0) return null;

    return (
      pixelOffset: pixelOffset,
      bytesPerPixel: bytesPerPixel,
      numPixels: numPixels,
    );
  }

  /// Checks whether an uncompressed 24-bit or 32-bit BMP raster file contains only black (RGB: 0,0,0) pixels.
  static bool isAllBlackBmp(Uint8List bytes) {
    final header = _parseBmpHeader(bytes);
    if (header == null) return false;

    final step = (header.numPixels ~/ 50).clamp(1, header.numPixels);
    for (var p = 0; p < header.numPixels; p += step) {
      final offset = header.pixelOffset + p * header.bytesPerPixel;
      if (offset + 2 >= bytes.length) break;
      final b = bytes[offset];
      final g = bytes[offset + 1];
      final r = bytes[offset + 2];
      if (r > 5 || g > 5 || b > 5) {
        return false;
      }
    }
    return true;
  }

  /// Checks whether a 32-bit BMP contains transparent pixels (`alpha < 255`),
  /// which identifies legacy MuPDF `alpha: 1` covers rendered on transparent black.
  static bool hasTransparentBmpAlpha(Uint8List bytes) {
    final header = _parseBmpHeader(bytes);
    if (header == null || header.bytesPerPixel != 4) return false;

    final step = (header.numPixels ~/ 200).clamp(1, header.numPixels);
    for (var p = 0; p < header.numPixels; p += step) {
      final offset = header.pixelOffset + p * 4;
      if (offset + 3 >= bytes.length) break;
      if (bytes[offset + 3] < 255) {
        return true;
      }
    }
    return false;
  }

  /// Detects image extension (.png, .jpg, .webp) from binary file magic bytes.
  static String detectImageExtension(Uint8List bytes) {
    if (bytes.length >= 8 &&
        bytes[0] == 0x89 &&
        bytes[1] == 0x50 &&
        bytes[2] == 0x4E &&
        bytes[3] == 0x47) {
      return '.png';
    }
    if (bytes.length >= 3 &&
        bytes[0] == 0xFF &&
        bytes[1] == 0xD8 &&
        bytes[2] == 0xFF) {
      return '.jpg';
    }
    if (bytes.length >= 12 &&
        bytes[0] == 0x52 &&
        bytes[1] == 0x49 &&
        bytes[2] == 0x46 &&
        bytes[3] == 0x46 &&
        bytes[8] == 0x57 &&
        bytes[9] == 0x45 &&
        bytes[10] == 0x42 &&
        bytes[11] == 0x50) {
      return '.webp';
    }
    return '.jpg';
  }

  /// Self-heals a document's cover by re-extracting an embedded cover image
  /// (for `.epub`/`.fb2`) or re-rendering page 0 onto white paper (for fixed-layout
  /// MuPDF formats such as `.pdf`/`.xps`/`.mobi`/`.cbz`).
  static Future<String?> healDocumentCover({
    required AppDatabase db,
    required DocumentEntry document,
  }) async {
    if (_healingDocumentIds.contains(document.id)) return null;
    _healingDocumentIds.add(document.id);
    try {
      final docFile = File(document.filePath);
      if (!docFile.existsSync()) return null;

      final fmt = document.normalizedFormat;
      Uint8List? coverBytes;
      String ext;

      if (fmt == 'epub' || fmt == 'fb2') {
        coverBytes = await DocumentExtractor.extractCoverBytes(
          document.filePath,
        );
        if (coverBytes == null || coverBytes.isEmpty) return null;
        ext = detectImageExtension(coverBytes);
      } else if (DocumentFormat.isMuPdfBacked(fmt)) {
        final metadata = await DocumentExtractor.extractMetadata(
          document.filePath,
        );
        if (!metadata.hasCover) return null;
        final rgba = metadata.coverRgba!;
        final width = metadata.coverWidth!;
        final height = metadata.coverHeight!;
        coverBytes = await Isolate.run(
          () => BmpEncoder.encodeRgba(rgba, width, height),
        );
        ext = '.bmp';
      } else {
        return null;
      }
      if (coverBytes == null || coverBytes.isEmpty) return null;

      final appDocDir = await getKawiDataDirectory();
      final coversDir = Directory(p.join(appDocDir.path, 'kawi', 'covers'));
      if (!await coversDir.exists()) {
        await coversDir.create(recursive: true);
      }

      final newCoverFile = File(p.join(coversDir.path, '${document.id}$ext'));
      if (document.coverPath != null) {
        try {
          BookCard.invalidateCoverCache(document.coverPath);
          final oldFile = File(document.coverPath!);
          await FileImage(oldFile).evict();
          if (await oldFile.exists() && oldFile.path != newCoverFile.path) {
            await oldFile.delete();
          }
        } catch (_) {}
      }
      await newCoverFile.writeAsBytes(coverBytes);
      BookCard.invalidateCoverCache(newCoverFile.path);
      await FileImage(newCoverFile).evict();

      await db.updateDocumentCover(document.id, newCoverFile.path);
      return newCoverFile.path;
    } catch (_) {
      return null;
    } finally {
      _healingDocumentIds.remove(document.id);
    }
  }

  /// Self-heals embedded-cover books (`.epub`, `.fb2`) and MuPDF-backed books
  /// (`.pdf`, `.xps`, `.mobi`, `.cbz`) in the database whose cover is missing,
  /// all-black, or a legacy transparent-alpha BMP.
  Future<void> selfHealLibraryCovers() async {
    try {
      final docs = await _database.select(_database.documents).get();
      for (final doc in docs) {
        final fmt = doc.normalizedFormat;
        final isEmbeddedCover = fmt == 'epub' || fmt == 'fb2';
        final isFixedLayout = DocumentFormat.isMuPdfBacked(fmt);
        if ((!isEmbeddedCover && !isFixedLayout) ||
            !await File(doc.filePath).exists()) {
          continue;
        }

        final hasCover =
            doc.coverPath != null && await File(doc.coverPath!).exists();
        bool needsHeal = !hasCover;
        if (hasCover) {
          final isBmp = doc.coverPath!.toLowerCase().endsWith('.bmp');
          if (isEmbeddedCover && isBmp) {
            needsHeal = true;
          } else if (isBmp) {
            try {
              final bytes = await File(doc.coverPath!).readAsBytes();
              needsHeal =
                  isAllBlackBmp(bytes) || hasTransparentBmpAlpha(bytes);
            } catch (_) {}
          }
        }
        if (needsHeal) {
          await healDocumentCover(db: _database, document: doc);
        }
        await Future<void>.delayed(Duration.zero);
      }
    } catch (_) {}
  }

  /// Reconciles stale reflowable `pageCount` values in SQLite against canonical metadata.
  Future<void> selfHealLibraryMetadata() async {
    try {
      final docs = await _database.select(_database.documents).get();
      for (final doc in docs) {
        if (!doc.isReflowable) continue;
        if (_healedMetadataDocumentIds.contains(doc.id)) continue;
        if (!await File(doc.filePath).exists()) continue;

        _healedMetadataDocumentIds.add(doc.id);
        try {
          final meta = await DocumentExtractor.extractMetadata(
            doc.filePath,
            includeCover: false,
          );
          if (meta.pageCount > 0 && meta.pageCount != doc.pageCount) {
            await _database.updateDocumentPageCount(doc.id, meta.pageCount);
          }
        } catch (_) {}
        await Future<void>.delayed(Duration.zero);
      }
    } catch (_) {}
  }

  /// Opens the native system file picker and ingests selected documents.
  /// If [shelfId] is specified, documents are automatically added to that shelf.
  Future<List<DocumentEntry>> pickAndIngestDocuments({String? shelfId}) async {
    String? parentWindow;
    if (Platform.isLinux) {
      parentWindow = await PlatformWindowService.getWindowHandle();
    }

    final List<PlatformFile> files;
    try {
      files = await FilePicker.pickFiles(
        dialogTitle: 'Import Documents',
        type: FileType.custom,
        allowedExtensions: DocumentFormat.supportedExtensions,
        linuxOptions: FilePickerLinuxOptions(
          parentWindow: parentWindow,
          lockParentWindow: true,
        ),
      );
    } catch (e, st) {
      AppLogger.e('[DocumentIngestionService] File picker failed: $e', e, st);
      rethrow;
    }

    if (files.isEmpty) {
      return const [];
    }

    final filePaths = files.map((f) => f.path).whereType<String>();
    return ingestFiles(filePaths, shelfId: shelfId);
  }

  /// Ingests a collection of file paths (from drag-and-drop or file picker).
  /// If [shelfId] is specified, documents are also added to that shelf.
  Future<List<DocumentEntry>> ingestFiles(
    Iterable<String> paths, {
    String? shelfId,
  }) async {
    final ingested = <DocumentEntry>[];
    DocumentImportException? firstError;

    for (final rawPath in paths) {
      final file = File(rawPath);
      if (!await file.exists()) continue;

      final ext = p.extension(rawPath).toLowerCase();
      if (!supportedExtensions.contains(ext)) continue;

      try {
        final doc = await ingestSingleFile(file);
        if (doc != null) {
          ingested.add(doc);
          if (shelfId != null) {
            await _database.addDocumentToShelf(doc.id, shelfId);
          }
        }
      } on DocumentImportException catch (e) {
        firstError ??= e;
      }
    }

    if (ingested.isEmpty && firstError != null) {
      throw firstError;
    }

    return ingested;
  }

  /// Ingests a single file: hashes, sandboxes, extracts metadata/cover, and stores in SQLite.
  Future<DocumentEntry?> ingestSingleFile(File sourceFile) async {
    final ext = p.extension(sourceFile.path).toLowerCase();
    final cleanExt = ext.startsWith('.') ? ext.substring(1) : ext;
    if (!DocumentFormat.isSupported(cleanExt)) {
      throw DocumentImportException(
        'Unsupported file format: ${ext.isEmpty ? 'unknown' : ext}',
      );
    }

    final bytes = await sourceFile.readAsBytes();
    final hash = bytes.length >= 256 * 1024
        ? await Isolate.run(() => sha256.convert(bytes).toString())
        : sha256.convert(bytes).toString();

    final appDocDir = await getKawiDataDirectory();
    final sandboxedDocsDir = Directory(
      p.join(appDocDir.path, 'kawi', 'documents'),
    );
    final sandboxedCoversDir = Directory(
      p.join(appDocDir.path, 'kawi', 'covers'),
    );

    if (!await sandboxedDocsDir.exists()) {
      await sandboxedDocsDir.create(recursive: true);
    }
    if (!await sandboxedCoversDir.exists()) {
      await sandboxedCoversDir.create(recursive: true);
    }

    final targetDocPath = p.join(sandboxedDocsDir.path, '$hash$ext');
    final targetDocFile = File(targetDocPath);
    final createdSandboxCopy = !await targetDocFile.exists();
    if (createdSandboxCopy) {
      await targetDocFile.writeAsBytes(bytes);
    }

    // Check if record already exists in database
    final existing = await _database.getDocumentById(hash);
    if (existing != null) {
      if (DocumentFormat.isReflowable(cleanExt) &&
          File(existing.filePath).existsSync()) {
        try {
          final meta = await DocumentExtractor.extractMetadata(
            existing.filePath,
            includeCover: false,
          );
          if (meta.pageCount > 0 && meta.pageCount != existing.pageCount) {
            await _database.updateDocumentPageCount(
              existing.id,
              meta.pageCount,
            );
            return await _database.getDocumentById(hash) ?? existing;
          }
        } catch (_) {}
      }
      return existing;
    }

    // Extract metadata & cover raster via format service in background isolate
    final DocumentMetadata metadata;
    try {
      metadata = await DocumentExtractor.extractMetadata(targetDocPath);
    } catch (e) {
      if (createdSandboxCopy && targetDocFile.existsSync()) {
        try {
          await targetDocFile.delete();
        } catch (_) {}
      }
      if (e is DocumentImportException) rethrow;
      throw DocumentImportException(
        'Could not import ${DocumentFormat.badgeLabel(cleanExt)} file: $e',
      );
    }

    String? coverPath;
    if (cleanExt == 'epub' || cleanExt == 'fb2') {
      try {
        final coverBytes = await DocumentExtractor.extractCoverBytes(
          targetDocPath,
        );
        if (coverBytes != null && coverBytes.isNotEmpty) {
          final imgExt = detectImageExtension(coverBytes);
          final targetCoverPath = p.join(
            sandboxedCoversDir.path,
            '$hash$imgExt',
          );
          await File(targetCoverPath).writeAsBytes(coverBytes);
          coverPath = targetCoverPath;
        }
      } catch (_) {
        coverPath = null;
      }
    }

    if (coverPath == null && metadata.hasCover) {
      try {
        final rgba = metadata.coverRgba!;
        final width = metadata.coverWidth!;
        final height = metadata.coverHeight!;
        final bmpBytes = await Isolate.run(
          () => BmpEncoder.encodeRgba(rgba, width, height),
        );
        final targetCoverPath = p.join(sandboxedCoversDir.path, '$hash.bmp');
        await File(targetCoverPath).writeAsBytes(bmpBytes);
        BookCard.invalidateCoverCache(targetCoverPath);
        coverPath = targetCoverPath;
      } catch (_) {
        coverPath = null;
      }
    }

    final originalName = p.basenameWithoutExtension(sourceFile.path);
    final sandboxBaseName = p.basenameWithoutExtension(targetDocPath);
    final extractedTitle = metadata.title?.trim();
    final finalTitle =
        (extractedTitle != null &&
            extractedTitle.isNotEmpty &&
            extractedTitle != sandboxBaseName)
        ? extractedTitle
        : originalName;

    final companion = DocumentsCompanion.insert(
      id: hash,
      title: finalTitle,
      author: Value(metadata.author?.trim()),
      filePath: targetDocPath,
      coverPath: coverPath != null ? Value(coverPath) : const Value.absent(),
      format: cleanExt,
      pageCount: Value(metadata.pageCount),
      addedAt: DateTime.now(),
      fileSizeBytes: Value(bytes.length),
    );

    await _database.insertOrUpdateDocument(companion);
    return _database.getDocumentById(hash);
  }

  /// Removes [document] and all its associated database records (progress,
  /// shelves, bookmarks, highlights), then deletes its sandboxed book and cover
  /// files on disk (ignoring missing files).
  Future<void> deleteDocument(DocumentEntry document) async {
    await _database.deleteDocumentById(document.id);

    if (document.filePath.isNotEmpty) {
      try {
        final docFile = File(document.filePath);
        if (docFile.existsSync()) {
          await docFile.delete();
        }
      } catch (_) {}
    }

    final coverPath = document.coverPath;
    if (coverPath != null && coverPath.isNotEmpty) {
      try {
        BookCard.invalidateCoverCache(coverPath);
        final coverFile = File(coverPath);
        await FileImage(coverFile).evict();
        await coverFile.delete();
      } catch (_) {}
    }
  }

  /// Removes all [documents] and their associated database records, sandboxed
  /// book copies, and cached cover files.
  Future<void> deleteDocuments(Iterable<DocumentEntry> documents) async {
    for (final doc in documents) {
      await deleteDocument(doc);
    }
  }
}

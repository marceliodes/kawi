import 'package:file_picker_platform_interface/file_picker_platform_interface.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kawi/core/database/app_database.dart';
import 'package:kawi/features/library/services/document_ingestion_service.dart';
import 'package:kawi/features/reader/models/document_models.dart';
import 'package:windows_file_picker/src/file_picker_windows.dart';

void main() {
  group('DocumentFormat Classification', () {
    test('classifies reflowable and fixed-layout formats accurately', () {
      for (final ext in ['epub', 'fb2', 'md', 'txt']) {
        expect(DocumentFormat.isReflowable(ext), isTrue);
        expect(DocumentFormat.isReflowable('.$ext'), isTrue);
        expect(DocumentFormat.isReflowable('/books/sample.$ext'), isTrue);
        expect(DocumentFormat.isReflowable(ext.toUpperCase()), isTrue);
        expect(DocumentFormat.isFixedLayout(ext), isFalse);
        expect(DocumentFormat.isMuPdfBacked(ext), isFalse);
        expect(DocumentFormat.isSupported(ext), isTrue);
      }

      for (final ext in ['pdf', 'mobi', 'cbz', 'xps']) {
        expect(DocumentFormat.isFixedLayout(ext), isTrue);
        expect(DocumentFormat.isMuPdfBacked(ext), isTrue);
        expect(DocumentFormat.isFixedLayout('.$ext'), isTrue);
        expect(DocumentFormat.isFixedLayout(r'C:\Books\comic.' + ext), isTrue);
        expect(DocumentFormat.isFixedLayout(ext.toUpperCase()), isTrue);
        expect(DocumentFormat.isReflowable(ext), isFalse);
        expect(DocumentFormat.isSupported(ext), isTrue);
      }

      expect(DocumentFormat.isSupported('docx'), isFalse);
      expect(DocumentFormat.isReflowable('docx'), isFalse);
      expect(DocumentFormat.isFixedLayout('docx'), isFalse);
    });

    test('normalizes extensions and produces uppercase badge labels', () {
      expect(DocumentFormat.normalize('.FB2'), 'fb2');
      expect(DocumentFormat.normalize('/tmp/readme.MD'), 'md');
      expect(DocumentFormat.normalize('cbz'), 'cbz');
      expect(DocumentFormat.normalize(''), '');

      expect(DocumentFormat.badgeLabel('epub'), 'EPUB');
      expect(DocumentFormat.badgeLabel('.fb2'), 'FB2');
      expect(DocumentFormat.badgeLabel('notes.md'), 'MD');
      expect(DocumentFormat.badgeLabel('txt'), 'TXT');
      expect(DocumentFormat.badgeLabel('pdf'), 'PDF');
      expect(DocumentFormat.badgeLabel('mobi'), 'MOBI');
      expect(DocumentFormat.badgeLabel('cbz'), 'CBZ');
      expect(DocumentFormat.badgeLabel('xps'), 'XPS');
    });

    test('DocumentEntryX exposes format helpers for all 8 formats', () {
      final now = DateTime(2026, 1, 1);
      for (final fmt in DocumentFormat.supportedExtensions) {
        final entry = DocumentEntry(
          id: 'doc-$fmt',
          title: 'Book $fmt',
          filePath: '/sandbox/book.$fmt',
          format: fmt,
          pageCount: 10,
          addedAt: now,
          isCompleted: false,
          fileSizeBytes: 1024,
        );
        expect(entry.normalizedFormat, fmt);
        expect(entry.formatBadge, fmt.toUpperCase());
        expect(entry.isReflowable, DocumentFormat.isReflowable(fmt));
        expect(entry.isFixedLayout, DocumentFormat.isFixedLayout(fmt));
        expect(entry.isMuPdfBacked, DocumentFormat.isMuPdfBacked(fmt));
        expect(entry.isEpub, fmt == 'epub');
      }
    });
  });

  group('File Extension Filtering & Windows GetOpenFileNameW Filter', () {
    test('DocumentIngestionService.supportedExtensions covers all 8 formats', () {
      expect(
        DocumentIngestionService.supportedExtensions,
        equals({
          '.epub',
          '.fb2',
          '.md',
          '.txt',
          '.pdf',
          '.mobi',
          '.cbz',
          '.xps',
        }),
      );
    });

    test('FilePickerWindows builds Win32 filter string for all supported formats', () {
      final filter = FilePickerWindows.buildWin32FilterString(
        FileType.custom,
        DocumentFormat.supportedExtensions,
      );
      for (final ext in DocumentFormat.supportedExtensions) {
        expect(filter, contains('*.$ext'));
      }
      expect(filter, endsWith('\x00\x00'));
    });
  });

  group('Word-based Page Estimation', () {
    test('estimates ~275 words per page with minimum 1 page', () {
      expect(DocumentFormat.estimatePageCountFromPlainText(''), 1);
      expect(DocumentFormat.estimatePageCountFromPlainText('hello world'), 1);

      final twoPages = List.filled(550, 'word').join(' ');
      expect(DocumentFormat.estimatePageCountFromPlainText(twoPages), 2);

      final threePages = List.filled(600, 'word').join(' ');
      expect(DocumentFormat.estimatePageCountFromPlainText(threePages), 3);
    });
  });
}

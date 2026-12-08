import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';
import 'package:file_picker_platform_interface/file_picker_platform_interface.dart';
import 'package:path/path.dart' as p;

import 'file_picker_windows_options.dart';
import 'windows_platform_file.dart';

const int _ofnAllowMultiselect = 0x00000200;
const int _ofnExplorer = 0x00080000;
const int _ofnFileMustExist = 0x00001000;
const int _ofnPathMustExist = 0x00000800;
const int _ofnOverwritePrompt = 0x00000002;
const int _ofnNoChangeDir = 0x00000008;
const int _maxFileBufferChars = 65536;

final class _OpenFileNameW extends Struct {
  @Uint32()
  external int lStructSize;
  external Pointer<Void> hwndOwner;
  external Pointer<Void> hInstance;
  external Pointer<Utf16> lpstrFilter;
  external Pointer<Utf16> lpstrCustomFilter;
  @Uint32()
  external int nMaxCustFilter;
  @Uint32()
  external int nFilterIndex;
  external Pointer<Utf16> lpstrFile;
  @Uint32()
  external int nMaxFile;
  external Pointer<Utf16> lpstrFileTitle;
  @Uint32()
  external int nMaxFileTitle;
  external Pointer<Utf16> lpstrInitialDir;
  external Pointer<Utf16> lpstrTitle;
  @Uint32()
  external int flags;
  @Uint16()
  external int nFileOffset;
  @Uint16()
  external int nFileExtension;
  external Pointer<Utf16> lpstrDefExt;
  @IntPtr()
  external int lCustData;
  external Pointer<Void> lpfnHook;
  external Pointer<Utf16> lpTemplateName;
  external Pointer<Void> pvReserved;
  @Uint32()
  external int dwReserved;
  @Uint32()
  external int flagsEx;
}

typedef _GetOpenFileNameWNative = Int32 Function(Pointer<_OpenFileNameW> lpofn);
typedef _GetOpenFileNameWDart = int Function(Pointer<_OpenFileNameW> lpofn);
typedef _GetSaveFileNameWNative = Int32 Function(Pointer<_OpenFileNameW> lpofn);
typedef _GetSaveFileNameWDart = int Function(Pointer<_OpenFileNameW> lpofn);
typedef _CommDlgExtendedErrorNative = Uint32 Function();
typedef _CommDlgExtendedErrorDart = int Function();

/// An implementation of [FilePickerPlatform] for Windows.
class FilePickerWindows extends FilePickerPlatform {
  /// Registers this class as the default instance of [FilePickerPlatform].
  static void registerWith() {
    FilePickerPlatform.instance = FilePickerWindows();
  }

  @override
  Future<PlatformFile?> pickFile({
    String? dialogTitle,
    String? initialDirectory,
    FileType type = FileType.any,
    List<String>? allowedExtensions,
    Function(FilePickerStatus)? onFileLoading,
    int compressionQuality = 0,
    AndroidOptions androidOptions = const AndroidOptions(),
    DarwinOptions darwinOptions = const DarwinOptions(),
    WindowsOptions windowsOptions = const FilePickerWindowsOptions(),
    LinuxOptions linuxOptions = const LinuxOptions(),
    WebOptions webOptions = const WebOptions(),
  }) async {
    final files = await pickFiles(
      dialogTitle: dialogTitle,
      initialDirectory: initialDirectory,
      type: type,
      allowedExtensions: allowedExtensions,
      onFileLoading: onFileLoading,
      compressionQuality: compressionQuality,
      windowsOptions: windowsOptions,
    );
    return files.firstOrNull;
  }

  @override
  Future<List<PlatformFile>> pickFiles({
    String? dialogTitle,
    String? initialDirectory,
    FileType type = FileType.any,
    List<String>? allowedExtensions,
    Function(FilePickerStatus)? onFileLoading,
    int compressionQuality = 0,
    AndroidOptions androidOptions = const AndroidOptions(),
    DarwinOptions darwinOptions = const DarwinOptions(),
    WindowsOptions windowsOptions = const FilePickerWindowsOptions(),
    LinuxOptions linuxOptions = const LinuxOptions(),
    WebOptions webOptions = const WebOptions(),
  }) async {
    return _pickFilesInternal(
      dialogTitle: dialogTitle,
      initialDirectory: initialDirectory,
      type: type,
      allowedExtensions: allowedExtensions,
      allowMultiple: true,
      windowsOptions: windowsOptions,
    );
  }

  Future<List<PlatformFile>> _pickFilesInternal({
    String? dialogTitle,
    String? initialDirectory,
    required FileType type,
    List<String>? allowedExtensions,
    required bool allowMultiple,
    required WindowsOptions windowsOptions,
  }) async {
    if (!Platform.isWindows) {
      return const [];
    }

    final hwndValue = windowsOptions is FilePickerWindowsOptions
        ? windowsOptions.parentWindowHandle
        : null;
    final filterSpec = buildWin32FilterString(type, allowedExtensions);

    final paths = await Isolate.run(
      () => _openWin32FileDialog(
        dialogTitle: dialogTitle,
        initialDirectory: initialDirectory,
        filterSpec: filterSpec,
        allowMultiple: allowMultiple,
        hwndValue: hwndValue,
      ),
    );

    return paths
        .where((path) => path.isNotEmpty)
        .map(WindowsPlatformFile.fromPath)
        .toList(growable: false);
  }

  static String buildWin32FilterString(
    FileType type,
    List<String>? allowedExtensions,
  ) {
    switch (type) {
      case FileType.custom:
        final normalized = (allowedExtensions ?? const <String>[])
            .map((e) => e.trim().replaceFirst(RegExp(r'^\.+'), ''))
            .where((e) => e.isNotEmpty)
            .map((e) => '*.$e')
            .toList(growable: false);
        if (normalized.isNotEmpty) {
          final pattern = normalized.join(';');
          return 'Supported Files ($pattern)\x00$pattern\x00All Files (*.*)\x00*.*\x00\x00';
        }
        return 'All Files (*.*)\x00*.*\x00\x00';
      case FileType.image:
        return 'Images (*.png;*.jpg;*.jpeg;*.gif;*.bmp;*.webp)\x00*.png;*.jpg;*.jpeg;*.gif;*.bmp;*.webp\x00All Files (*.*)\x00*.*\x00\x00';
      case FileType.video:
        return 'Videos (*.mp4;*.mkv;*.avi;*.mov;*.wmv;*.webm)\x00*.mp4;*.mkv;*.avi;*.mov;*.wmv;*.webm\x00All Files (*.*)\x00*.*\x00\x00';
      case FileType.audio:
        return 'Audio (*.mp3;*.wav;*.flac;*.aac;*.ogg;*.m4a)\x00*.mp3;*.wav;*.flac;*.aac;*.ogg;*.m4a\x00All Files (*.*)\x00*.*\x00\x00';
      case FileType.media:
        return 'Media (*.png;*.jpg;*.jpeg;*.mp4;*.mkv;*.mp3;*.wav)\x00*.png;*.jpg;*.jpeg;*.mp4;*.mkv;*.mp3;*.wav\x00All Files (*.*)\x00*.*\x00\x00';
      case FileType.any:
        return 'All Files (*.*)\x00*.*\x00\x00';
    }
  }

  static List<String> _openWin32FileDialog({
    String? dialogTitle,
    String? initialDirectory,
    required String filterSpec,
    required bool allowMultiple,
    int? hwndValue,
  }) {
    final comdlg32 = DynamicLibrary.open('comdlg32.dll');
    final getOpenFileNameW = comdlg32
        .lookupFunction<_GetOpenFileNameWNative, _GetOpenFileNameWDart>(
          'GetOpenFileNameW',
        );
    final commDlgExtendedError = comdlg32
        .lookupFunction<
          _CommDlgExtendedErrorNative,
          _CommDlgExtendedErrorDart
        >('CommDlgExtendedError');

    final ofn = calloc<_OpenFileNameW>();
    final fileBuffer = calloc<Uint16>(_maxFileBufferChars);
    final filterPtr = _allocDoubleNullUtf16(filterSpec);
    Pointer<Utf16>? titlePtr;
    Pointer<Utf16>? initialDirPtr;

    try {
      if (dialogTitle != null && dialogTitle.isNotEmpty) {
        titlePtr = dialogTitle.toNativeUtf16();
      }
      if (initialDirectory != null && initialDirectory.isNotEmpty) {
        initialDirPtr = initialDirectory.toNativeUtf16();
      }

      ofn.ref
        ..lStructSize = sizeOf<_OpenFileNameW>()
        ..hwndOwner = hwndValue != null && hwndValue != 0
            ? Pointer<Void>.fromAddress(hwndValue)
            : nullptr
        ..hInstance = nullptr
        ..lpstrFilter = filterPtr
        ..lpstrCustomFilter = nullptr
        ..nMaxCustFilter = 0
        ..nFilterIndex = 1
        ..lpstrFile = fileBuffer.cast<Utf16>()
        ..nMaxFile = _maxFileBufferChars
        ..lpstrFileTitle = nullptr
        ..nMaxFileTitle = 0
        ..lpstrInitialDir = initialDirPtr ?? nullptr
        ..lpstrTitle = titlePtr ?? nullptr
        ..flags =
            _ofnExplorer |
            _ofnFileMustExist |
            _ofnPathMustExist |
            _ofnNoChangeDir |
            (allowMultiple ? _ofnAllowMultiselect : 0)
        ..nFileOffset = 0
        ..nFileExtension = 0
        ..lpstrDefExt = nullptr
        ..lCustData = 0
        ..lpfnHook = nullptr
        ..lpTemplateName = nullptr
        ..pvReserved = nullptr
        ..dwReserved = 0
        ..flagsEx = 0;

      final result = getOpenFileNameW(ofn);
      if (result == 0) {
        final errCode = commDlgExtendedError();
        if (errCode != 0) {
          throw StateError(
            'Windows GetOpenFileNameW failed with CommDlgExtendedError 0x${errCode.toRadixString(16)}',
          );
        }
        return const [];
      }

      return _parseSelectedFiles(fileBuffer, _maxFileBufferChars);
    } finally {
      calloc.free(ofn);
      calloc.free(fileBuffer);
      calloc.free(filterPtr);
      if (titlePtr != null) calloc.free(titlePtr);
      if (initialDirPtr != null) calloc.free(initialDirPtr);
    }
  }

  static Pointer<Utf16> _allocDoubleNullUtf16(String spec) {
    final units = spec.codeUnits;
    final ptr = calloc<Uint16>(units.length + 2);
    final list = ptr.asTypedList(units.length + 2);
    list.setAll(0, units);
    list[units.length] = 0;
    list[units.length + 1] = 0;
    return ptr.cast<Utf16>();
  }

  static List<String> _parseSelectedFiles(
    Pointer<Uint16> buffer,
    int maxLength,
  ) {
    final codeUnits = buffer.asTypedList(maxLength);
    final segments = <String>[];
    var start = 0;
    for (var i = 0; i < maxLength; i++) {
      if (codeUnits[i] == 0) {
        if (i == start) {
          break;
        }
        segments.add(String.fromCharCodes(codeUnits, start, i));
        start = i + 1;
      }
    }

    if (segments.isEmpty) return const [];
    if (segments.length == 1) {
      return [segments.first];
    }

    final directory = segments.first;
    final separator = directory.endsWith('\\') ? '' : '\\';
    return segments
        .skip(1)
        .map((fileName) => '$directory$separator$fileName')
        .toList(growable: false);
  }

  @override
  Future<List<String>> pickFileAndDirectoryPaths({
    String? dialogTitle,
    String? initialDirectory,
    FileType type = FileType.any,
    List<String>? allowedExtensions,
  }) async {
    return [];
  }

  @override
  Future<String?> getDirectoryPath({
    String? dialogTitle,
    String? initialDirectory,
    AndroidOptions androidOptions = const AndroidOptions(),
    WindowsOptions windowsOptions = const FilePickerWindowsOptions(),
    LinuxOptions linuxOptions = const LinuxOptions(),
    WebOptions webOptions = const WebOptions(),
  }) async {
    return null;
  }

  static String buildWin32SaveFilterString(String fileName) {
    final ext = p.extension(fileName).trim().replaceFirst(RegExp(r'^\.+'), '');
    if (ext.isNotEmpty) {
      final upper = ext.toUpperCase();
      return '$upper Files (*.$ext)\x00*.$ext\x00All Files (*.*)\x00*.*\x00\x00';
    }
    return 'All Files (*.*)\x00*.*\x00\x00';
  }

  @override
  Future<Uri?> saveFile({
    required String fileName,
    required Uint8List bytes,
    required String mimeType,
    String? dialogTitle,
    String? initialDirectory,
    Function(FilePickerStatus)? onFileSaving,
    WindowsOptions windowsOptions = const FilePickerWindowsOptions(),
    LinuxOptions linuxOptions = const LinuxOptions(),
    WebOptions webOptions = const WebOptions(),
  }) async {
    if (!Platform.isWindows) {
      return null;
    }

    final hwndValue = windowsOptions is FilePickerWindowsOptions
        ? windowsOptions.parentWindowHandle
        : null;
    final filterSpec = buildWin32SaveFilterString(fileName);
    final rawExt = p.extension(fileName).trim().replaceFirst(
      RegExp(r'^\.+'),
      '',
    );
    final defaultExt = rawExt.isNotEmpty ? rawExt : null;

    final targetPath = await Isolate.run(
      () => _saveWin32FileDialog(
        fileName: fileName,
        dialogTitle: dialogTitle,
        initialDirectory: initialDirectory,
        filterSpec: filterSpec,
        defaultExt: defaultExt,
        hwndValue: hwndValue,
      ),
    );

    if (targetPath == null || targetPath.isEmpty) {
      return null;
    }

    onFileSaving?.call(FilePickerStatus.picking);
    await File(targetPath).writeAsBytes(bytes, flush: true);
    onFileSaving?.call(FilePickerStatus.done);
    return Uri.file(targetPath, windows: true);
  }

  static String? _saveWin32FileDialog({
    required String fileName,
    String? dialogTitle,
    String? initialDirectory,
    required String filterSpec,
    String? defaultExt,
    int? hwndValue,
  }) {
    final comdlg32 = DynamicLibrary.open('comdlg32.dll');
    final getSaveFileNameW = comdlg32
        .lookupFunction<_GetSaveFileNameWNative, _GetSaveFileNameWDart>(
          'GetSaveFileNameW',
        );
    final commDlgExtendedError = comdlg32
        .lookupFunction<
          _CommDlgExtendedErrorNative,
          _CommDlgExtendedErrorDart
        >('CommDlgExtendedError');

    final ofn = calloc<_OpenFileNameW>();
    final fileBuffer = calloc<Uint16>(_maxFileBufferChars);
    final filterPtr = _allocDoubleNullUtf16(filterSpec);
    Pointer<Utf16>? titlePtr;
    Pointer<Utf16>? initialDirPtr;
    Pointer<Utf16>? defExtPtr;

    try {
      final sanitizedName = fileName.trim();
      if (sanitizedName.isNotEmpty) {
        final nameUnits = sanitizedName.codeUnits;
        final copyLen = nameUnits.length.clamp(0, _maxFileBufferChars - 1);
        final list = fileBuffer.asTypedList(_maxFileBufferChars);
        list.setRange(0, copyLen, nameUnits);
        list[copyLen] = 0;
      }
      if (dialogTitle != null && dialogTitle.isNotEmpty) {
        titlePtr = dialogTitle.toNativeUtf16();
      }
      if (initialDirectory != null && initialDirectory.isNotEmpty) {
        initialDirPtr = initialDirectory.toNativeUtf16();
      }
      if (defaultExt != null && defaultExt.isNotEmpty) {
        defExtPtr = defaultExt.toNativeUtf16();
      }

      ofn.ref
        ..lStructSize = sizeOf<_OpenFileNameW>()
        ..hwndOwner = hwndValue != null && hwndValue != 0
            ? Pointer<Void>.fromAddress(hwndValue)
            : nullptr
        ..hInstance = nullptr
        ..lpstrFilter = filterPtr
        ..lpstrCustomFilter = nullptr
        ..nMaxCustFilter = 0
        ..nFilterIndex = 1
        ..lpstrFile = fileBuffer.cast<Utf16>()
        ..nMaxFile = _maxFileBufferChars
        ..lpstrFileTitle = nullptr
        ..nMaxFileTitle = 0
        ..lpstrInitialDir = initialDirPtr ?? nullptr
        ..lpstrTitle = titlePtr ?? nullptr
        ..flags =
            _ofnExplorer |
            _ofnPathMustExist |
            _ofnOverwritePrompt |
            _ofnNoChangeDir
        ..nFileOffset = 0
        ..nFileExtension = 0
        ..lpstrDefExt = defExtPtr ?? nullptr
        ..lCustData = 0
        ..lpfnHook = nullptr
        ..lpTemplateName = nullptr
        ..pvReserved = nullptr
        ..dwReserved = 0
        ..flagsEx = 0;

      final result = getSaveFileNameW(ofn);
      if (result == 0) {
        final errCode = commDlgExtendedError();
        if (errCode != 0) {
          throw StateError(
            'Windows GetSaveFileNameW failed with CommDlgExtendedError 0x${errCode.toRadixString(16)}',
          );
        }
        return null;
      }

      return _parseSelectedFiles(fileBuffer, _maxFileBufferChars).firstOrNull;
    } finally {
      calloc.free(ofn);
      calloc.free(fileBuffer);
      calloc.free(filterPtr);
      if (titlePtr != null) calloc.free(titlePtr);
      if (initialDirPtr != null) calloc.free(initialDirPtr);
      if (defExtPtr != null) calloc.free(defExtPtr);
    }
  }
}

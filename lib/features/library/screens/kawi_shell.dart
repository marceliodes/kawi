import 'package:desktop_drop/desktop_drop.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:phosphoricons_flutter/phosphoricons_flutter.dart';

import '../../../core/theme/reader_theme.dart';
import '../../../core/theme/spacing.dart';
import '../../../core/theme/typography.dart';
import '../../../shared/widgets/keyboard_shortcuts_dialog.dart';
import '../../../shared/widgets/settings_modal.dart';
import '../../reader/models/document_format.dart';
import '../providers/library_provider.dart';
import '../widgets/sidebar_widget.dart';
import 'library_screen.dart';

class KawiShell extends ConsumerStatefulWidget {
  const KawiShell({super.key});

  @override
  ConsumerState<KawiShell> createState() => _KawiShellState();
}

class _KawiShellState extends ConsumerState<KawiShell> {
  bool _isDragging = false;

  @override
  Widget build(BuildContext context) {
    final theme = ReaderTheme.of(context);

    return Focus(
      autofocus: true,
      onKeyEvent: (_, event) => handleKeyboardShortcutsTrigger(context, event),
      child: DropTarget(
      onDragEntered: (_) => setState(() => _isDragging = true),
      onDragExited: (_) => setState(() => _isDragging = false),
      onDragDone: (details) async {
        setState(() => _isDragging = false);
        final paths = details.files.map((f) => f.path);
        final activeFilter = ref.read(libraryFilterProvider);
        final shelfId = activeFilter.category == LibraryFilterCategory.shelf
            ? activeFilter.shelfId
            : null;
        try {
          final service = ref.read(ingestionServiceProvider);
          await service.ingestFiles(paths, shelfId: shelfId);
        } catch (e) {
          if (context.mounted) {
            final msg = e is DocumentImportException
                ? e.message
                : 'Failed to import dropped files: $e';
            ScaffoldMessenger.of(context).showSnackBar(
              SnackBar(content: Text(msg)),
            );
          }
        }
      },
      child: Stack(
        children: [
          LayoutBuilder(
            builder: (context, constraints) {
              final isDesktop = constraints.maxWidth >= 720;

              if (isDesktop) {
                return Scaffold(
                  backgroundColor: theme.bgCanvas,
                  appBar: _buildAppBar(theme),
                  body: const Row(
                    children: [
                      SidebarWidget(),
                      Expanded(child: LibraryScreen()),
                    ],
                  ),
                );
              }

              return Scaffold(
                backgroundColor: theme.bgCanvas,
                appBar: _buildAppBar(theme),
                drawer: const Drawer(child: SidebarWidget()),
                body: const LibraryScreen(),
              );
            },
          ),
          if (_isDragging) _buildDropScrim(theme),
        ],
      ),
      ),
    );
  }

  Widget _buildDropScrim(ReaderThemeData theme) {
    return Positioned.fill(
      child: IgnorePointer(
        child: Container(
          color: theme.bgCanvas.withValues(alpha: 0.88),
          padding: const EdgeInsets.all(Spacing.xl),
          child: CustomPaint(
            painter: _DashedRectPainter(
              color: theme.accent,
              strokeWidth: 2.5,
              gap: 8,
              dash: 12,
              radius: Radii.lg,
            ),
            child: Center(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  PhosphorIcon(
                    PhosphorIconsLight.downloadSimple,
                    size: 64,
                    color: theme.accent,
                  ),
                  const SizedBox(height: Spacing.md),
                  Text(
                    'Drop documents to import',
                    style: AppTypography.largeTitle.copyWith(
                      color: theme.textPrimary,
                    ),
                  ),
                  const SizedBox(height: Spacing.xs),
                  Text(
                    DocumentFormat.supportedFormatsDisplay,
                    style: AppTypography.body.copyWith(
                      color: theme.textMuted,
                      fontWeight: FontWeight.w500,
                    ),
                    textAlign: TextAlign.center,
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  PreferredSizeWidget _buildAppBar(ReaderThemeData theme) {
    return AppBar(
      backgroundColor: theme.bgCanvas,
      surfaceTintColor: Colors.transparent,
      elevation: 0,
      title: Text(
        'Kawi',
        style: AppTypography.headline.copyWith(color: theme.textPrimary),
      ),
      actions: [
        IconButton(
          tooltip: 'Settings',
          icon: PhosphorIcon(
            PhosphorIconsLight.gearSix,
            color: theme.textMuted,
          ),
          onPressed: () => SettingsModal.show(context),
        ),
        const SizedBox(width: Spacing.xs),
      ],
    );
  }
}

class _DashedRectPainter extends CustomPainter {
  const _DashedRectPainter({
    required this.color,
    required this.strokeWidth,
    required this.gap,
    required this.dash,
    required this.radius,
  });

  final Color color;
  final double strokeWidth;
  final double gap;
  final double dash;
  final double radius;

  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint()
      ..color = color
      ..strokeWidth = strokeWidth
      ..style = PaintingStyle.stroke;

    final rrect = RRect.fromRectAndRadius(
      Offset.zero & size,
      Radius.circular(radius),
    );
    final path = Path()..addRRect(rrect);

    final dashPath = Path();
    for (final metric in path.computeMetrics()) {
      var distance = 0.0;
      while (distance < metric.length) {
        final length = (distance + dash <= metric.length)
            ? dash
            : metric.length - distance;
        dashPath.addPath(
          metric.extractPath(distance, distance + length),
          Offset.zero,
        );
        distance += dash + gap;
      }
    }

    canvas.drawPath(dashPath, paint);
  }

  @override
  bool shouldRepaint(_DashedRectPainter oldDelegate) =>
      oldDelegate.color != color ||
      oldDelegate.strokeWidth != strokeWidth ||
      oldDelegate.gap != gap ||
      oldDelegate.dash != dash ||
      oldDelegate.radius != radius;
}

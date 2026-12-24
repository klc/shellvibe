import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shadcn_ui/shadcn_ui.dart';

import '../../../../app/theme/shellvibe_tokens.dart';
import '../../../../app/widgets/adaptive_modal.dart';
import '../../../../app/widgets/shellvibe_ui.dart';
import '../../domain/models/sftp_file_item.dart';
import '../providers/sftp_providers.dart';

class RemoteFileEditorDialog extends ConsumerStatefulWidget {
  final SftpFileItem fileItem;

  /// The terminal tab whose session [fileItem] is on.
  final String? sessionId;

  const RemoteFileEditorDialog({
    super.key,
    required this.fileItem,
    required this.sessionId,
  });

  @override
  ConsumerState<RemoteFileEditorDialog> createState() =>
      _RemoteFileEditorDialogState();
}

class _RemoteFileEditorDialogState
    extends ConsumerState<RemoteFileEditorDialog> {
  late TextEditingController _textController;
  bool _isLoading = true;
  bool _isSaving = false;
  String? _errorMessage;
  bool _isModified = false;

  @override
  void initState() {
    super.initState();
    _textController = TextEditingController();
    _loadFileContent();
  }

  @override
  void dispose() {
    _textController.dispose();
    super.dispose();
  }

  Future<void> _loadFileContent() async {
    setState(() {
      _isLoading = true;
      _errorMessage = null;
    });

    // Check size to prevent memory lock (> 5MB)
    const maxSizeBytes = 5 * 1024 * 1024;
    if (widget.fileItem.size > maxSizeBytes) {
      if (mounted) {
        setState(() {
          _isLoading = false;
          _errorMessage =
              'File is too large to edit directly (${widget.fileItem.formattedSize}). Maximum supported size is 5 MB.';
        });
      }
      return;
    }

    try {
      final content = await ref
          .read(sftpProvider(widget.sessionId).notifier)
          .readRemoteFileContent(widget.fileItem.path);
      if (mounted) {
        _textController.text = content;
        setState(() {
          _isLoading = false;
        });
      }
    } catch (e) {
      if (mounted) {
        setState(() {
          _isLoading = false;
          _errorMessage = 'Failed to load file: $e';
        });
      }
    }
  }

  Future<void> _saveFileContent() async {
    setState(() {
      _isSaving = true;
      _errorMessage = null;
    });

    try {
      await ref
          .read(sftpProvider(widget.sessionId).notifier)
          .saveRemoteFileContent(widget.fileItem.path, _textController.text);
      if (mounted) {
        setState(() {
          _isSaving = false;
          _isModified = false;
        });
        ShadToaster.of(
          context,
        ).show(const ShadToast(title: Text('File saved successfully')));
      }
    } catch (e) {
      if (mounted) {
        setState(() => _isSaving = false);
        ShadToaster.of(context).show(
          ShadToast.destructive(
            title: const Text('Could not save file'),
            description: Text('$e'),
          ),
        );
      }
    }
  }

  Future<bool> _confirmDiscardChanges() async {
    if (!_isModified) return true;
    final result = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => ShadDialog(
        title: const Text('Unsaved Changes'),
        description: const Text(
          'You have unsaved changes. Are you sure you want to discard them?',
        ),
        actions: adaptiveDialogActions(context, [
          ShellVibeButton.secondary(
            label: 'Cancel',
            onPressed: () => Navigator.of(dialogContext).pop(false),
          ),
          ShellVibeButton.danger(
            label: 'Discard',
            onPressed: () => Navigator.of(dialogContext).pop(true),
          ),
        ]),
        actionsAxis: adaptiveDialogActionsAxis(context),
      ),
    );
    return result ?? false;
  }

  Future<void> _handleClose() async {
    final confirm = await _confirmDiscardChanges();
    if (confirm && mounted) {
      setState(() {
        _isModified = false;
      });
      Navigator.of(context).pop();
    }
  }

  @override
  Widget build(BuildContext context) {
    final colorScheme = ShadTheme.of(context).colorScheme;
    final tokens = ShellVibeTokens.resolve(context);
    final mediaQuery = MediaQuery.of(context);
    final availableHeight =
        mediaQuery.size.height - mediaQuery.viewInsets.bottom;
    final dialogWidth = math.min(mediaQuery.size.width * 0.9, 850.0);
    final dialogHeight = math.min(availableHeight * 0.8, 550.0);

    return PopScope(
      canPop: !_isModified,
      onPopInvokedWithResult: (didPop, result) async {
        if (didPop) return;
        final navigator = Navigator.of(context);
        final confirm = await _confirmDiscardChanges();
        if (confirm && mounted) {
          setState(() {
            _isModified = false;
          });
          navigator.pop();
        }
      },
      child: ShadDialog(
        title: Row(
          children: [
            Icon(Icons.edit_note, color: tokens.textMuted),
            const SizedBox(width: 8),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Text(
                        widget.fileItem.name,
                        style: const TextStyle(
                          fontWeight: FontWeight.bold,
                          fontSize: 16,
                        ),
                      ),
                      if (_isModified)
                        Text(
                          ' *',
                          style: TextStyle(
                            color: tokens.warning,
                            fontWeight: FontWeight.bold,
                          ),
                        ),
                    ],
                  ),
                  Text(
                    widget.fileItem.path,
                    style: TextStyle(
                      fontSize: 12,
                      color: colorScheme.mutedForeground,
                    ),
                    overflow: TextOverflow.ellipsis,
                  ),
                ],
              ),
            ),
            const SizedBox(width: 8),
            ShellVibeIconButton(
              icon: LucideIcons.x,
              tooltip: 'Close',
              onPressed: _handleClose,
            ),
          ],
        ),
        actions: [
          ShellVibeButton.secondary(label: 'Cancel', onPressed: _handleClose),
          if (_isSaving)
            const SizedBox(
              width: 20,
              height: 20,
              child: CircularProgressIndicator(strokeWidth: 2),
            )
          else
            ShellVibeButton(
              label: 'Save',
              icon: Icons.save,
              onPressed: _isModified && !_isLoading ? _saveFileContent : null,
            ),
        ],
        child: SizedBox(
          width: dialogWidth,
          height: dialogHeight,
          child: Column(
            children: [
              const SizedBox(height: 12),
              // Body
              if (_isLoading)
                const Expanded(
                  child: Center(
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        CircularProgressIndicator(),
                        SizedBox(height: 16),
                        Text('Reading remote file over SFTP...'),
                      ],
                    ),
                  ),
                )
              else if (_errorMessage != null)
                Expanded(
                  child: Center(
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(
                          Icons.error_outline,
                          color: tokens.danger,
                          size: 48,
                        ),
                        const SizedBox(height: 12),
                        Text(
                          _errorMessage!,
                          style: TextStyle(color: tokens.danger),
                        ),
                        const SizedBox(height: 16),
                        ShellVibeButton(
                          label: 'Retry',
                          onPressed: _loadFileContent,
                        ),
                      ],
                    ),
                  ),
                )
              else
                Expanded(
                  child: Container(
                    decoration: BoxDecoration(
                      color: colorScheme.muted,
                      borderRadius: BorderRadius.circular(6),
                      border: Border.all(color: colorScheme.border),
                    ),
                    child: TextField(
                      controller: _textController,
                      maxLines: null,
                      expands: true,
                      // Config files, not prose: iOS would turn `--flag` into
                      // an em dash and straight quotes into curly ones.
                      autocorrect: false,
                      enableSuggestions: false,
                      smartDashesType: SmartDashesType.disabled,
                      smartQuotesType: SmartQuotesType.disabled,
                      onChanged: (_) {
                        if (!_isModified) {
                          setState(() => _isModified = true);
                        }
                      },
                      style: TextStyle(
                        fontFamily: 'monospace',
                        fontSize: 13,
                        height: 1.4,
                        color: colorScheme.foreground,
                      ),
                      decoration: const InputDecoration(
                        contentPadding: EdgeInsets.all(12),
                        border: InputBorder.none,
                      ),
                    ),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }
}

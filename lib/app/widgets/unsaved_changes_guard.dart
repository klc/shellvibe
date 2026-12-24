import 'package:material_ui/material_ui.dart';
import 'package:shadcn_ui/shadcn_ui.dart';

import 'adaptive_modal.dart';
import 'shellvibe_ui.dart';

/// Wraps an editor shown as a dialog, and asks before a click outside, Escape
/// or back throws away what was typed into it.
///
/// Only dismissals are caught. The dialog's own buttons pop it directly, so
/// Save never asks and neither does Cancel, which says what it does.
class UnsavedChangesGuard extends StatelessWidget {
  /// Asked at the moment of leaving, so the editor need not rebuild for it.
  final bool Function() hasChanges;

  /// A save is under way: the dialog closes itself when it is done.
  final bool busy;
  final Widget child;

  const UnsavedChangesGuard({
    super.key,
    required this.hasChanges,
    this.busy = false,
    required this.child,
  });

  Future<bool> _confirmDiscard(BuildContext context) async {
    final discard = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => ShadDialog.alert(
        title: const Text('Unsaved Changes'),
        description: const Text('Your changes have not been saved.'),
        actions: adaptiveDialogActions(context, [
          ShellVibeButton.secondary(
            label: 'Keep editing',
            onPressed: () => Navigator.of(dialogContext).pop(false),
          ),
          ShellVibeButton.danger(
            key: const Key('discard_changes_button'),
            label: 'Discard',
            onPressed: () => Navigator.of(dialogContext).pop(true),
          ),
        ]),
        actionsAxis: adaptiveDialogActionsAxis(context),
      ),
    );
    return discard ?? false;
  }

  @override
  Widget build(BuildContext context) {
    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (didPop, _) async {
        if (didPop || busy) return;
        if (hasChanges() && !await _confirmDiscard(context)) return;
        if (context.mounted) Navigator.of(context).pop();
      },
      child: child,
    );
  }
}

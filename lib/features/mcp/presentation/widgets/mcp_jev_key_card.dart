import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shadcn_ui/shadcn_ui.dart';

import '../../../../app/theme/shellvibe_tokens.dart';
import '../../../../app/widgets/shellvibe_ui.dart';
import '../../data/jev_risk_scorer.dart';

/// Where the user gives the Jev API key that Auto access needs, and is told
/// what leaves the device once they do.
class McpJevKeyCard extends ConsumerStatefulWidget {
  const McpJevKeyCard({super.key});

  @override
  ConsumerState<McpJevKeyCard> createState() => _McpJevKeyCardState();
}

class _McpJevKeyCardState extends ConsumerState<McpJevKeyCard> {
  final _controller = TextEditingController();
  bool _busy = false;

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  Future<void> _run(Future<String?> Function(JevRiskScorer scorer) task) async {
    setState(() => _busy = true);
    String? error;
    try {
      error = await task(ref.read(jevRiskScorerProvider));
    } on Object catch (e) {
      error = 'Could not change the Jev API key: $e';
    }
    if (!mounted) return;
    ref.invalidate(jevKeySavedProvider);
    setState(() => _busy = false);
    if (error != null) {
      ShadToaster.of(
        context,
      ).show(ShadToast.destructive(description: Text(error)));
    }
  }

  Future<void> _save() => _run((scorer) async {
    final key = _controller.text.trim();
    if (key.isEmpty) return 'Enter a Jev API key.';
    if (!await scorer.saveKey(key)) {
      return 'Jev did not answer with this key. Check the key and your '
          'connection.';
    }
    _controller.clear();
    return null;
  });

  Future<void> _remove() => _run((scorer) async {
    await scorer.removeKey();
    return null;
  });

  @override
  Widget build(BuildContext context) {
    final tokens = ShellVibeTokens.resolve(context);
    final saved = ref.watch(jevKeySavedProvider).value ?? false;
    return ShadCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Text('Auto access'),
          const Divider(),
          const SizedBox(height: 8),
          Text(
            'On hosts set to Auto, TypeSafe\'s Jev rates each command that '
            'would change something. Low-risk ones run, the rest ask you. '
            'This sends the command and its directory to TypeSafe with your '
            'own API key. Commands that look like they contain a password or '
            'token are not sent, and ask you instead.',
            style: Theme.of(
              context,
            ).textTheme.bodySmall?.copyWith(color: tokens.textMuted),
          ),
          const SizedBox(height: 12),
          if (saved)
            ShellVibeButton.secondary(
              key: const Key('mcp_jev_key_remove'),
              label: 'Remove Jev API key',
              icon: LucideIcons.trash2,
              onPressed: _busy ? null : _remove,
            )
          else ...[
            ShadInput(
              key: const Key('mcp_jev_key_field'),
              controller: _controller,
              obscureText: true,
              placeholder: const Text('Jev API key (from console.typesafe.ai)'),
            ),
            const SizedBox(height: 12),
            ShellVibeButton(
              key: const Key('mcp_jev_key_save'),
              label: 'Save key',
              onPressed: _busy ? null : _save,
            ),
          ],
        ],
      ),
    );
  }
}

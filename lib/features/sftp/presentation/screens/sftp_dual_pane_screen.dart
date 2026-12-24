import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

import 'package:dartssh2/dartssh2.dart';
import 'package:desktop_drop/desktop_drop.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path/path.dart' as p;
import 'package:shadcn_ui/shadcn_ui.dart';

import '../../../../app/theme/shellvibe_tokens.dart';
import '../../../../app/widgets/adaptive_modal.dart';
import '../../../../app/widgets/shellvibe_ui.dart';
import '../../../../core/network/ssh_session_manager.dart';
import '../../../terminal/domain/models/terminal_tab_session.dart';
import '../../../terminal/presentation/notifiers/terminal_tabs_notifier.dart';
import '../../domain/models/sftp_file_item.dart';
import '../../domain/models/transfer_item.dart';
import '../providers/sftp_providers.dart';
import '../widgets/file_permissions_dialog.dart';
import '../widgets/remote_file_editor_dialog.dart';
import '../widgets/sftp_transfer_queue_panel.dart';
import '../widgets/sftp_transfer_queue_sheet.dart';

/// Shortest viewport the two-pane layout still fits in.
///
/// A pane owes its header, its path bar and its column header about 120px
/// before the first file row; two of those plus the docked queue and the status
/// bar need this much height to lay out without eating the list entirely.
const double _kDualPaneMinHeight = 480;

class SftpDualPaneScreen extends ConsumerStatefulWidget {
  final String? hostLabel;

  /// Terminal tab whose SSH session this screen transfers files over.
  ///
  /// The screen used to follow whatever tab happened to be active, which left
  /// the user unable to tell which server they were writing to. With a target
  /// pinned, the header names the connection and it cannot drift.
  final String? sessionTabId;

  const SftpDualPaneScreen({super.key, this.hostLabel, this.sessionTabId});

  @override
  ConsumerState<SftpDualPaneScreen> createState() => _SftpDualPaneScreenState();
}

class _SftpDualPaneScreenState extends ConsumerState<SftpDualPaneScreen> {
  final TextEditingController _searchController = TextEditingController();
  int _selectedMobileTab = 0; // 0: Local Workstation, 1: Remote SFTP
  // This subscription is explicitly cancelled in _stopWatchingSession and
  // dispose; the analyzer cannot follow that lifecycle across callbacks.
  // ignore: cancel_subscriptions
  StreamSubscription<SSHClient?>? _sessionSubscription;
  SSHSessionManager? _subscribedSession;
  String? _subscribedTabId;
  int _attachmentGeneration = 0;

  /// The connection an SFTP channel is being opened on. Every terminal-tabs
  /// emission re-runs the sync, and one that restarted the open each time
  /// would never let a slow server finish.
  SSHClient? _openingOn;

  /// The connection opening SFTP failed on; tried again only on Refresh.
  SSHClient? _refusedBy;

  /// The remote side of this screen's own tab, and of no other.
  SftpNotifierProvider get _remote => sftpProvider(widget.sessionTabId);

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _syncActiveSshSession();
    });
  }

  @override
  void didUpdateWidget(SftpDualPaneScreen oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.sessionTabId == widget.sessionTabId) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _syncActiveSshSession();
    });
  }

  /// The tab this screen transfers over; null when [sessionTabId] names no
  /// open tab, which leaves the remote pane disconnected.
  TerminalTabSession? _resolveTargetTab() {
    return ref
        .read(terminalTabsProvider)
        .tabs
        .where((tab) => tab.id == widget.sessionTabId)
        .firstOrNull;
  }

  Future<void> _syncActiveSshSession() async {
    if (!mounted) return;

    final activeTab = _resolveTargetTab();
    final session = activeTab?.sshSessionManager;
    final remote = ref.read(_remote.notifier);
    final sshClient = session?.client;
    if (sshClient != null && identical(sshClient, _openingOn)) return;
    final generation = ++_attachmentGeneration;

    if (activeTab == null ||
        activeTab.sessionType != TerminalSessionType.ssh ||
        session == null) {
      await _stopWatchingSession();
      if (!mounted || generation != _attachmentGeneration) return;
      await remote.setRemoteClient(null);
      return;
    }

    await _watchSession(activeTab.id, session);
    if (!mounted || generation != _attachmentGeneration) return;

    if (!session.isConnected || sshClient == null || sshClient.isClosed) {
      await remote.setRemoteClient(null);
      return;
    }

    // Already attached to this very client: nothing to reopen. Every
    // terminal-tabs emission and every visit to this screen re-runs the sync;
    // reopening here closed the old channel under in-flight transfers.
    if (remote.isAttachedTo(sshClient) || identical(sshClient, _refusedBy)) {
      return;
    }

    _openingOn = sshClient;
    try {
      final client = await openSftpClient(sshClient);
      if (!_isCurrentSession(generation, activeTab.id, session, sshClient)) {
        // Not awaited: a dead link never confirms the close.
        unawaited(client.close().catchError((Object _) {}));
        return;
      }
      _openingOn = null;
      await remote.setRemoteClient(
        client,
        sshClient: sshClient,
        hostLabel: widget.hostLabel ?? activeTab.host?.label ?? activeTab.title,
      );
    } catch (error) {
      if (!_isCurrentSession(generation, activeTab.id, session, sshClient)) {
        return;
      }
      _refusedBy = sshClient;
      await remote.setRemoteClient(null, error: 'Could not open SFTP: $error');
    } finally {
      if (identical(_openingOn, sshClient)) _openingOn = null;
    }
  }

  bool _isCurrentSession(
    int generation,
    String tabId,
    SSHSessionManager session,
    SSHClient sshClient,
  ) {
    final activeTab = _resolveTargetTab();
    return mounted &&
        generation == _attachmentGeneration &&
        activeTab?.id == tabId &&
        identical(activeTab?.sshSessionManager, session) &&
        identical(session.client, sshClient) &&
        session.isConnected &&
        !sshClient.isClosed;
  }

  Future<void> _watchSession(String tabId, SSHSessionManager session) async {
    if (identical(_subscribedSession, session) && _subscribedTabId == tabId) {
      return;
    }
    await _stopWatchingSession();
    if (!mounted) return;
    _subscribedSession = session;
    _subscribedTabId = tabId;
    _sessionSubscription = session.clientChanges.listen((_) {
      unawaited(_syncActiveSshSession());
    });
  }

  Future<void> _stopWatchingSession() async {
    final subscription = _sessionSubscription;
    _sessionSubscription = null;
    _subscribedSession = null;
    _subscribedTabId = null;
    await subscription?.cancel();
  }

  @override
  void dispose() {
    _attachmentGeneration++;
    unawaited(_stopWatchingSession());
    _searchController.dispose();
    super.dispose();
  }

  void _showQueueSheet() {
    showAdaptivePanel<void>(
      context: context,
      isScrollControlled: true,
      transparentSheetBackground: true,
      desktopWidth: 520,
      builder: (_) => const SftpTransferQueueSheet(),
    );
  }

  void _showError(String title, Object detail) {
    ShadToaster.maybeOf(context)?.show(
      ShadToast.destructive(title: Text(title), description: Text('$detail')),
    );
  }

  /// Runs one file operation; a failure is a toast and the listing stays.
  Future<void> _run(String failure, Future<void> Function() operation) async {
    try {
      await operation();
    } catch (error) {
      if (mounted) _showError(failure, error);
    }
  }

  /// Queues an upload of each of [paths] into the folder now open in the
  /// remote pane, asking before one would replace a file that is there.
  Future<void> _upload(List<String> paths) async {
    // Both are fixed here: the loop waits on the server and on the user, who
    // can open another folder in the meantime.
    final notifier = ref.read(_remote.notifier);
    final directory = ref.read(_remote).remotePath;
    for (var i = 0; i < paths.length; i++) {
      final path = paths[i];
      if (FileSystemEntity.isDirectorySync(path)) {
        if (mounted) _showError('Folders cannot be uploaded', p.basename(path));
        continue;
      }
      try {
        if (await notifier.uploadWouldOverwrite(path, directory)) {
          final overwrite = await _confirmOverwrite(
            p.basename(path),
            canSkip: i < paths.length - 1,
          );
          if (overwrite == null) return;
          if (!overwrite) continue;
        }
        if (!mounted) return;
        notifier.uploadLocalItem(path, directory);
      } catch (error) {
        if (!mounted) return;
        _showError('Failed to upload', error);
      }
    }
  }

  Future<void> _download(SftpFileItem item) async {
    final notifier = ref.read(_remote.notifier);
    final directory = ref.read(localFilesProvider).path;
    if (await notifier.downloadWouldOverwrite(item, directory) &&
        await _confirmOverwrite(item.name) != true) {
      return;
    }
    await _run(
      'Failed to download',
      () async => notifier.downloadItem(item, directory),
    );
  }

  /// true to overwrite, false to skip this one, null to stop.
  Future<bool?> _confirmOverwrite(String name, {bool canSkip = false}) async {
    if (!mounted) return null;
    return showDialog<bool>(
      context: context,
      builder: (ctx) => ShadDialog.alert(
        title: Text('Replace $name?'),
        description: const Text(
          'A file with this name is already there. Overwriting replaces it.',
        ),
        actions: adaptiveDialogActions(context, [
          ShellVibeButton.secondary(
            label: 'Cancel',
            onPressed: () => Navigator.of(ctx).pop(),
          ),
          if (canSkip)
            ShellVibeButton.secondary(
              label: 'Skip',
              onPressed: () => Navigator.of(ctx).pop(false),
            ),
          ShellVibeButton.danger(
            buttonKey: const Key('sftp_overwrite_confirm'),
            label: 'Overwrite',
            onPressed: () => Navigator.of(ctx).pop(true),
          ),
        ]),
        actionsAxis: adaptiveDialogActionsAxis(context),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    ref.listen<TerminalTabsState>(terminalTabsProvider, (_, _) {
      unawaited(_syncActiveSshSession());
    });
    final state = ref.watch(_remote);
    final notifier = ref.read(_remote.notifier);
    final tokens = ShellVibeTokens.resolve(context);
    final screenSize = MediaQuery.sizeOf(context);
    // Height matters as much as width here. A phone held sideways clears the
    // width tier, but two panes, a docked queue and a status bar then have to
    // share 393px of height — which is how the panes used to overflow their own
    // column. Either measure being short drops the layout to one pane.
    final isMobile =
        screenSize.width < tokens.breakpointCompact ||
        screenSize.height < _kDualPaneMinHeight;
    final targetTab = ref
        .watch(terminalTabsProvider)
        .tabs
        .where((tab) => tab.id == widget.sessionTabId)
        .firstOrNull;
    final connectionLabel =
        widget.hostLabel ?? targetTab?.host?.label ?? targetTab?.title;
    final targetHost = targetTab?.host;
    final canPop = Navigator.of(context).canPop();

    // Select the count, not the queue: the queue changes with every progress
    // tick, and watching it rebuilt both file panes for each one.
    final queuedCount = ref.watch(
      transferQueueStreamProvider.select(
        (queue) => (queue.value ?? const <TransferItem>[])
            .where((item) => item.status != TransferStatus.completed)
            .length,
      ),
    );

    return Scaffold(
      backgroundColor: Colors.transparent,
      body: Column(
        children: [
          _SftpToolbar(
            title: connectionLabel == null
                ? 'Files'
                : 'Files · $connectionLabel',
            // The old header never said which server was on the far side of
            // the queue; the address is the whole point of this line.
            meta: targetHost != null
                ? '${targetHost.address} · sftp'
                : 'local ↔ remote · sftp',
            queuedCount: queuedCount,
            onBack: canPop ? () => Navigator.of(context).maybePop() : null,
            onShowQueue: _showQueueSheet,
            onRefresh: () {
              ref.read(localFilesProvider.notifier).loadLocalDirectory();
              if (state.remoteClient != null) {
                notifier.loadRemoteDirectory();
              } else {
                _refusedBy = null;
                unawaited(_syncActiveSshSession());
              }
            },
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(12, 8, 12, 8),
            child: ShellVibeSearchField(
              controller: _searchController,
              hintText: 'Filter files in both panes…',
              onChanged: (_) => setState(() {}),
            ),
          ),
          // Responsive Segmented Tab Switcher for Mobile / Narrow screens (< 600px)
          if (isMobile)
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 4),
              child: SizedBox(
                width: double.infinity,
                child: SegmentedButton<int>(
                  segments: [
                    const ButtonSegment<int>(
                      value: 0,
                      label: Text('Local Workstation'),
                      icon: Icon(LucideIcons.laptop, size: 16),
                    ),
                    ButtonSegment<int>(
                      value: 1,
                      label: Text(
                        state.remoteClient != null
                            ? 'Remote SFTP'
                            : 'Remote (Disconnected)',
                        overflow: TextOverflow.ellipsis,
                      ),
                      icon: const Icon(LucideIcons.server, size: 16),
                    ),
                  ],
                  selected: {_selectedMobileTab},
                  onSelectionChanged: (newSelection) {
                    setState(() {
                      _selectedMobileTab = newSelection.first;
                    });
                  },
                ),
              ),
            ),
          // Dual Pane or Responsive Single Pane View
          Expanded(
            child: isMobile
                ? (_selectedMobileTab == 0
                      ? _buildLocalPane()
                      : _buildRemotePane(state, notifier, connectionLabel))
                : Row(
                    children: [
                      Expanded(child: _buildLocalPane()),
                      // (3A also puts a transfer-direction column here; that
                      // needs a multi-select model the app does not have yet,
                      // so per-row upload/download stays the way files move.)
                      SizedBox(width: tokens.panelGap),
                      Expanded(
                        child: _buildRemotePane(
                          state,
                          notifier,
                          connectionLabel,
                        ),
                      ),
                    ],
                  ),
          ),
          // Docked rather than a sheet: progress stays visible while browsing.
          // Narrow screens cannot spare the height and keep the sheet.
          if (!isMobile) ...[
            SizedBox(height: tokens.panelGap),
            const SftpTransferQueuePanel(),
          ],
          _buildStatusBar(context, state),
        ],
      ),
    );
  }

  Widget _buildStatusBar(BuildContext context, SftpState state) {
    final connected = state.remoteClient != null;
    final (active: active, total: total) = ref.watch(
      transferQueueStreamProvider.select((queue) {
        final items = queue.value ?? const <TransferItem>[];
        return (
          active: items
              .where((item) => item.status == TransferStatus.inProgress)
              .length,
          total: items.length,
        );
      }),
    );

    return ShellVibeStatusBar(
      segments: [
        Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            ShellVibeStatusDot(
              state: connected
                  ? ShellVibeDotState.online
                  : ShellVibeDotState.offline,
            ),
            const SizedBox(width: 7),
            Text(connected ? 'remote connected' : 'remote disconnected'),
          ],
        ),
        ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 320),
          child: Text(
            state.remotePath.isEmpty ? '—' : state.remotePath,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
          ),
        ),
        Text('$active transferring'),
        Text('$total in queue'),
      ],
    );
  }

  // No drop target here: a file dropped on the local side has nowhere to go.
  Widget _buildLocalPane() {
    final state = ref.watch(localFilesProvider);
    final notifier = ref.read(localFilesProvider.notifier);
    return _buildPane(
      title: 'Local Workstation',
      path: state.path,
      files: state.files,
      isLoading: state.isLoading,
      error: state.error,
      isLocal: true,
      onNavigateUp: notifier.navigateLocalUp,
      onItemTap: (item) {
        if (item.isDirectory) {
          notifier.loadLocalDirectory(item.path);
        }
      },
      onDelete: (item) => _confirmDelete(
        item,
        (item) =>
            _run('Failed to delete', () => notifier.deleteLocalItem(item)),
      ),
      onUpload: (item) => _upload([item.path]),
    );
  }

  Widget _buildRemotePane(
    SftpState state,
    SftpNotifier notifier,
    String? connectionLabel,
  ) {
    return DropTarget(
      onDragDone: (details) =>
          _upload([for (final file in details.files) file.path]),
      child: _buildPane(
        title: state.remoteClient != null
            ? (connectionLabel == null
                  ? 'Remote SFTP Server'
                  : 'Remote — $connectionLabel')
            : (connectionLabel == null
                  ? 'Remote (Disconnected)'
                  : '$connectionLabel (Disconnected)'),
        path: state.remotePath,
        files: state.remoteFiles,
        isLoading: state.isLoadingRemote,
        error: state.remoteError,
        isLocal: false,
        onNavigateUp: notifier.navigateRemoteUp,
        onItemTap: (item) {
          if (item.isDirectory) {
            notifier.loadRemoteDirectory(item.path);
          } else {
            _openFileEditor(item);
          }
        },
        onDelete: (item) => _confirmDelete(
          item,
          (item) =>
              _run('Failed to delete', () => notifier.deleteRemoteItem(item)),
        ),
        onDownload: _download,
        onEditPermissions: _openPermissionsDialog,
        onEditContent: _openFileEditor,
        onCreateFolder: () => _showCreateDialog(isFolder: true),
        onCreateFile: () => _showCreateDialog(isFolder: false),
        onRename: (item) => _showRenameDialog(item),
      ),
    );
  }

  Widget _buildPane({
    required String title,
    required String path,
    required List<SftpFileItem> files,
    required bool isLoading,
    required String? error,
    required bool isLocal,
    required VoidCallback onNavigateUp,
    required Function(SftpFileItem) onItemTap,
    required Function(SftpFileItem) onDelete,
    Function(SftpFileItem)? onUpload,
    Function(SftpFileItem)? onDownload,
    Function(SftpFileItem)? onEditPermissions,
    Function(SftpFileItem)? onEditContent,
    VoidCallback? onCreateFolder,
    VoidCallback? onCreateFile,
    Function(SftpFileItem)? onRename,
  }) {
    final tokens = ShellVibeTokens.resolve(context);
    final searchQuery = _searchController.text.toLowerCase();
    final filteredFiles = searchQuery.isEmpty
        ? files
        : files
              .where((f) => f.name.toLowerCase().contains(searchQuery))
              .toList();

    // The two panes meet on one hairline: the local pane carries it.
    return ShellVibePanel(
      border: shellvibeEdge(context, top: true, right: isLocal),
      child: Column(
        children: [
          // Pane Header
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 14, 16, 12),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Icon(
                      isLocal ? LucideIcons.monitor : LucideIcons.server,
                      size: 15,
                      color: tokens.textMuted,
                    ),
                    const SizedBox(width: 9),
                    Expanded(
                      child: Text(
                        title,
                        style: TextStyle(
                          fontSize: 13,
                          fontWeight: FontWeight.w600,
                          color: tokens.textPrimary,
                        ),
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                    if (!isLocal && onCreateFolder != null)
                      ShellVibeIconButton(
                        icon: LucideIcons.folderPlus,
                        tooltip: 'New Folder',
                        onPressed: onCreateFolder,
                      ),
                    if (!isLocal && onCreateFile != null)
                      ShellVibeIconButton(
                        icon: LucideIcons.filePlus,
                        tooltip: 'New File',
                        onPressed: onCreateFile,
                      ),
                  ],
                ),
                const SizedBox(height: 9),
                // Path bar. Cut into the panel rather than stacked on it, and
                // the parent-directory control lives inside it because "up" is
                // a move along this path, not a separate tool.
                InkWell(
                  onTap: onNavigateUp,
                  borderRadius: BorderRadius.circular(tokens.radiusMedium),
                  child: Container(
                    height: 34,
                    padding: const EdgeInsets.symmetric(horizontal: 12),
                    decoration: BoxDecoration(
                      color: tokens.textPrimary.withValues(alpha: 0.035),
                      borderRadius: BorderRadius.circular(tokens.radiusMedium),
                      border: Border.all(color: tokens.border),
                    ),
                    child: Row(
                      children: [
                        Tooltip(
                          message: 'Parent Directory',
                          child: Icon(
                            LucideIcons.chevronLeft,
                            size: 14,
                            color: tokens.textMuted,
                          ),
                        ),
                        const SizedBox(width: 8),
                        Expanded(
                          child: Text(
                            path,
                            style: shellvibeMono(
                              context,
                              color: tokens.textSecondary,
                            ),
                            overflow: TextOverflow.ellipsis,
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ],
            ),
          ),
          const _FileColumnHeader(),
          // File Table / List
          Expanded(
            child: isLoading
                ? const Center(child: CircularProgressIndicator())
                : error != null
                ? Center(
                    child: Padding(
                      padding: const EdgeInsets.all(16),
                      child: Text(
                        error,
                        style: TextStyle(color: tokens.danger),
                      ),
                    ),
                  )
                : filteredFiles.isEmpty
                ? Center(
                    child: Text(
                      'Empty Directory',
                      style: TextStyle(color: tokens.textMuted),
                    ),
                  )
                : ListView.builder(
                    padding: const EdgeInsets.fromLTRB(10, 0, 10, 12),
                    itemCount: filteredFiles.length,
                    itemBuilder: (context, index) {
                      final item = filteredFiles[index];
                      return _buildFileItemTile(
                        item: item,
                        isLocal: isLocal,
                        onTap: () => onItemTap(item),
                        onDelete: () => onDelete(item),
                        onUpload: onUpload != null
                            ? () => onUpload(item)
                            : null,
                        onDownload: onDownload != null
                            ? () => onDownload(item)
                            : null,
                        onEditPermissions: onEditPermissions != null
                            ? () => onEditPermissions(item)
                            : null,
                        onEditContent: onEditContent != null
                            ? () => onEditContent(item)
                            : null,
                        onRename: onRename != null
                            ? () => onRename(item)
                            : null,
                      );
                    },
                  ),
          ),
          _PaneFooter(
            summary:
                '${filteredFiles.length} items · '
                '${_formatTotalSize(filteredFiles)}'
                '${searchQuery.isEmpty ? '' : ' · filtered'}',
          ),
        ],
      ),
    );
  }

  /// A modification time in the width a column can spare: the clock for today,
  /// the date for anything older.
  static String _formatModified(DateTime? time) {
    if (time == null) return '—';
    const months = [
      'Jan',
      'Feb',
      'Mar',
      'Apr',
      'May',
      'Jun',
      'Jul',
      'Aug',
      'Sep',
      'Oct',
      'Nov',
      'Dec',
    ];
    final now = DateTime.now();
    final local = time.toLocal();
    if (local.year == now.year &&
        local.month == now.month &&
        local.day == now.day) {
      final hh = local.hour.toString().padLeft(2, '0');
      final mm = local.minute.toString().padLeft(2, '0');
      return '$hh:$mm';
    }
    if (local.year == now.year) {
      return '${local.day} ${months[local.month - 1]}';
    }
    return '${local.day} ${months[local.month - 1]} ${local.year}';
  }

  /// Total bytes of the files in a listing; directories report no size of
  /// their own over SFTP, so they are left out rather than counted as zero.
  static String _formatTotalSize(List<SftpFileItem> files) {
    final total = files
        .where((file) => !file.isDirectory)
        .fold<int>(0, (sum, file) => sum + file.size);
    if (total < 1024) return '$total B';
    if (total < 1024 * 1024) {
      return '${(total / 1024).toStringAsFixed(1)} KB';
    }
    if (total < 1024 * 1024 * 1024) {
      return '${(total / (1024 * 1024)).toStringAsFixed(1)} MB';
    }
    return '${(total / (1024 * 1024 * 1024)).toStringAsFixed(1)} GB';
  }

  Widget _buildFileItemTile({
    required SftpFileItem item,
    required bool isLocal,
    required VoidCallback onTap,
    required VoidCallback onDelete,
    VoidCallback? onUpload,
    VoidCallback? onDownload,
    VoidCallback? onEditPermissions,
    VoidCallback? onEditContent,
    VoidCallback? onRename,
  }) {
    final tokens = ShellVibeTokens.resolve(context);
    IconData iconData;
    Color iconColor;

    // Directories lead in brand and semibold; files are quieter. The type is
    // carried by weight and hue together so the eye can skim for folders.
    if (item.isDirectory) {
      iconData = LucideIcons.folder;
      iconColor = tokens.brand;
    } else if (item.isSymlink) {
      iconData = LucideIcons.link;
      iconColor = tokens.info;
    } else {
      iconData = LucideIcons.file;
      iconColor = tokens.textSubtle;
    }

    // Transfers move single files; folders are not offered them.
    final transfer = item.isDirectory
        ? null
        : (isLocal ? onUpload : onDownload);
    final buttonSide = shellvibeControlHeight(tokens, tokens.controlHeight);

    // The "..." menu leaves out the transfer, which is a button of its own;
    // a right-click or a long press lists every action.
    Future<void> showActions(
      BuildContext anchor, {
      required bool withTransfer,
      Offset? at,
    }) async {
      final chosen = await showAdaptiveActionMenu<VoidCallback>(
        context: anchor,
        globalPosition: at,
        actions: [
          if (withTransfer && transfer != null)
            AdaptiveMenuAction(
              value: transfer,
              icon: isLocal ? LucideIcons.upload : LucideIcons.download,
              label: isLocal ? 'Upload to Remote' : 'Download',
            ),
          if (!isLocal && !item.isDirectory && onEditContent != null)
            AdaptiveMenuAction(
              value: onEditContent,
              icon: LucideIcons.filePenLine,
              label: 'Edit Content',
            ),
          if (!isLocal && onEditPermissions != null)
            AdaptiveMenuAction(
              value: onEditPermissions,
              icon: LucideIcons.shieldCheck,
              label: 'Permissions (chmod)',
            ),
          if (!isLocal && onRename != null)
            AdaptiveMenuAction(
              value: onRename,
              icon: LucideIcons.pencil,
              label: 'Rename',
            ),
          AdaptiveMenuAction(
            value: onDelete,
            icon: LucideIcons.trash2,
            label: 'Delete',
          ),
        ],
      );
      chosen?.call();
    }

    return InkWell(
      onTap: onTap,
      onSecondaryTapDown: (details) => unawaited(
        showActions(context, withTransfer: true, at: details.globalPosition),
      ),
      onLongPress: () => unawaited(showActions(context, withTransfer: true)),
      borderRadius: BorderRadius.circular(7),
      child: Container(
        height: 36,
        padding: const EdgeInsets.symmetric(horizontal: 8),
        child: Row(
          children: [
            SizedBox(
              width: 26,
              child: Icon(iconData, color: iconColor, size: 15),
            ),
            Expanded(
              child: Text(
                item.name,
                style: TextStyle(
                  fontSize: 13,
                  fontWeight: item.isDirectory
                      ? FontWeight.w600
                      : FontWeight.w500,
                  color: item.isDirectory
                      ? tokens.textPrimary
                      : tokens.textSecondary,
                ),
                overflow: TextOverflow.ellipsis,
                maxLines: 1,
              ),
            ),
            SizedBox(
              width: 84,
              child: Text(
                item.isDirectory ? '—' : item.formattedSize,
                textAlign: TextAlign.right,
                style: shellvibeMono(context, size: 11.5),
              ),
            ),
            SizedBox(
              width: 96,
              child: Text(
                _formatModified(item.modifyTime),
                textAlign: TextAlign.right,
                overflow: TextOverflow.ellipsis,
                maxLines: 1,
                style: shellvibeMono(
                  context,
                  size: 11.5,
                  color: tokens.textSubtle,
                ),
              ),
            ),
            // The transfer is the row's main action, so it is always on show;
            // a folder keeps the space empty so the columns stay aligned.
            if (transfer == null)
              SizedBox(width: buttonSide)
            else
              ShellVibeIconButton(
                icon: isLocal ? LucideIcons.upload : LucideIcons.download,
                tooltip: isLocal ? 'Upload to Remote' : 'Download',
                onPressed: transfer,
              ),
            Builder(
              builder: (buttonContext) => ShellVibeIconButton(
                icon: LucideIcons.ellipsis,
                tooltip: 'File actions',
                onPressed: () =>
                    showActions(buttonContext, withTransfer: false),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Future<void> _confirmDelete(
    SftpFileItem item,
    Future<void> Function(SftpFileItem) delete,
  ) async {
    final confirm = await showDialog<bool>(
      context: context,
      builder: (ctx) => ShadDialog.alert(
        title: Text('Delete ${item.name}?'),
        description: item.isDirectory && !item.isSymlink
            ? const Text('This folder and everything in it will be deleted.')
            : null,
        actions: adaptiveDialogActions(context, [
          ShellVibeButton.secondary(
            label: 'Cancel',
            onPressed: () => Navigator.of(ctx).pop(false),
          ),
          ShellVibeButton.danger(
            buttonKey: const Key('sftp_delete_confirm'),
            label: 'Delete',
            onPressed: () => Navigator.of(ctx).pop(true),
          ),
        ]),
        actionsAxis: adaptiveDialogActionsAxis(context),
      ),
    );
    if (confirm != true || !mounted) return;
    await delete(item);
  }

  // The dialogs below act on the session (and, to create, the folder) they
  // were opened for, whatever the screen shows by the time they are answered.

  void _openFileEditor(SftpFileItem item) {
    final sessionId = widget.sessionTabId;
    showDialog(
      context: context,
      builder: (_) =>
          RemoteFileEditorDialog(fileItem: item, sessionId: sessionId),
    );
  }

  void _openPermissionsDialog(SftpFileItem item) async {
    final notifier = ref.read(_remote.notifier);
    final result = await showDialog<FilePermissionsResult>(
      context: context,
      builder: (_) => FilePermissionsDialog(item: item),
    );

    if (result != null) {
      // A blank field keeps the current id; setstat needs both together.
      final uid = result.uid ?? item.ownerId;
      final gid = result.gid ?? item.groupId;
      await _run('Failed to change permissions', () async {
        // Only when asked, and before the mode: chown clears setuid/setgid.
        if (uid != item.ownerId || gid != item.groupId) {
          await notifier.changeRemoteOwner(item, uid: uid, gid: gid);
        }
        await notifier.changeRemotePermissions(item, result.mode);
      });
    }
  }

  void _showCreateDialog({required bool isFolder}) async {
    final notifier = ref.read(_remote.notifier);
    final directory = ref.read(_remote).remotePath;
    final name = await showDialog<String>(
      context: context,
      builder: (ctx) => _TextPromptDialog(
        title: isFolder ? 'Create Remote Directory' : 'Create Remote File',
        placeholder: isFolder ? 'folder_name' : 'filename.txt',
        confirmLabel: 'Create',
      ),
    );

    if (name != null && name.isNotEmpty) {
      if (isFolder) {
        _run(
          'Failed to create folder',
          () => notifier.createRemoteFolder(directory, name),
        );
      } else {
        _run(
          'Failed to create file',
          () => notifier.createRemoteFile(directory, name),
        );
      }
    }
  }

  void _showRenameDialog(SftpFileItem item) async {
    final notifier = ref.read(_remote.notifier);
    final newName = await showDialog<String>(
      context: context,
      builder: (ctx) => _TextPromptDialog(
        title: 'Rename ${item.name}',
        initialText: item.name,
        confirmLabel: 'Rename',
        canConfirm: (text) => text.isNotEmpty && text != item.name,
      ),
    );

    if (newName != null && newName.isNotEmpty && newName != item.name) {
      _run('Failed to rename', () async {
        if (await notifier.renameWouldOverwrite(item, newName) &&
            await _confirmOverwrite(newName) != true) {
          return;
        }
        await notifier.renameRemoteItem(item, newName);
      });
    }
  }
}

/// Single-field text-entry dialog used for create-folder, create-file, and
/// rename prompts.
///
/// Owns its [TextEditingController] itself (created in [initState], disposed
/// in [dispose]) instead of the caller disposing one after `showDialog`
/// returns — the caller's `await` completes as soon as the route is popped,
/// but the dialog widget (and the [ShadInput] holding the controller) stays
/// mounted through its exit transition, so a caller-side dispose can race a
/// still-mounted input and throw.
class _TextPromptDialog extends StatefulWidget {
  final String title;
  final String? placeholder;
  final String? initialText;
  final String confirmLabel;

  /// Whether [text] may be submitted. Defaults to "non-empty" when omitted.
  final bool Function(String text)? canConfirm;

  const _TextPromptDialog({
    required this.title,
    this.placeholder,
    this.initialText,
    required this.confirmLabel,
    this.canConfirm,
  });

  @override
  State<_TextPromptDialog> createState() => _TextPromptDialogState();
}

class _TextPromptDialogState extends State<_TextPromptDialog> {
  late final TextEditingController _controller;

  @override
  void initState() {
    super.initState();
    _controller = TextEditingController(text: widget.initialText);
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  void _submit() {
    final text = _controller.text.trim();
    final canConfirm = widget.canConfirm?.call(text) ?? text.isNotEmpty;
    if (canConfirm) {
      Navigator.of(context).pop(text);
    }
  }

  @override
  Widget build(BuildContext context) {
    final screenWidth = MediaQuery.of(context).size.width;
    final dialogWidth = math.min(screenWidth * 0.9, 450.0);

    return ShadDialog(
      title: Text(widget.title),
      description: SizedBox(
        width: dialogWidth,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const SizedBox(height: 8),
            ShadInput(
              controller: _controller,
              autofocus: true,
              placeholder: widget.placeholder == null
                  ? null
                  : Text(widget.placeholder!),
            ),
          ],
        ),
      ),
      actions: adaptiveDialogActions(context, [
        ShellVibeButton.secondary(
          label: 'Cancel',
          onPressed: () => Navigator.of(context).pop(),
        ),
        ShellVibeButton(label: widget.confirmLabel, onPressed: _submit),
      ]),
      actionsAxis: adaptiveDialogActionsAxis(context),
    );
  }
}

/// The Files module's top strip: what is connected, and the queue.
class _SftpToolbar extends StatelessWidget {
  final String title;
  final String meta;
  final int queuedCount;
  final VoidCallback? onBack;
  final VoidCallback onShowQueue;
  final VoidCallback onRefresh;

  const _SftpToolbar({
    required this.title,
    required this.meta,
    required this.queuedCount,
    required this.onBack,
    required this.onShowQueue,
    required this.onRefresh,
  });

  @override
  Widget build(BuildContext context) {
    final tokens = ShellVibeTokens.resolve(context);
    return Container(
      // A floor, not a fixed height: the title and its mono meta line stack,
      // and at a large system text scale the pair is taller than 52px.
      constraints: const BoxConstraints(minHeight: 52),
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 6),
      decoration: BoxDecoration(
        border: Border(bottom: BorderSide(color: tokens.border)),
      ),
      child: Row(
        children: [
          if (onBack != null) ...[
            ShellVibeIconButton(
              buttonKey: const Key('sftp_back_button'),
              icon: LucideIcons.arrowLeft,
              tooltip: 'Back',
              onPressed: onBack!,
            ),
            const SizedBox(width: 6),
          ],
          Icon(LucideIcons.folderSync, size: 18, color: tokens.textMuted),
          const SizedBox(width: 14),
          Expanded(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  title,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: Theme.of(
                    context,
                  ).textTheme.titleSmall?.copyWith(color: tokens.textPrimary),
                ),
                const SizedBox(height: 2),
                Text(
                  meta,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: shellvibeMono(
                    context,
                    size: 10.5,
                    color: tokens.textSubtle,
                  ),
                ),
              ],
            ),
          ),
          ShellVibeIconButton(
            icon: LucideIcons.refreshCw,
            tooltip: 'Refresh All',
            onPressed: onRefresh,
          ),
          const SizedBox(width: 10),
          // The queue is the one thing on this screen with a running count, so
          // it is the one control that carries a badge instead of an icon.
          Tooltip(
            message: 'Transfer Queue',
            child: InkWell(
              onTap: onShowQueue,
              borderRadius: BorderRadius.circular(tokens.radiusMedium),
              child: Container(
                height: 34,
                padding: const EdgeInsets.symmetric(horizontal: 13),
                decoration: BoxDecoration(
                  borderRadius: BorderRadius.circular(tokens.radiusMedium),
                  border: Border.all(color: tokens.border),
                ),
                child: Row(
                  children: [
                    Icon(
                      LucideIcons.arrowUpDown,
                      size: 15,
                      color: tokens.textMuted,
                    ),
                    const SizedBox(width: 8),
                    Text(
                      'Queue',
                      style: TextStyle(
                        fontSize: 12.5,
                        fontWeight: FontWeight.w500,
                        color: tokens.textSecondary,
                      ),
                    ),
                    if (queuedCount > 0) ...[
                      const SizedBox(width: 8),
                      Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 6,
                          vertical: 1,
                        ),
                        decoration: BoxDecoration(
                          color: tokens.textPrimary.withValues(alpha: 0.09),
                          borderRadius: BorderRadius.circular(5),
                        ),
                        child: Text(
                          '$queuedCount',
                          style: shellvibeMono(
                            context,
                            size: 11,
                            color: tokens.textPrimary,
                          ),
                        ),
                      ),
                    ],
                  ],
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// The mono column ruler above a file list.
class _FileColumnHeader extends StatelessWidget {
  const _FileColumnHeader();

  @override
  Widget build(BuildContext context) {
    final style = TextStyle(
      fontSize: 12,
      color: ShellVibeTokens.resolve(context).textMuted,
    );
    return Padding(
      padding: const EdgeInsets.fromLTRB(18, 0, 18, 8),
      child: Row(
        children: [
          const SizedBox(width: 26),
          Expanded(child: Text('Name', style: style)),
          SizedBox(
            width: 84,
            child: Text('Size', style: style, textAlign: TextAlign.right),
          ),
          SizedBox(
            width: 96,
            child: Text('Modified', style: style, textAlign: TextAlign.right),
          ),
          const SizedBox(width: 40),
        ],
      ),
    );
  }
}

/// The summary strip along the bottom edge of a file pane.
class _PaneFooter extends StatelessWidget {
  final String summary;

  const _PaneFooter({required this.summary});

  @override
  Widget build(BuildContext context) {
    final tokens = ShellVibeTokens.resolve(context);
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
      decoration: BoxDecoration(
        color: tokens.textPrimary.withValues(alpha: 0.02),
        border: Border(
          top: BorderSide(color: tokens.textPrimary.withValues(alpha: 0.05)),
        ),
      ),
      child: Text(
        summary,
        style: shellvibeMono(context, size: 11, color: tokens.textSubtle),
      ),
    );
  }
}

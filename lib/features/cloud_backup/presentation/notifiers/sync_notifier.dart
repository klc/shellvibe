import 'dart:async';
import 'dart:convert';

import 'package:cryptography/cryptography.dart';
import 'package:drift/drift.dart' show TableUpdateQuery;
import 'package:flutter/foundation.dart';
import 'package:riverpod_annotation/riverpod_annotation.dart';
import 'package:uuid/uuid.dart';

import '../../../../app/restored_data.dart';
import '../../../../core/api/api_exception.dart';
import '../../../../core/sync/account_key.dart';
import '../../../../core/sync/backup_envelope.dart';
import '../../../../core/sync/backup_scope_store.dart';
import '../../../../core/sync/sync_engine.dart';
import '../../../../core/sync/sync_journal.dart';
import '../../../../core/sync/sync_row_codec.dart';
import '../../../../shared/database/app_database.dart';
import '../../../../shared/providers/database_providers.dart';
import '../../../account/presentation/notifiers/account_notifier.dart';
import '../../../billing/presentation/notifiers/entitlement_notifier.dart';
import '../../../vault/data/vault_key_service.dart';
import '../../../vault/presentation/notifiers/identities_notifier.dart';
import '../../../vault/presentation/notifiers/vault_notifier.dart';
import '../../../settings/presentation/notifiers/backup_scope_notifier.dart';
import '../../data/account_key_api.dart';
import '../../data/cloud_backup_api.dart';
import '../../data/cloud_backup_store.dart';
import '../../data/sync_operations_api.dart';
import '../../domain/account_key_service.dart';
import '../../domain/sync_join_service.dart';
import '../../domain/sync_snapshot_service.dart';

part 'sync_notifier.g.dart';

/// Why automatic sync is not running.
enum SyncBlocker {
  /// Switched off. The resting state, and the default.
  disabled,

  /// No account on this device. Sync itself is free; it just has nowhere to
  /// sync to without one.
  signedOut,

  /// No passphrase on this device yet.
  notConfigured,

  /// This account holds snapshots, but none covers everything sync carries.
  ///
  /// Starting from one would leave a category missing that nothing later
  /// fills in, so the user is asked for a complete backup instead of being
  /// quietly given part of their data.
  noCompleteGround,

  /// The stored passphrase does not open this account's sync snapshot.
  wrongPassphrase,

  /// The account was set up again from somewhere else, and the key this
  /// device holds is no longer the account's. Typing a passphrase does not
  /// fix that; the device has to be added again.
  accountKeyMismatch,

  /// The account's sync snapshot was sealed with the passphrase, and this
  /// device joined with the account key alone. A device that was already
  /// syncing rewrites it once it runs a build that knows about the key.
  groundNeedsUpdate,

  /// A master password keeps the vault locked, and the passphrase and sync key
  /// are sealed under the vault key. Unlocking it starts sync.
  vaultLocked,

  /// Sync on this device ran under another account. Whether this device's
  /// data goes into the account signed in now is the user's call, so it waits
  /// for [SyncNotifier.joinSignedInAccount].
  accountChanged,
}

/// What automatic sync is doing.
@immutable
final class SyncState {
  final SyncBlocker? blocker;
  final bool running;

  /// When the last pass finished, whether or not it changed anything.
  final DateTime? lastSyncAt;

  /// Operations sent and applied in the last pass.
  final int lastPushed;
  final int lastPulled;

  /// Set when the log no longer reaches this device's cursor, which is asking
  /// for a restore rather than a retry.
  final bool needsSnapshotRestore;

  /// What joining this account did, the one time it ran.
  ///
  /// Kept rather than shown and dropped: the join can finish while the screen
  /// that would have reported it is closed, and "sixty hosts sent, two
  /// arrived" is the sentence that tells the user the switch did something.
  final SyncJoinResult? lastJoin;

  final String? error;

  const SyncState({
    this.blocker = SyncBlocker.disabled,
    this.running = false,
    this.lastSyncAt,
    this.lastPushed = 0,
    this.lastPulled = 0,
    this.needsSnapshotRestore = false,
    this.lastJoin,
    this.error,
  });

  bool get isActive => blocker == null;

  SyncState copyWith({
    SyncBlocker? blocker,
    bool? running,
    DateTime? lastSyncAt,
    int? lastPushed,
    int? lastPulled,
    bool? needsSnapshotRestore,
    SyncJoinResult? lastJoin,
    String? error,
    bool clearBlocker = false,
    bool clearError = false,
  }) => SyncState(
    blocker: clearBlocker ? null : (blocker ?? this.blocker),
    running: running ?? this.running,
    lastSyncAt: lastSyncAt ?? this.lastSyncAt,
    lastPushed: lastPushed ?? this.lastPushed,
    lastPulled: lastPulled ?? this.lastPulled,
    needsSnapshotRestore: needsSnapshotRestore ?? this.needsSnapshotRestore,
    lastJoin: lastJoin ?? this.lastJoin,
    error: clearError ? null : (error ?? this.error),
  );
}

/// Runs automatic sync.
///
/// Rebuilds when the account, the plan's limits or the switch changes, so
/// signing out or turning it off stops it without anything having to listen.
///
/// `keepAlive` because it owns timers: a disposed instance would leave them
/// firing into nothing.
@Riverpod(keepAlive: true)
class SyncNotifier extends _$SyncNotifier {
  SyncEngine? _engine;
  SyncJoinService? _join;
  bool _joinStarted = false;

  /// A pass stopped at a locked vault, and unlocking it should run another
  /// rather than leave it to the next poll.
  bool _heldByVault = false;

  /// This device adopted the account's key over one it had minted itself.
  ///
  /// Set by [_resolveSyncKey]. Everything sent before it was sealed with a key
  /// no other device holds, so the ground is rewritten once the join finishes
  /// rather than only when it looks stale -- that rewrite is the only path
  /// those rows have left.
  bool _reKeyed = false;

  /// Operations turned up that this device's key does not open, and the
  /// account's key has not been read to compare since.
  bool _keyInDoubt = false;

  /// How many the join came across. The pass after it reports them: what the
  /// join read, that pass is not offered again.
  int _unreadableInJoin = 0;

  /// This build already answered an expired cursor by joining again.
  ///
  /// Once: a ground older than the log's retention expires the cursor again
  /// straight after, and answering that with another join downloads it
  /// forever.
  bool _rejoinedAfterExpiry = false;
  SyncSnapshotService? _ground;
  String? _deviceId;
  String? _passphrase;

  /// Set on a device that seals with the account key. The key is read
  /// through it each time something is sealed, together with the account's
  /// record as it stands then.
  AccountKeyService? _accountKeys;
  Uint8List? _syncKey;
  int _maxSizeBytes = 0;
  Timer? _debounce;
  Timer? _periodic;

  /// Set while sync could not start because the server was out of reach, and
  /// builds again when it fires. See [_heldByNetwork].
  Timer? _restart;
  StreamSubscription<void>? _changes;

  /// One pass at a time. Two overlapping passes would push the same
  /// operations twice and race each other's cursor writes.
  ///
  /// Static, not a field: the pass or join an earlier build started is still
  /// running when the next build begins, and nothing about the chain should
  /// depend on which instance holds it.
  static Future<void> _inFlight = Future<void>.value();

  /// Queues [work] behind whatever is running, on any instance.
  ///
  /// The chain itself never fails: a pass that threw is that caller's to
  /// see, not the next pass's to inherit forever.
  static Future<T> _serial<T>(Future<T> Function() work) {
    final run = _inFlight.then((_) => work());
    _inFlight = run.then<void>((_) {}, onError: (_) {});

    return run;
  }

  /// How long to wait after a change before sending.
  ///
  /// The write limit is 30 requests a minute, so a request per keystroke is
  /// not affordable. Waiting also lets the edits of one form collapse into a
  /// single operation per row before anything leaves the device.
  static const Duration debounce = Duration(seconds: 5);

  /// How often to look for what other devices have sent.
  ///
  /// There is no push channel for the operation log, so this is a poll. Five
  /// minutes is the compromise the design note settled on: often enough to
  /// feel automatic, rare enough not to spend the read budget.
  static const Duration pollInterval = Duration(minutes: 5);

  @override
  Future<SyncState> build() async {
    ref.onDispose(_stop);

    final db = ref.watch(appDatabaseProvider);
    final account = await ref.watch(accountProvider.future);

    // The journal is attached whether or not sync is running. A change made
    // while it is switched off still has to be recorded, or switching it on
    // would start from an empty outbox and the edits made in between would
    // never reach any other device -- silently, because nothing fails.
    db.syncJournal = SyncJournal(
      db: db,
      deviceId: account.session?.deviceId ?? 'local',
    );

    // The trash holds the body of every deleted row so a mistaken delete can
    // be taken back, which means a secret stays on disk for the length of the
    // retention window. Nothing else runs the clock down, so without this the
    // window never closes and the promise the delete confirmation makes --
    // thirty days -- is not kept.
    unawaited(db.syncJournal!.purgeTrash());

    final enabled = await ref.watch(autoSyncEnabledProvider.future);
    if (!enabled) {
      _stop();

      return const SyncState(blocker: SyncBlocker.disabled);
    }

    if (!account.isSignedIn) {
      _stop();

      return const SyncState(blocker: SyncBlocker.signedOut);
    }

    // Read for its limits, not for permission: sync is free, and the upload
    // size the server will accept is the one thing here the client cannot
    // know on its own. Only the limit: the entitlement republishes a few
    // times right after sign-in, and each one would otherwise be a rebuild.
    final maxSizeBytes = await ref.watch(
      entitlementProvider.selectAsync(
        (s) => s.entitlement.limits.maxBackupSizeBytes,
      ),
    );

    final store = CloudBackupStore(
      storage: ref.watch(secureStorageServiceProvider),
      vaultKey: ref.watch(vaultKeyServiceProvider).getDek,
    );

    // What sync keeps here belongs to the account it ran under. Carrying on
    // under another would seal the new account's log with the old key and
    // send it the old account's rows, so it stops and asks instead.
    final owner = await store.readSyncAccount();
    final userId = account.session!.userId;
    if (owner == null) {
      // Builds before this one kept no record. The account signed in now is
      // the one the device almost certainly synced with, and asking every
      // existing device would be a question with one answer.
      await store.writeSyncAccount(userId);
    } else if (owner != userId) {
      _stop();

      return const SyncState(blocker: SyncBlocker.accountChanged);
    }

    if (!await store.isConfigured()) {
      _stop();

      return const SyncState(blocker: SyncBlocker.notConfigured);
    }

    // One or the other, and for a while both: a device that has moved to the
    // account key keeps the passphrase until nothing it reads needs it.
    final String? passphrase;
    final bool usesAccountKey;
    try {
      usesAccountKey = await store.readAccountKey() != null;
      passphrase = await store.readPassphrase();
    } on VaultLockedException {
      return _heldByLockedVault();
    }
    final client = ref.watch(accountProvider.notifier).apiClient;

    final accountKeys = usesAccountKey
        ? AccountKeyService(
            store: store,
            api: AccountKeyApi(client: client),
            deviceId: account.session!.deviceId,
            records: AccountKeyRecord(
              crypto: ref.watch(encryptionEngineProvider),
            ),
          )
        : null;

    final ground = SyncSnapshotService.over(
      sync: ref.watch(e2eeCloudSyncServiceProvider),
      newUploadId: const Uuid().v4,
      syncApi: CloudBackupApi(client: client, kind: VaultKind.sync),
      readPendingUploadId: store.readPendingSyncUploadId,
      writePendingUploadId: store.writePendingSyncUploadId,
      readMark: store.readGroundMark,
      writeMark: store.writeGroundMark,
    );

    final Uint8List syncKey;
    try {
      // Every start, before anything else: a device that has finished
      // joining reads its sync key from its own keychain and would otherwise
      // never look at the account again. After the account's encryption is
      // reset it would go on pushing into the new log under the old key.
      //
      // Out of reach says nothing about the key, so it is no reason not to
      // start: the join reads the record again, and nothing is sent until it
      // has. Let through, it left the provider in an error it never came
      // back from, and a device opened offline did not sync until relaunch.
      try {
        await accountKeys?.current();
      } on ApiFailure {
        // Checked by the join.
      }

      syncKey = await _resolveSyncKey(
        store,
        ground,
        db.syncJournal!,
        passphrase,
        accountKeys,
      );
    } on _NoCompleteGround {
      _stop();

      return const SyncState(blocker: SyncBlocker.noCompleteGround);
    } on _OlderFormatGround {
      _stop();

      return const SyncState(blocker: SyncBlocker.groundNeedsUpdate);
    } on BackupEnvelopeException {
      // The account's record is not this device's key.
      _stop();

      return const SyncState(blocker: SyncBlocker.accountKeyMismatch);
    } on _WrongPassphrase {
      _stop();

      return const SyncState(blocker: SyncBlocker.wrongPassphrase);
    } on VaultLockedException {
      return _heldByLockedVault();
    } on ApiFailure {
      return _heldByNetwork();
    }

    _deviceId = account.session!.deviceId;
    _maxSizeBytes = maxSizeBytes;
    _passphrase = passphrase;
    _accountKeys = accountKeys;
    _syncKey = syncKey;
    _ground = ground;

    _engine = SyncEngine(
      db: db,
      journal: db.syncJournal!,
      api: SyncOperationsApi(client: client),
      syncKey: SecretKey(syncKey),
      scope: await ref.watch(backupScopeProvider(BackupTarget.autoSync).future),
      vaultKey: ref.read(vaultKeyServiceProvider).getDek,
    );

    _join = SyncJoinService(
      db: db,
      journal: db.syncJournal!,
      ground: ground,
      engine: _engine!,
    );

    // Ahead of the join and every pass, which queue behind it.
    unawaited(_serial(() => _replayForNewTables(store, db.syncJournal!)));

    _start(db);

    // A pass the vault held back runs again the moment it is unlocked. The
    // error it left says so, and five minutes is a long time for an unlock
    // to look as if it did nothing.
    ref.listen(vaultProvider, (previous, next) {
      final unlocked = next.value?.status == VaultStatus.unlocked;
      final wasUnlocked = previous?.value?.status == VaultStatus.unlocked;
      if (unlocked && !wasUnlocked) _resumeAfterUnlock();
    });

    // Joining comes before anything else, and is safe to run every start: a
    // device that has finished returns at once, and one that was closed
    // halfway through finishes rather than calling itself done.
    //
    // On the event queue, not here: `build`'s own return value is assigned
    // after it completes, so anything published from inside it is overwritten
    // a moment later -- the join's failure included, leaving a sync that
    // reports itself healthy while nothing has happened at all.
    Future(() => unawaited(_startJoinOnce()));

    return const SyncState(blocker: null);
  }

  /// Finds the key every device in this account has to share.
  ///
  /// It cannot be derived or invented. Two devices that each minted their own
  /// would seal operations the other silently skips -- nothing would fail, and
  /// neither would ever see the other's work. So: what the account's ground
  /// carries, or what this device already holds, or -- only for an account
  /// with no ground at all -- a new one.
  ///
  /// The ground comes first, and that order is the whole point. A device that
  /// already holds a key used to stop there, which is exactly how the split
  /// above became permanent: both devices had a key, so neither ever looked
  /// at the other's. The ground is the one authority -- every joining device
  /// starts from it -- so when it carries a different key, this device's is
  /// the one that was wrong.
  ///
  /// The ground is only read while this device has not finished joining.
  /// After that the log itself reports the problem, through
  /// [SyncResult.unreadable], and that is when it is read again; see
  /// [_holdsAnotherKey]. Downloading a snapshot on every start to re-confirm a
  /// key that rarely changes is a request nobody needs.
  Future<Uint8List> _resolveSyncKey(
    CloudBackupStore store,
    SyncSnapshotService ground,
    SyncJournal journal,
    String? passphrase,
    AccountKeyService? accountKeys,
  ) async {
    final stored = await store.readSyncKey();

    if (stored != null && await journal.readJoinState() == SyncJoinState.done) {
      return base64.decode(stored);
    }

    final found = await ground.readGround(
      secret: passphrase,
      accountKey: await accountKeys?.current(),
    );

    if (found.problem == SyncGroundProblem.cannotOpen) {
      throw const _WrongPassphrase();
    }
    if (found.problem == SyncGroundProblem.olderFormat) {
      throw const _OlderFormatGround();
    }
    if (found.problem == SyncGroundProblem.allPartial) {
      throw const _NoCompleteGround();
    }

    final carried = found.ground?.syncKey;
    if (carried != null) {
      // True only when this device held a *different* key: it minted its own
      // before the ground existed. Everything it sent is sealed with a key
      // nobody else has, so the join has to run again and end by rewriting
      // the ground -- which is what carries those rows to the other devices.
      _reKeyed = await store.adoptGroundSyncKey(carried);

      if (_reKeyed) {
        // The repair, and it is durable rather than a flag in memory: the
        // join can fail on the network and this device would otherwise come
        // back believing it had nothing left to send.
        //
        // Its rows went into the log sealed with a key nobody could open, so
        // as far as the account is concerned they were never sent. The join
        // finds that out: it queues every row the ground does not have and
        // takes back only those it can read in the log. It reads the log
        // from the ground on, too: what the other devices sent under the
        // account's key was unreadable here, and the cursor is past it.
        await journal.writeJoinState(SyncJoinState.none);

        _joinStarted = false;
      }

      return Uint8List.fromList(await carried.extractBytes());
    }

    if (stored != null) return base64.decode(stored);

    // An account with no ground, or one whose ground predates the key. This
    // device mints it and the first ground it writes carries it onward.
    return (await store.syncKeyForUpload(autoSyncEnabled: true))!;
  }

  /// Starts sync over under the account signed in now, bringing this device's
  /// data into it. The answer to [SyncBlocker.accountChanged].
  ///
  /// What sync kept for the previous account goes: its key, its cursors, its
  /// outbox and the versions that would make the join skip rows. The join
  /// that follows the rebuild merges this device's data into the new account.
  Future<void> joinSignedInAccount() async {
    final userId = (await ref.read(accountProvider.future)).session?.userId;
    if (userId == null) return;

    final db = ref.read(appDatabaseProvider);
    final store = CloudBackupStore(
      storage: ref.read(secureStorageServiceProvider),
      vaultKey: ref.read(vaultKeyServiceProvider).getDek,
    );

    // Behind any pass an earlier instance still has running, which would
    // otherwise move a cursor this is resetting.
    await _serial(() async {
      await db.syncJournal!.forgetAccount();
      await store.forgetSyncKey();
      // Last: a reset cut short asks again rather than carrying on half done.
      await store.writeSyncAccount(userId);
    });

    ref.invalidateSelf();
  }

  /// Forgets this device's place in the account's sync, keeping the account.
  ///
  /// For a device whose cloud backup setup is removed. Still calling itself
  /// joined, it would never send its rows or start from the new snapshot the
  /// next time it is added -- and after the account's encryption is reset,
  /// the log it holds a place in no longer exists. Adding it again runs the
  /// join instead, which starts from the snapshot and keeps whichever of the
  /// two copies of a row is newer. The versions that say so stay, and so
  /// does what was never sent.
  Future<void> leaveAccount() async {
    final db = ref.read(appDatabaseProvider);
    final journal = db.syncJournal ?? SyncJournal(db: db, deviceId: 'local');
    final store = CloudBackupStore(
      storage: ref.read(secureStorageServiceProvider),
      vaultKey: ref.read(vaultKeyServiceProvider).getDek,
    );

    // Behind any pass still running, which is still sealing with the key.
    await _serial(() async {
      await journal.writeJoinState(SyncJoinState.none);
      await store.forgetSyncKey();
    });

    ref.invalidateSelf();
  }

  /// Pulls the log again from the start when this build syncs a table the
  /// build before it did not.
  ///
  /// That build stepped over the table's operations and moved its cursor past
  /// them, so they would never arrive otherwise. Nothing on the first start of
  /// a build that keeps the record: the one before left none, and this one
  /// syncs no table it did not.
  ///
  /// ponytail: a device that jumps from a build without the record straight
  /// to one with a new table is not replayed; seed a missing record with the
  /// old table list if that matters.
  Future<void> _replayForNewTables(
    CloudBackupStore store,
    SyncJournal journal,
  ) async {
    try {
      final known = await store.readSyncedTypes();
      if (known != null && !known.containsAll(SyncRowCodec.syncableTypes)) {
        await journal.rewindPull();
      }
      // After the rewind: cut short in between, the next start rewinds again.
      await store.writeSyncedTypes(SyncRowCodec.syncableTypes);
    } on Object catch (e) {
      // Tried again on the next start, which reads the same record.
      if (kDebugMode) debugPrint('[Sync] table check skipped: $e');
    }
  }

  /// Runs the join once per build.
  Future<void> _startJoinOnce() async {
    if (_joinStarted || _join == null) return;
    _joinStarted = true;

    await _joinThenSync();
  }

  /// Joins, then runs a first pass.
  Future<void> _joinThenSync() async {
    final join = _join;
    if (join == null) return;

    try {
      final result = await _serial(() async {
        // Queued behind another pass; the provider may have rebuilt by the
        // time its turn comes. `ref.mounted` does not say so -- a rebuild
        // keeps this instance and hands it a new `ref` -- but `_stop()` has
        // run, and the join it captured is no longer this build's.
        if (!ref.mounted || !identical(join, _join)) {
          return const SyncJoinResult();
        }

        return join.join(
          secret: _passphrase,
          accountKey: await _accountKeys?.current(),
          deviceId: _deviceId!,
          maxSizeBytes: _maxSizeBytes,
          syncKey: _syncKey!,
        );
      });
      if (!ref.mounted || !identical(join, _join)) return;

      // Before the verdict: a join the vault stopped after the merge has
      // still written the ground's rows.
      if (result.applied > 0) invalidateRestoredData(ref.invalidate);

      if (!result.succeeded) {
        // Only a refusal that needs the user (no complete ground, a key that
        // does not open it) stays closed; the rest clear on their own, so let
        // the next pass start the join again.
        if (result.problem != SyncJoinProblem.noCompleteGround &&
            result.problem != SyncJoinProblem.cannotOpen) {
          _joinStarted = false;
        }
        if (kDebugMode) {
          debugPrint(
            '[Sync] join refused: ${result.problem} ${result.message}',
          );
        }
        if (result.problem == SyncJoinProblem.otherSyncKey) {
          // Reading the ground again is where this device takes its key.
          ref.invalidateSelf();

          return;
        }
        _publish((s) => s.copyWith(error: result.message));

        return;
      }
      _unreadableInJoin = result.unreadable;

      if (kDebugMode) {
        debugPrint(
          '[Sync] joined: applied=${result.applied} seeded=${result.seeded} '
          'pushed=${result.pushed} firstGround=${result.wroteFirstGround}',
        );
      }

      _publish(
        (s) => s.copyWith(
          lastJoin: result,
          lastSyncAt: DateTime.now(),
          lastPushed: result.pushed,
          lastPulled: result.applied,
        ),
      );
    } on BackupEnvelopeException {
      // The check `build` could not make offline: the account's record is not
      // this device's key. Before anything was sent, as it is there.
      if (!ref.mounted || !identical(join, _join)) return;
      _stop();
      state = const AsyncValue.data(
        SyncState(blocker: SyncBlocker.accountKeyMismatch),
      );

      return;
    } on Object catch (e, stackTrace) {
      if (kDebugMode) {
        debugPrint('[Sync] join failed: $e');
        debugPrintStack(stackTrace: stackTrace);
      }
      _publish((s) => s.copyWith(error: '$e'));
      // Offline or the like: the next pass tries the join again.
      _joinStarted = false;

      return;
    }

    await syncNow(pullFirst: true);

    // The ground and the log have to overlap, and only one device has to keep
    // them that way. A conflict here means another got there first.
    unawaited(_refreshGround(force: _reKeyed));
    _reKeyed = false;
  }

  /// Stops until the vault is unlocked. Watching it is what brings the
  /// rebuild that reads the secrets once they can be opened.
  SyncState _heldByLockedVault() {
    _stop();
    ref.watch(vaultProvider);

    return const SyncState(blocker: SyncBlocker.vaultLocked);
  }

  /// Waits for the server when the account's snapshot has to be read before
  /// sync can start and could not be: this device has not finished joining.
  ///
  /// Builds again on the poll interval, or as soon as something asks for a
  /// pass -- the app coming back to the foreground, or the user.
  SyncState _heldByNetwork() {
    _stop();
    _restart = Timer(pollInterval, ref.invalidateSelf);

    return const SyncState(
      blocker: null,
      error: 'The server could not be reached. Sync starts once it can be.',
    );
  }

  /// Picks up what a locked vault stopped: the join, if that is where it
  /// stopped, or else the pass.
  void _resumeAfterUnlock() {
    if (_join != null && !_joinStarted) {
      unawaited(_startJoinOnce());

      return;
    }
    if (!_heldByVault) return;

    unawaited(syncNow());
  }

  /// Rewrites the ground when it has fallen behind, or when [force] says the
  /// staleness test is beside the point.
  ///
  /// [force] is for the device that just adopted the account's key. Its own
  /// rows went out sealed with a key nobody else holds, so they exist nowhere
  /// another device can read them; a fresh ground, written under the right
  /// key, is what puts them back in reach. The ground may be minutes old and
  /// perfectly fresh by every other measure, which is why the usual test does
  /// not apply.
  Future<void> _refreshGround({bool force = false}) async {
    final ground = _ground;
    if (ground == null) return;

    // A device that has narrowed what it syncs skipped the operations of the
    // categories it left out, so its copy of them is stale. A ground written
    // from it would start every new device with rows long deleted and
    // without the ones added since; another device keeps the ground fresh.
    final writesGround = _engine?.scope.coversSyncGround ?? false;

    try {
      final accountKey = await _accountKeys?.current();

      if (!writesGround) {
        // All it can do is pass the one that is there on under the account
        // key, which a device joining by code needs. See the same step below.
        final secret = _passphrase;
        if (accountKey != null && secret != null) {
          await ground.resealOlderFormat(
            secret: secret,
            accountKey: accountKey,
          );
        }

        return;
      }

      if (force) {
        await ground.write(
          db: ref.read(appDatabaseProvider),
          passphrase: _passphrase,
          accountKey: accountKey,
          deviceId: _deviceId!,
          maxSizeBytes: _maxSizeBytes,
          syncKey: _syncKey!,
        );

        return;
      }

      // A ground sealed with the passphrase is one a device joining by code
      // cannot start from. This device is in sync and holds the key, so it
      // is the one that can put that right.
      if (accountKey != null) {
        await ground.upgradeIfOlderFormat(
          db: ref.read(appDatabaseProvider),
          accountKey: accountKey,
          deviceId: _deviceId!,
          maxSizeBytes: _maxSizeBytes,
          syncKey: _syncKey!,
        );
      }

      await ground.refreshIfStale(
        db: ref.read(appDatabaseProvider),
        passphrase: _passphrase,
        accountKey: accountKey,
        deviceId: _deviceId!,
        maxSizeBytes: _maxSizeBytes,
        syncKey: _syncKey!,
      );
    } on Object catch (e) {
      // Housekeeping. A device that cannot refresh the ground today syncs
      // perfectly well; another one will, and this one tries again next start.
      if (kDebugMode) debugPrint('[Sync] ground refresh skipped: $e');
    }
  }

  /// Runs one pass now.
  ///
  /// [pullFirst] inverts the usual order for a device that is joining: it has
  /// nothing worth sending until it knows what is already there, and sending
  /// first is how a fresh install once wrote its empty database over a good
  /// backup.
  Future<void> syncNow({bool pullFirst = false}) {
    final engine = _engine;
    if (engine == null) {
      if (_restart != null) ref.invalidateSelf();

      return Future.value();
    }
    // A device that has not joined must not sync; try the join first.
    if (_join != null && !_joinStarted) return _startJoinOnce();

    return _serial(() async {
      // Queued behind another pass; the provider may have rebuilt by the
      // time its turn comes. A rebuild keeps this instance, so `ref.mounted`
      // is true again -- but `_stop()` has run, and the engine captured here
      // belongs to the build before: possibly another account's outbox.
      if (!ref.mounted || !identical(engine, _engine)) return;
      // Queued behind a join that failed: nothing has checked the account's
      // key yet, and the next pass starts with the join.
      if (_join != null && !_joinStarted) return;

      _publish((s) => s.copyWith(running: true, clearError: true));
      _heldByVault = false;

      ({int clock, int? seq})? pulledThrough;
      try {
        pulledThrough = await _cursorOf(engine);

        final result = pullFirst
            ? await _pullThenPush(engine)
            : await engine.syncOnce();
        final unreadable = result.unreadable + _unreadableInJoin;
        _unreadableInJoin = 0;

        _keyInDoubt |= unreadable > 0;
        if (_keyInDoubt && await _holdsAnotherKey()) {
          // Durable, like the rest of the repair: the build that follows may
          // be the next launch's.
          await engine.journal.writeJoinState(SyncJoinState.none);
          ref.invalidateSelf();

          return;
        }

        if (result.pulled > 0) {
          // The operations wrote straight to the database, so every list
          // notifier is still holding what it read at startup.
          if (ref.mounted) invalidateRestoredData(ref.invalidate);
        }

        _publish(
          (s) => s.copyWith(
            running: false,
            lastSyncAt: DateTime.now(),
            lastPushed: result.pushed,
            lastPulled: result.pulled,
            needsSnapshotRestore: false,
            // Operations this device could not open. Reported rather than
            // counted and dropped: a device whose key does not match the
            // account's syncs forever without ever seeing anything, and this
            // number is the only place that shows.
            error: unreadable > 0
                ? '$unreadable changes from your other devices could not be '
                      'read on this device: they were written with a sync key '
                      'that is not the account\'s. Update ShellVibe on your '
                      'other devices and open it there to send them again.'
                : null,
          ),
        );
      } on SyncCursorExpired {
        // Not a retry. The operations this device never saw are gone, and the
        // only way forward is the snapshot the server still holds -- which is
        // what joining starts from. The join merges it in, sends what this
        // device has that it lacks, and moves the cursor to its clock.
        if (!_rejoinedAfterExpiry) {
          _rejoinedAfterExpiry = true;
          await engine.journal.writeJoinState(SyncJoinState.none);
          _joinStarted = false;
          _publish((s) => s.copyWith(running: false));
          // Not awaited: the join queues behind this pass.
          unawaited(_startJoinOnce());

          return;
        }
        _publish(
          (s) => s.copyWith(
            running: false,
            needsSnapshotRestore: true,
            error:
                'This device is too far behind to catch up from the change '
                'log. Restore the latest backup to resume.',
          ),
        );
      } on VaultLockedException {
        // Identity secrets move between vault keys on the way out and in,
        // which cannot happen behind a locked vault. Nothing was sent, and
        // nothing is lost: the outbox and the unapplied pages wait. But the
        // pass may have got somewhere first -- pages ahead of the one that
        // needed the vault, or a whole pull ahead of a held-back push -- and
        // those rows are already in the database.
        _heldByVault = true;
        await _invalidateIfPulled(engine, pulledThrough);
        _publish(
          (s) => s.copyWith(
            running: false,
            error:
                'Unlock the vault to sync identity changes. Sync picks up '
                'where it left off once it is unlocked.',
          ),
        );
      } on ApiException catch (e) {
        _publish((s) => s.copyWith(running: false, error: e.message));
      } on Object catch (e) {
        _publish((s) => s.copyWith(running: false, error: '$e'));
      }
    });
  }

  /// Whether the account's ground carries another sync key than this device
  /// seals with.
  ///
  /// The one way two devices that had both finished joining under different
  /// keys ever find out. Asked when the log turns up something unreadable,
  /// and again on later passes until there is an answer.
  Future<bool> _holdsAnotherKey() async {
    try {
      final found = await _ground!.readGround(
        secret: _passphrase,
        accountKey: await _accountKeys?.current(),
      );
      _keyInDoubt = false;
      final carried = await found.ground?.syncKey?.extractBytes();

      return carried != null && !listEquals(carried, _syncKey);
    } on ApiFailure {
      return false;
    }
  }

  Future<({int clock, int? seq})> _cursorOf(SyncEngine engine) async {
    final state = await engine.journal.readState();

    return (clock: state.pulledThroughClock, seq: state.pulledThroughSeq);
  }

  /// Re-reads the lists when a pass that failed had already applied rows.
  ///
  /// The cursor moves only inside the transaction that writes a page, so a
  /// cursor that moved is a page that landed.
  Future<void> _invalidateIfPulled(
    SyncEngine engine,
    ({int clock, int? seq})? before,
  ) async {
    try {
      if (before != null && await _cursorOf(engine) == before) return;
    } on Object {
      // Unknown counts as moved: a needless re-read beats a stale list.
    }

    if (ref.mounted) invalidateRestoredData(ref.invalidate);
  }

  Future<SyncResult> _pullThenPush(SyncEngine engine) async {
    final pulled = await engine.pull();
    final pushed = await engine.push();

    return SyncResult(
      pushed: pushed,
      pulled: pulled.pulled,
      skipped: pulled.skipped,
      repaired: pulled.repaired,
      // Carried, not dropped. This is the pass that runs the moment a join
      // finishes, which is the first and likeliest place a key that does not
      // match the account's shows itself -- and leaving the count behind here
      // reports that device as a clean sync that pulled nothing.
      unreadable: pulled.unreadable,
    );
  }

  void _start(AppDatabase db) {
    // Timers only. This runs right after `build` has constructed the engine
    // and the join service, so tearing those down here would throw away what
    // it was called to start -- which is what it used to do.
    _stopTimers();

    _periodic = Timer.periodic(pollInterval, (_) => syncNow());

    // Every local change lands in the outbox, so watching that table is the
    // one signal that covers every write path without each of them having to
    // remember to announce itself.
    _changes = db
        .tableUpdates(TableUpdateQuery.onTable(db.pendingOperations))
        .listen((_) {
          _debounce?.cancel();
          _debounce = Timer(debounce, syncNow);
        });
  }

  /// Cancels what is scheduled, and leaves the engine alone.
  ///
  /// Split from [_stop] because they answer different questions. Restarting
  /// the timers is not the same as shutting sync down, and a single method
  /// doing both meant every start immediately discarded the engine it was
  /// starting for. Nothing failed: `syncNow` simply returned at its null
  /// check, so the debounce, the poll and the foreground pass all ran and
  /// did nothing, forever.
  void _stopTimers() {
    _debounce?.cancel();
    _periodic?.cancel();
    unawaited(_changes?.cancel());
    _debounce = null;
    _periodic = null;
    _changes = null;
  }

  /// Shuts sync down: nothing scheduled, nothing to run.
  void _stop() {
    _stopTimers();
    _restart?.cancel();
    _restart = null;

    _engine = null;
    _join = null;
    _ground = null;
    _passphrase = null;
    _accountKeys = null;
    _syncKey = null;
    _deviceId = null;
    _joinStarted = false;
    _heldByVault = false;
    _reKeyed = false;
    _keyInDoubt = false;
    _unreadableInJoin = 0;
    _rejoinedAfterExpiry = false;
  }

  /// Drops the update once the provider is disposed: the pass that made it
  /// still finishes, but there is no state left to land on.
  void _publish(SyncState Function(SyncState state) update) {
    if (!ref.mounted) return;
    final current = state.value;
    if (current == null) return;

    state = AsyncValue.data(update(current));
  }
}

/// The account's snapshots are all narrower than sync carries.
final class _NoCompleteGround implements Exception {
  const _NoCompleteGround();
}

/// The stored passphrase does not open the account's ground.
final class _WrongPassphrase implements Exception {
  const _WrongPassphrase();
}

/// The account's ground predates the account key, which is all this device
/// holds.
final class _OlderFormatGround implements Exception {
  const _OlderFormatGround();
}

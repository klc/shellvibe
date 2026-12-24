import 'package:flutter/foundation.dart';

import '../../../core/sync/account_key.dart';
import '../../../core/sync/sync_engine.dart';
import '../../../core/sync/sync_journal.dart';
import '../../../features/vault/data/vault_key_service.dart';
import '../../../shared/database/app_database.dart';
import 'cloud_backup_service.dart';
import 'sync_snapshot_service.dart';

/// Why a join could not be completed.
enum SyncJoinProblem {
  /// The account holds snapshots, but none covers everything automatic sync
  /// carries. Starting from one would leave a category missing that nothing
  /// later fills in, so the user is asked for a complete backup instead.
  noCompleteGround,

  /// The passphrase or recovery code does not open what is stored.
  cannotOpen,

  /// The snapshot was sealed with the passphrase, before the account had a
  /// key, and this device joined with the key alone. Nothing is wrong with
  /// either; a device already in sync has to rewrite the snapshot first.
  olderFormat,

  /// The ground could not be written: too large, refused, or unreachable. The
  /// message says which.
  cannotWriteGround,

  /// The vault is locked, so identity secrets cannot be rewrapped.
  vaultLocked,

  /// The account's snapshot carries another sync key than this device holds.
  /// Not for the user to solve: the device takes the account's key and joins
  /// again.
  otherSyncKey,
}

/// Said wherever a device with only the account key meets an older ground.
const String kSyncGroundOlderFormatMessage =
    'This account\'s sync snapshot was written by an older version of '
    'ShellVibe. Update ShellVibe on a device that is already syncing and '
    'open it there; this device will join once that one has caught up.';

/// What joining did, in the numbers the user is owed.
@immutable
final class SyncJoinResult {
  /// Rows the ground brought to this device.
  final int applied;

  /// Rows this device queued because nothing else had them.
  final int seeded;

  /// Operations actually sent.
  final int pushed;

  /// True when this device wrote the first ground for the account.
  final bool wroteFirstGround;

  /// References cleared because their target is on neither side.
  final int repaired;

  /// Operations in the log this device's sync key does not open. See
  /// [SyncResult.unreadable].
  final int unreadable;

  final SyncJoinProblem? problem;
  final String? message;

  const SyncJoinResult({
    this.applied = 0,
    this.seeded = 0,
    this.pushed = 0,
    this.wroteFirstGround = false,
    this.repaired = 0,
    this.unreadable = 0,
    this.problem,
    this.message,
  });

  /// [applied] is for a join that stopped after the ground was merged in:
  /// those rows are on this device whatever else failed.
  const SyncJoinResult.failed({
    required this.problem,
    required this.message,
    this.applied = 0,
  }) : seeded = 0,
       pushed = 0,
       wroteFirstGround = false,
       repaired = 0,
       unreadable = 0;

  bool get succeeded => problem == null;
}

/// Brings a device into an account's automatic sync.
///
/// The rule the whole thing rests on: **a joining device never replaces what
/// it holds** with something older. It merges the ground in, reads the log
/// from there, sends whatever neither had, and rewrites the ground. There is
/// no step that empties a table, so which device switched sync on first does
/// not decide whose data survives -- a phone with two hosts joining a desktop
/// with sixty ends at sixty-two either way round.
///
/// The log is read before anything is sent, and before the rows that never
/// took part in sync get a clock. On a device that is joining again, the log
/// is where its own last edits are, and those of the devices that carried on
/// without it.
///
/// The worst case is a duplicate row, when the same server was typed by hand
/// on two devices and carries two ids. That is the trade: a visible duplicate
/// the user can delete, rather than an invisible loss they cannot.
final class SyncJoinService {
  final AppDatabase db;
  final SyncJournal journal;
  final SyncSnapshotService ground;
  final SyncEngine engine;

  const SyncJoinService({
    required this.db,
    required this.journal,
    required this.ground,
    required this.engine,
  });

  /// Runs the join, or resumes one that was interrupted.
  ///
  /// Safe to call on every start: a device that has finished returns
  /// immediately, and a device that was closed halfway through picks up where
  /// it stopped. That resumption is the point of storing the state at all --
  /// the alternative is a device that believes it joined while the rows it
  /// never sent sit on its disk, with nothing reporting a problem.
  Future<SyncJoinResult> join({
    String? secret,
    AccountKey? accountKey,
    required String deviceId,
    required int maxSizeBytes,
    required Uint8List syncKey,
  }) async {
    final state = await journal.readJoinState();
    if (state == SyncJoinState.done) return const SyncJoinResult();

    if (state == SyncJoinState.applied) {
      // The ground is already merged in and the rows are already queued. Only
      // the sending half is left.
      return _finish(
        applied: 0,
        repaired: 0,
        secret: secret,
        accountKey: accountKey,
        deviceId: deviceId,
        maxSizeBytes: maxSizeBytes,
        syncKey: syncKey,
      );
    }

    // The ground sets the cursor, wherever this device had got to before. What
    // it already read in between loses to the versions it wrote; what it could
    // not read, or has emptied since, is only there.
    await journal.rewindPull();

    final found = await ground.readGround(
      secret: secret,
      accountKey: accountKey,
    );

    if (found.problem == SyncGroundProblem.cannotOpen) {
      return const SyncJoinResult.failed(
        problem: SyncJoinProblem.cannotOpen,
        message:
            'The passphrase does not open this account\'s sync snapshot. '
            'Use the passphrase from a device that is already syncing.',
      );
    }

    if (found.problem == SyncGroundProblem.olderFormat) {
      return const SyncJoinResult.failed(
        problem: SyncJoinProblem.olderFormat,
        message: kSyncGroundOlderFormatMessage,
      );
    }

    if (found.problem == SyncGroundProblem.allPartial) {
      return const SyncJoinResult.failed(
        problem: SyncJoinProblem.noCompleteGround,
        message:
            'This account has no complete snapshot to start from. Take a full '
            'backup on a device that already has your data, then try again.',
      );
    }

    // The key was settled when this device started, and another device may have
    // written the account's first ground since -- this one's own attempt having
    // failed, or lost the race. Carrying on with the old key would leave two
    // devices that never read a word of each other's.
    final carried = await found.ground?.syncKey?.extractBytes();
    if (carried != null && !listEquals(carried, syncKey)) {
      return const SyncJoinResult.failed(
        problem: SyncJoinProblem.otherSyncKey,
        message: 'Another device set this account up first. Joining it now.',
      );
    }

    if (found.ground == null) {
      // An empty account. This device writes the ground others will start
      // from, and there is nobody to send operations to yet.
      return _writeFirstGround(
        secret: secret,
        accountKey: accountKey,
        deviceId: deviceId,
        maxSizeBytes: maxSizeBytes,
        syncKey: syncKey,
      );
    }

    final int applied;
    final int repaired;

    try {
      // One transaction, deliberately. A crash between merging the ground and
      // noting that it is merged would have the next start do it again, and
      // one the other way round would leave it out.
      final outcome = await db.transaction(() async {
        final result = await ground.apply(
          db: db,
          ground: found.ground!,
          secret: secret,
          accountKey: accountKey,
        );

        await journal.writeJoinState(SyncJoinState.applied);

        return (applied: result.groundRows, repaired: result.repairs.total);
      });

      applied = outcome.applied;
      repaired = outcome.repaired;
    } on VaultLockedException {
      // Identity secrets are rewrapped under this device's key as they land,
      // which cannot happen behind a locked vault. Nothing was written: the
      // importer resolves the key before opening its transaction.
      return const SyncJoinResult.failed(
        problem: SyncJoinProblem.vaultLocked,
        message:
            'Unlock the vault to finish joining sync. Nothing was changed.',
      );
    }

    return _finish(
      applied: applied,
      repaired: repaired,
      secret: secret,
      accountKey: accountKey,
      deviceId: deviceId,
      maxSizeBytes: maxSizeBytes,
      syncKey: syncKey,
    );
  }

  /// Reads the log, sends what the account turns out not to have, then
  /// refreshes the ground.
  Future<SyncJoinResult> _finish({
    required int applied,
    required int repaired,
    String? secret,
    AccountKey? accountKey,
    required String deviceId,
    required int maxSizeBytes,
    required Uint8List syncKey,
  }) async {
    var arrived = applied;
    var unreadable = 0;
    final int seeded;
    final int pushed;
    try {
      try {
        // All of it, however many pages. A row given a clock before the log
        // is read to its end is ordered after edits this device has not seen,
        // and overrules them.
        final pulled = await engine.pull(maxPages: 1 << 30);
        arrived += pulled.pulled;
        unreadable = pulled.unreadable;
      } on SyncCursorExpired {
        // The ground is older than what the log still holds. There is nothing
        // more to read; the first pass says so to the user.
      }

      seeded = await db.transaction(() async {
        await journal.seedUnversioned();
        await journal.claimPending();

        return (await journal.pending()).length;
      });
      pushed = await engine.push();
    } on VaultLockedException {
      // Identity secrets go out under the sync key, and reaching them takes
      // the vault key. The state stays at `applied`, so unlocking resumes
      // from here with the queue intact: the engine sends all of it or none.
      return SyncJoinResult.failed(
        problem: SyncJoinProblem.vaultLocked,
        message:
            'Unlock the vault to finish joining sync. What the snapshot '
            'brought is already on this device; your own changes go out '
            'once it is unlocked.',
        applied: arrived,
      );
    }

    // The ground is still the one this device started from, and it does not
    // mention any of the rows just sent. Left alone, it stays the starting
    // point until the log is pruned past it -- and then a third device
    // restores it, misses everything this device contributed, and is not told.
    //
    // A conflict here means another device refreshed it first, which is the
    // same outcome. Never forced: overwriting a ground another device just
    // wrote is the one move that can lose data.
    //
    // Not from a device that has narrowed what it syncs. It skipped the
    // operations of the categories it left out, so its copy of them is stale
    // -- deleted rows still there, new ones missing -- and a ground written
    // from it starts every new device that way.
    if (seeded > 0 && engine.scope.coversSyncGround) {
      await ground.write(
        db: db,
        passphrase: secret,
        accountKey: accountKey,
        deviceId: deviceId,
        maxSizeBytes: maxSizeBytes,
        syncKey: syncKey,
      );
    }

    await journal.writeJoinState(SyncJoinState.done);

    return SyncJoinResult(
      applied: arrived,
      seeded: seeded,
      pushed: pushed,
      repaired: repaired,
      unreadable: unreadable,
    );
  }

  Future<SyncJoinResult> _writeFirstGround({
    String? secret,
    AccountKey? accountKey,
    required String deviceId,
    required int maxSizeBytes,
    required Uint8List syncKey,
  }) async {
    // Versions, but nothing queued: the rows are about to be in the ground
    // every other device will start from, so sending them would tell nobody
    // anything. The versions still matter -- a row standing at no clock loses
    // to any operation that mentions it, however old.
    //
    // Before the ground is written, so that it carries them. Stamped after,
    // the rows stood higher here than anywhere else, and the first edits made
    // on another device lost to them on this one.
    final stamped = await db.transaction(
      () => journal.seedUnversioned(queue: false),
    );

    final written = await ground.write(
      db: db,
      passphrase: secret,
      accountKey: accountKey,
      deviceId: deviceId,
      maxSizeBytes: maxSizeBytes,
      syncKey: syncKey,
      first: true,
    );

    if (written.failure == CloudBackupFailure.conflict) {
      // Another device got there first. Its ground is the account's, and this
      // device joins it like any other -- under its key, if they differ.
      final theirs = await ground.readGround(
        secret: secret,
        accountKey: accountKey,
      );
      if (theirs.problem != SyncGroundProblem.none) {
        return join(
          secret: secret,
          accountKey: accountKey,
          deviceId: deviceId,
          maxSizeBytes: maxSizeBytes,
          syncKey: syncKey,
        );
      }
    }

    if (!written.succeeded) {
      return SyncJoinResult.failed(
        problem: SyncJoinProblem.cannotWriteGround,
        message: written.message ?? 'The sync snapshot could not be written.',
      );
    }

    await journal.writeJoinState(SyncJoinState.done);

    return SyncJoinResult(seeded: stamped, wroteFirstGround: true);
  }
}

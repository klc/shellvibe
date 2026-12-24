import 'dart:convert';

import 'package:cryptography/cryptography.dart';

import 'package:flutter/foundation.dart';

import '../../../core/sync/account_key.dart';
import '../../../core/sync/e2ee_cloud_sync_service.dart';
import '../../../shared/database/app_database.dart';
import '../data/cloud_backup_api.dart';
import 'cloud_backup_service.dart';

/// A cold-start ground that was found and opened.
@immutable
final class SyncGround {
  /// The revision it was read from.
  final int revision;

  /// The device that wrote it, which breaks clock ties on the rows it
  /// restores.
  final String deviceId;

  /// The clock the snapshot was taken at, or null for one written before the
  /// clock was recorded.
  final int? syncClock;

  /// The sealed envelope, to hand to the importer.
  final String ciphertext;

  /// The vault's sync key, carried by the snapshot.
  ///
  /// This is where a device learns it. It cannot be derived or invented --
  /// every device has to hold the same one, and two devices that each minted
  /// their own would seal operations the other silently skips.
  final SecretKey? syncKey;

  const SyncGround({
    required this.revision,
    required this.deviceId,
    required this.syncClock,
    required this.ciphertext,
    this.syncKey,
  });
}

/// Why no ground could be read.
enum SyncGroundProblem {
  /// The sync vault is empty. The first device to switch sync on writes one.
  none,

  /// Revisions exist, but none of them carries everything automatic sync
  /// carries -- so starting from one would leave a category missing with
  /// nothing left to fill it in from.
  allPartial,

  /// The passphrase or recovery code does not open what is stored.
  cannotOpen,

  /// What is stored was sealed with the passphrase, before the account had a
  /// key, and this device holds only the key. A device that was already
  /// syncing rewrites it as soon as it runs a build that knows about the key.
  olderFormat,
}

/// How far the log may run past the ground before it is rewritten.
///
/// The ground and the log have to overlap. The server keeps operations for
/// ninety days, so a ground older than that window is one no device can bridge
/// to: it restores, then asks for operations that were pruned, and the gap
/// between them is data that is simply missing -- silently, because nothing in
/// that sequence fails.
///
/// Five hundred is a starting point rather than a measurement, chosen to be
/// far below what ninety days of operations comes to while still rare enough
/// that refreshing does not become a habit. `docs/sync_v3_plan.md` 12 keeps
/// this open.
const int kSyncGroundStaleOps = 500;

/// How old the ground may get before it is rewritten, whatever the log did.
///
/// A quiet account produces few operations, so the clock test alone would let
/// a ground sit until it fell out of the retention window without ever looking
/// stale.
const Duration kSyncGroundMaxAge = Duration(days: 7);

/// Reads and writes the vault automatic sync starts a new device from.
///
/// Separate from [CloudBackupService] in intent, not in machinery: it drives
/// one, pointed at the sync vault. Upload ids, size limits, conflict mapping
/// and checksum verification are the same problems with the same answers, and
/// a second implementation of them would be a second set of bugs.
///
/// What this class adds is the rules that make a snapshot a *ground*: it is
/// always written with [BackupScope.syncGround], it always carries the sync
/// key and the clock, and a revision that does not cover that scope is not
/// accepted as a starting point.
final class SyncSnapshotService {
  final CloudBackupService backups;

  /// Which ground this device last wrote or started from.
  ///
  /// Injected rather than read here: this class owns the rules about grounds,
  /// not where a device keeps its notes.
  final Future<({int revision, int clock})?> Function() readMark;
  final Future<void> Function({required int revision, required int clock})
  writeMark;

  const SyncSnapshotService({
    required this.backups,
    required this.readMark,
    required this.writeMark,
  });

  /// A service pointed at the sync vault.
  ///
  /// [readPendingUploadId] and [writePendingUploadId] must be a *different*
  /// pair from the backup vault's. One shared key would let a retry of a
  /// backup upload be answered with the sync vault's stored revision.
  factory SyncSnapshotService.over({
    required E2EECloudSyncService sync,
    required String Function() newUploadId,
    required VaultTransport syncApi,
    required Future<String?> Function() readPendingUploadId,
    required Future<void> Function(String? uploadId) writePendingUploadId,
    required Future<({int revision, int clock})?> Function() readMark,
    required Future<void> Function({required int revision, required int clock})
    writeMark,
  }) => SyncSnapshotService(
    backups: CloudBackupService(
      api: syncApi,
      sync: sync,
      readPendingUploadId: readPendingUploadId,
      writePendingUploadId: writePendingUploadId,
      newUploadId: newUploadId,
    ),
    readMark: readMark,
    writeMark: writeMark,
  );

  Future<VaultHead> head() => backups.head();

  /// Writes this device's database as the ground others start from.
  ///
  /// Always the full sync scope, whatever this device has narrowed its own
  /// syncing to: a device that syncs only hosts still holds the rest, and a
  /// ground missing a category is one that no later snapshot or operation
  /// will fill in.
  ///
  /// [first] is for an account that has none. Another device writing its own
  /// meanwhile comes back as a conflict rather than being written over: the
  /// two devices would hold different sync keys, and the one written over
  /// could never be read again.
  Future<CloudBackupUploadResult> write({
    required AppDatabase db,
    String? passphrase,
    AccountKey? accountKey,
    required String deviceId,
    required int maxSizeBytes,
    required Uint8List syncKey,
    bool force = false,
    bool first = false,
  }) async {
    final state = await db.syncJournal?.readState();
    final clock = state?.lastSeenClock ?? 0;

    final result = await backups.upload(
      db: db,
      passphrase: passphrase,
      accountKey: accountKey,
      deviceId: deviceId,
      maxSizeBytes: maxSizeBytes,
      expectedRevision: first ? 0 : null,
      force: force,
      scope: BackupScope.syncGround,
      syncKey: syncKey,
      syncClock: clock,
    );

    if (result.succeeded) {
      await writeMark(revision: result.revision!, clock: clock);
    }

    return result;
  }

  /// Rewrites the ground when it has fallen too far behind the log.
  ///
  /// The two have to overlap. A device restores the ground and then asks for
  /// operations from the clock it recorded; if those were pruned, what sits
  /// between them is data no device can reach -- and nothing in that sequence
  /// fails, so nobody finds out.
  ///
  /// Only one device has to do this, so a conflict is success by another
  /// route: it means another device rewrote it first. Never forced --
  /// overwriting a ground another device has just written is the one move here
  /// that loses data.
  ///
  /// Returns true when this device wrote a new one.
  Future<bool> refreshIfStale({
    required AppDatabase db,
    String? passphrase,
    AccountKey? accountKey,
    required String deviceId,
    required int maxSizeBytes,
    required Uint8List syncKey,
  }) async {
    final current = await head();

    // Nothing to refresh. The account has no ground, which is the joining
    // path's problem and not this one's.
    if (current.isEmpty) return false;

    final mark = await readMark();
    final at = DateTime.now();

    final tooOld =
        current.updatedAt != null &&
        at.difference(current.updatedAt!) > kSyncGroundMaxAge;

    var driftedTooFar = false;
    if (mark != null && mark.revision == current.currentRevision) {
      final state = await db.syncJournal?.readState();
      driftedTooFar =
          (state?.lastSeenClock ?? 0) - mark.clock > kSyncGroundStaleOps;
    }

    // A revision this device does not recognise means another one rewrote the
    // ground, and only it knows the clock that went in. Age still applies --
    // it comes from the server and every device reads the same number.
    if (!tooOld && !driftedTooFar) return false;

    final written = await write(
      db: db,
      passphrase: passphrase,
      accountKey: accountKey,
      deviceId: deviceId,
      maxSizeBytes: maxSizeBytes,
      syncKey: syncKey,
    );

    return written.succeeded;
  }

  /// Rewrites a ground that was sealed with the passphrase, once this device
  /// seals with the account key.
  ///
  /// A device that joins by scanning a code holds the key and nothing else,
  /// so a ground from before the key existed is one it cannot start from.
  /// Any device that is already in sync can replace it, and the first one to
  /// notice does. A conflict means another device got there first.
  ///
  /// Returns true when the newest ground is one the account key opens.
  Future<bool> upgradeIfOlderFormat({
    required AppDatabase db,
    required AccountKey accountKey,
    required String deviceId,
    required int maxSizeBytes,
    required Uint8List syncKey,
  }) async {
    final revisions = await backups.revisions();
    if (revisions.isEmpty ||
        BackupEnvelope.opensWithAccountKey(revisions.first.schemaVersion)) {
      return true;
    }

    final written = await write(
      db: db,
      accountKey: accountKey,
      deviceId: deviceId,
      maxSizeBytes: maxSizeBytes,
      syncKey: syncKey,
    );

    return written.succeeded;
  }

  /// Seals the newest ground again under the account key, contents untouched.
  ///
  /// For a device that syncs only part of what a ground carries. It cannot
  /// write one from its own rows -- its copy of what it leaves out is stale
  /// -- but it can open the one that is there, and as the account's only
  /// device it is the only one that can. Left as it was, no device joining
  /// by code could ever start.
  Future<void> resealOlderFormat({
    required String secret,
    required AccountKey accountKey,
  }) async {
    final revisions = await backups.revisions();
    if (revisions.isEmpty ||
        BackupEnvelope.opensWithAccountKey(revisions.first.schemaVersion)) {
      return;
    }

    final newest = revisions.first;
    final opened = await backups.canOpen(
      revision: newest.revision,
      secret: secret,
    );
    final dek = opened?.backupDek;
    final syncKey = opened?.syncKey;
    if (opened == null || dek == null || syncKey == null) return;

    final envelope = await backups.sync.envelope.sealWithAccountKey(
      payloadJson: opened.payloadJson,
      dek: dek,
      accountKey: accountKey.bytes,
      keyRecord: accountKey.record,
      syncKey: Uint8List.fromList(await syncKey.extractBytes()),
    );
    final digest = await Sha256().hash(utf8.encode(envelope));

    // On top of the one it was made from: another device that wrote a newer
    // one meanwhile is refused as a conflict, and its ground stands.
    await backups.api.upload(
      baseRevision: newest.revision,
      uploadId: backups.newUploadId(),
      // The device that wrote the rows, not this one. It breaks clock ties
      // on them.
      deviceId: newest.deviceId,
      schemaVersion: BackupEnvelope.versionOf(envelope),
      encryptionVersion: kEncryptionVersion,
      ciphertext: envelope,
      ciphertextSha256: digest.bytes
          .map((b) => b.toRadixString(16).padLeft(2, '0'))
          .join(),
    );
  }

  /// The newest revision that covers the whole sync scope.
  ///
  /// Walks back rather than trusting the head. Every revision this service
  /// writes is complete, but the vault is addressable by any client and a
  /// partial one would otherwise become the ground a device starts from --
  /// which fails at restore time, on the device that can least afford it.
  ///
  /// Returns null and a [SyncGroundProblem] when there is nothing usable.
  ///
  /// [accountKey] opens what was sealed with it; [secret] opens everything
  /// else, when this device still has one. A device with only the key passes
  /// over older revisions and says so, rather than calling them unopenable.
  Future<({SyncGround? ground, SyncGroundProblem? problem})> readGround({
    String? secret,
    AccountKey? accountKey,
  }) async {
    final revisions = await backups.revisions();
    if (revisions.isEmpty) {
      return (ground: null, problem: SyncGroundProblem.none);
    }

    var sawSomethingUnopenable = false;
    var sawOlderFormat = false;

    for (final revision in revisions) {
      if (secret == null &&
          !BackupEnvelope.opensWithAccountKey(revision.schemaVersion)) {
        sawOlderFormat = true;
        continue;
      }

      final opened = await backups.canOpen(
        revision: revision.revision,
        secret: secret,
        accountKey: accountKey,
      );

      if (opened == null) {
        sawSomethingUnopenable = true;
        continue;
      }

      final payload = jsonDecode(opened.payloadJson) as Map<String, dynamic>;
      final included = BackupScope.fromManifest(payload['included']);
      if (!included.coversSyncGround) continue;

      // Downloaded twice: once to decide, once to restore. The alternative is
      // holding every candidate's ciphertext in memory while walking back, and
      // a revision is up to the plan's whole size limit.
      final stored = await backups.api.revision(revision.revision);
      final ciphertext = stored.ciphertext;
      if (ciphertext == null || ciphertext.isEmpty) continue;

      // The wrapped key sits outside the authenticated part, so it can be
      // stripped; the clock is inside and only written together with it.
      if (payload['sync_clock'] != null && opened.syncKey == null) {
        sawSomethingUnopenable = true;
        continue;
      }

      return (
        ground: SyncGround(
          revision: revision.revision,
          deviceId: revision.deviceId,
          syncClock: payload['sync_clock'] as int?,
          ciphertext: ciphertext,
          syncKey: opened.syncKey,
        ),
        problem: null,
      );
    }

    return (
      ground: null,
      problem: sawSomethingUnopenable
          ? SyncGroundProblem.cannotOpen
          : sawOlderFormat
          ? SyncGroundProblem.olderFormat
          : SyncGroundProblem.allPartial,
    );
  }

  /// Applies [ground] to [db].
  ///
  /// Merges: rows this device already holds survive a ground that does not
  /// mention them, and so does an edit newer than the ground's. That is what
  /// makes the order two devices switch sync on in stop mattering. A row goes
  /// only when the ground records that it was deleted after its last change
  /// here.
  Future<BackupImportResult> apply({
    required AppDatabase db,
    required SyncGround ground,
    String? secret,
    AccountKey? accountKey,
  }) async {
    final result = await backups.sync.importEncryptedBackup(
      backupPackageJson: ground.ciphertext,
      db: db,
      masterPassword: secret,
      accountKey: accountKey,
      snapshotDeviceId: ground.deviceId,
      allowed: BackupScope.syncGround,
      asGround: true,
    );

    // This device now stands on this ground, so staleness is measured from
    // here rather than from whatever it last wrote itself.
    await writeMark(revision: ground.revision, clock: ground.syncClock ?? 0);

    return result;
  }
}

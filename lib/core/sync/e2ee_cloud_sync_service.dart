import 'dart:convert';

import 'package:cryptography/cryptography.dart';
import 'package:drift/drift.dart';

import '../../features/vault/data/vault_key_service.dart';
import '../../shared/database/app_database.dart';
import '../../shared/database/tables.dart' show hostGroupMemberId;
import '../crypto/encryption_engine.dart';
import 'account_key.dart';
import 'backup_envelope.dart';
import 'backup_scope.dart';
import 'sync_journal.dart';
import 'sync_row_codec.dart';
import 'sync_row_writer.dart';

export 'backup_envelope.dart'
    show
        BackupEnvelope,
        BackupEnvelopeException,
        BackupUnlockMethod,
        OpenedBackup,
        kBackupSchemaVersion,
        kBackupSchemaVersionWithoutSyncKey;
export 'backup_scope.dart';

/// Outcome of [E2EECloudSyncService.importEncryptedBackup].
class BackupImportResult {
  /// True when identity secrets were re-encrypted under this device's vault key
  /// and are therefore usable. False for legacy v1 backups.
  final bool secretsRecovered;

  /// Human-readable warning to surface, or null when the import was complete.
  final String? warning;

  /// Which secret opened the envelope. Always
  /// [BackupUnlockMethod.passphrase] for a v1 or v2 backup, which has no
  /// recovery path.
  final BackupUnlockMethod unlockedWith;

  /// Envelope version that was read.
  final int schemaVersion;

  /// What the backup carried. A backup written before scopes existed reports
  /// [BackupScope.full], which is what it was.
  final BackupScope included;

  /// References that could not be resolved and what was done about them.
  final BackupRepairReport repairs;

  /// App settings from the backup, or null when it carried none.
  ///
  /// Returned rather than applied: this service owns the database, and the
  /// settings blob lives in secure storage behind a repository it does not
  /// know about.
  final Map<String, dynamic>? settings;

  /// The vault's sync key, when the envelope carried one (v4).
  ///
  /// Held in memory by the caller and never written to disk: it is recovered
  /// by opening the newest envelope, which is why automatic sync requires at
  /// least one backup to exist.
  final SecretKey? syncKey;

  /// The Lamport clock the snapshot was taken at, when it recorded one.
  ///
  /// A device restoring from a snapshot resumes pulling operations from here
  /// rather than from the beginning of the log.
  final int? syncClock;

  /// Rows written because the snapshot was newer than what was here. Counted
  /// only for a sync ground; see `asGround` on the import.
  final int groundRows;

  const BackupImportResult({
    required this.secretsRecovered,
    this.warning,
    this.unlockedWith = BackupUnlockMethod.passphrase,
    this.schemaVersion = kBackupSchemaVersion,
    this.included = BackupScope.full,
    this.repairs = const BackupRepairReport(),
    this.settings,
    this.syncKey,
    this.syncClock,
    this.groundRows = 0,
  });
}

/// What a restore had to repair to fit the rows it was given.
///
/// Every number here is a thing the user should be told: a host restored
/// without its credentials still looks restored, and silence about that is how
/// "the sync broke my keys" reports start.
class BackupRepairReport {
  /// Hosts written with `identity_id` cleared, because the identity was not in
  /// the backup and is not on this device.
  final int hostsWithoutIdentity;

  /// Hosts whose jump host never arrived.
  final int hostsWithoutJumpHost;

  /// Host groups whose parent never arrived.
  final int groupsWithoutParent;

  /// Port forward rules dropped: `host_id` is NOT NULL.
  final int skippedPortForwards;

  /// Runbook steps dropped because their runbook is missing.
  final int skippedRunbookSteps;

  /// Template panes dropped because their template is missing.
  final int skippedTemplatePanes;

  /// Tag assignments dropped because their host or their tag is missing.
  final int skippedHostTags;

  /// Bookmarks dropped because neither their host nor their template exists.
  final int skippedBookmarks;

  /// Rows dropped because the workspace they belong to is missing.
  final int skippedForMissingWorkspace;

  const BackupRepairReport({
    this.hostsWithoutIdentity = 0,
    this.hostsWithoutJumpHost = 0,
    this.groupsWithoutParent = 0,
    this.skippedPortForwards = 0,
    this.skippedRunbookSteps = 0,
    this.skippedTemplatePanes = 0,
    this.skippedHostTags = 0,
    this.skippedBookmarks = 0,
    this.skippedForMissingWorkspace = 0,
  });

  bool get isEmpty =>
      hostsWithoutIdentity == 0 &&
      hostsWithoutJumpHost == 0 &&
      groupsWithoutParent == 0 &&
      skippedPortForwards == 0 &&
      skippedRunbookSteps == 0 &&
      skippedTemplatePanes == 0 &&
      skippedHostTags == 0 &&
      skippedBookmarks == 0 &&
      skippedForMissingWorkspace == 0;

  bool get isNotEmpty => !isEmpty;

  /// How many rows were changed or dropped to make the restore fit.
  ///
  /// One number for a summary line. The breakdown is in [messages]; this is
  /// what a caller reports when it has room for a count and not a list.
  int get total =>
      hostsWithoutIdentity +
      hostsWithoutJumpHost +
      groupsWithoutParent +
      skippedPortForwards +
      skippedRunbookSteps +
      skippedTemplatePanes +
      skippedHostTags +
      skippedBookmarks +
      skippedForMissingWorkspace;

  /// One sentence per repair, for the restore summary.
  List<String> get messages => [
    if (hostsWithoutIdentity > 0)
      '$hostsWithoutIdentity host restored without credentials, because the '
          'backup did not include identities.',
    if (hostsWithoutJumpHost > 0)
      '$hostsWithoutJumpHost host restored without its jump host.',
    if (groupsWithoutParent > 0)
      '$groupsWithoutParent group restored at the top level, because its '
          'parent group is missing.',
    if (skippedPortForwards > 0)
      '$skippedPortForwards port forward skipped: its host is not here.',
    if (skippedRunbookSteps > 0)
      '$skippedRunbookSteps runbook step skipped: its runbook is not here.',
    if (skippedTemplatePanes > 0)
      '$skippedTemplatePanes template pane skipped: its template is not here.',
    if (skippedHostTags > 0)
      '$skippedHostTags host tag skipped: its host or its tag is not here.',
    if (skippedBookmarks > 0)
      '$skippedBookmarks bookmark skipped: neither its host nor its layout is '
          'here.',
    if (skippedForMissingWorkspace > 0)
      '$skippedForMissingWorkspace row skipped: its workspace is not here.',
  ];
}

/// Mutable tally used while a restore runs.
class _RepairCounters {
  int hostsWithoutIdentity = 0;
  int hostsWithoutJumpHost = 0;
  int groupsWithoutParent = 0;
  int skippedPortForwards = 0;
  int skippedRunbookSteps = 0;
  int skippedTemplatePanes = 0;
  int skippedHostTags = 0;
  int skippedBookmarks = 0;
  int skippedForMissingWorkspace = 0;

  BackupRepairReport toReport() => BackupRepairReport(
    hostsWithoutIdentity: hostsWithoutIdentity,
    hostsWithoutJumpHost: hostsWithoutJumpHost,
    groupsWithoutParent: groupsWithoutParent,
    skippedPortForwards: skippedPortForwards,
    skippedRunbookSteps: skippedRunbookSteps,
    skippedTemplatePanes: skippedTemplatePanes,
    skippedHostTags: skippedHostTags,
    skippedBookmarks: skippedBookmarks,
    skippedForMissingWorkspace: skippedForMissingWorkspace,
  );
}

/// Zero-Knowledge E2EE Cloud Sync Abstraction Service.
/// Exports and imports encrypted database payloads using AES-256-GCM and Argon2id KDF.
class E2EECloudSyncService {
  final EncryptionEngine _cryptoEngine;
  final BackupEnvelope _envelope;
  final VaultKeyService vaultKeyService;

  E2EECloudSyncService({
    required this.vaultKeyService,
    EncryptionEngine? cryptoEngine,
    BackupEnvelope? envelope,
  }) : _cryptoEngine = cryptoEngine ?? EncryptionEngine(),
       _envelope =
           envelope ??
           BackupEnvelope(crypto: cryptoEngine ?? EncryptionEngine());

  /// The envelope this service seals and opens with, and so the one anything
  /// else opening its backups has to use. Opening with a fresh one would
  /// derive keys under different KDF settings than sealed them.
  BackupEnvelope get envelope => _envelope;

  /// Exports an encrypted Zero-Knowledge backup package from [db] using [masterPassword].
  ///
  /// [scope] selects what goes in. Workspaces and host groups are always
  /// written: everything else references them.
  ///
  /// [settings] is the app settings blob, which lives in secure storage rather
  /// than the database. It is passed in rather than read here so this service
  /// keeps its single dependency on [AppDatabase]; it is ignored unless
  /// [scope] includes [BackupCategory.settings].
  ///
  /// With [accountKey] the envelope is sealed under the account key and
  /// [masterPassword] is not used: that is how a device backs up to the cloud.
  /// A file backup has no account behind it and passes [masterPassword].
  Future<String> exportEncryptedBackup({
    required AppDatabase db,
    String? masterPassword,
    String? recoveryCode,
    AccountKey? accountKey,
    BackupScope scope = BackupScope.full,
    Map<String, dynamic>? settings,
    Uint8List? syncKey,
    int? syncClock,
  }) async {
    // Read before the rows, not after. A pull that lands while they are being
    // read leaves the snapshot ahead of this position rather than behind it,
    // and applying the operations after it a second time changes nothing.
    final syncSeq = syncClock == null
        ? null
        : (await db.syncJournal?.readState())?.pulledThroughSeq;

    final workspaces = await db.select(db.workspaces).get();
    final hostGroups = await db.select(db.hostGroups).get();

    final payloadMap = <String, dynamic>{
      // 2 was the last version without a scope. A reader that sees 3 knows to
      // trust `included`; one that does not will treat an absent collection
      // the way it always has, as nothing to restore.
      'version': 3,
      'included': scope.toManifest(),
      'exported_at': DateTime.now().toIso8601String(),
      // Where this snapshot sits in the operation log. A device that falls
      // too far behind restores the snapshot and resumes from here instead of
      // replaying a log that has already been pruned.
      'sync_clock': ?syncClock,
      // The same place as a position in the server's log, which is what the
      // cursor pages by. Absent while this device has none yet.
      'sync_seq': ?syncSeq,
      'workspaces': workspaces.map(SyncRowCodec.workspace).toList(),
      'host_groups': hostGroups.map(SyncRowCodec.hostGroup).toList(),
    };

    if (scope.contains(BackupCategory.identities)) {
      final identities = await db.select(db.identities).get();
      payloadMap['identities'] = identities.map(SyncRowCodec.identity).toList();

      final vaultEnvVars = await db.select(db.vaultEnvVars).get();
      payloadMap['vault_env_vars'] = vaultEnvVars
          .map(SyncRowCodec.vaultEnvVar)
          .toList();
    }

    if (scope.contains(BackupCategory.hosts)) {
      final hosts = await db.select(db.hosts).get();
      // The column list lives in SyncRowCodec, shared with the operation
      // log so a row cannot mean one thing in a snapshot and another in an
      // operation. `backup_covers_every_column_test` reads the payload and
      // fails if a column is added to the table without being encoded.
      payloadMap['hosts'] = hosts.map(SyncRowCodec.host).toList();
      final hostGroupMembers = await db.select(db.hostGroupMembers).get();
      payloadMap['host_group_members'] = hostGroupMembers
          .map(SyncRowCodec.hostGroupMember)
          .toList();
    }

    if (scope.contains(BackupCategory.knownHosts)) {
      final knownHosts = await db.select(db.knownHosts).get();
      payloadMap['known_hosts'] = knownHosts
          .map(SyncRowCodec.knownHost)
          .toList();
    }

    if (scope.contains(BackupCategory.portForwards)) {
      final portForwardRules = await db.select(db.portForwardRules).get();
      payloadMap['port_forward_rules'] = portForwardRules
          .map(SyncRowCodec.portForwardRule)
          .toList();
    }

    if (scope.contains(BackupCategory.snippetsAndRunbooks)) {
      final snippets = await db.select(db.snippets).get();
      final runbooks = await db.select(db.runbooks).get();
      final runbookSteps = await db.select(db.runbookSteps).get();

      payloadMap['snippets'] = snippets.map(SyncRowCodec.snippet).toList();
      payloadMap['runbooks'] = runbooks.map(SyncRowCodec.runbook).toList();
      payloadMap['runbook_steps'] = runbookSteps
          .map(SyncRowCodec.runbookStep)
          .toList();
    }

    if (scope.contains(BackupCategory.templates)) {
      final templates = await db.select(db.templates).get();
      final templatePanes = await db.select(db.templatePanes).get();

      payloadMap['templates'] = templates.map(SyncRowCodec.template).toList();
      payloadMap['template_panes'] = templatePanes
          .map(SyncRowCodec.templatePane)
          .toList();
    }

    if (scope.contains(BackupCategory.bookmarks)) {
      final bookmarks = await db.select(db.bookmarks).get();
      payloadMap['bookmarks'] = bookmarks.map(SyncRowCodec.bookmark).toList();
    }

    // Where each row stands in the operation log. A restore settles an
    // unsent change against the row it overwrites rather than against the
    // snapshot as a whole: most rows were last changed long before the
    // snapshot was taken, and an offline edit made since is later than them
    // even when its clock is below the snapshot's.
    if (syncClock != null) {
      payloadMap['sync_versions'] = await _rowVersions(
        db,
        payloadMap.keys.toSet(),
      );

      // What rows say that this database cannot show: a reference to a row
      // that has been deleted, a port forward whose host has. A device that
      // starts from here has to know the same writes the others do, or it
      // answers differently when the missing row comes back.
      final unresolved = await db.syncJournal?.unresolvedRows();
      if (unresolved != null && unresolved.isNotEmpty) {
        payloadMap['sync_unresolved'] = {
          for (final MapEntry(key: type, value: rows) in unresolved.entries)
            if (payloadMap.containsKey(type)) type: rows,
        };
      }
    }

    if (scope.contains(BackupCategory.settings) && settings != null) {
      payloadMap['settings'] = settings;
    }

    // Read the vault key first: if the vault is locked this must fail before
    // any payload is produced.
    final dek = await vaultKeyService.getDek();

    if (accountKey != null) {
      return _envelope.sealWithAccountKey(
        payloadJson: jsonEncode(payloadMap),
        dek: dek,
        accountKey: accountKey.bytes,
        keyRecord: accountKey.record,
        syncKey: syncKey,
      );
    }

    return _envelope.seal(
      payloadJson: jsonEncode(payloadMap),
      dek: dek,
      passphrase: masterPassword ?? '',
      recoveryCode: recoveryCode,
      syncKey: syncKey,
    );
  }

  /// Imports and restores an encrypted backup package into [db] using [masterPassword].
  ///
  /// For v2 envelopes the identity secrets are decrypted with the backup's own
  /// Data Encryption Key and re-encrypted under this device's vault key, so
  /// they stay usable after a cross-device restore. v1 envelopes carry no key;
  /// their secrets are restored as-is and flagged in [BackupImportResult].
  ///
  /// Nothing is ever deleted: every collection is upserted, so a backup that
  /// was taken with a narrowed scope leaves the categories it omits exactly as
  /// they are on this device.
  ///
  /// [snapshotDeviceId] is the device the snapshot was uploaded from, used to
  /// break clock ties on the rows it restores. A file backup has no such id
  /// and leaves it empty, which loses every tie -- the conservative reading,
  /// because an operation made at the same clock is at least as current as a
  /// file of unknown age.
  ///
  /// [allowed] is what the caller lets this restore touch, whatever the
  /// payload carries. A sync ground is applied in the background and passes
  /// [BackupScope.syncGround]: the envelope does not say which vault it came
  /// from, so a full backup served in its place must not bring host-key trust
  /// or settings with it.
  ///
  /// [recordAsChange] is for a restore the user asked for. On a device that
  /// has joined automatic sync, every row it changed goes into the outbox as
  /// an ordinary edit, so the other devices get the restored rows too.
  /// Written straight to the database, they stayed on this device only, and a
  /// row the restore overwrote kept the version of what it replaced -- the
  /// same version holding different contents on different devices. A ground
  /// leaves it off: joining sends this device's own rows on its own terms.
  ///
  /// [asGround] is for a sync ground, which is merged rather than restored:
  /// every row is settled by the version the snapshot recorded for it, the
  /// way the log would settle it. A row that is newer here stays, one the
  /// snapshot knows to be deleted since goes, and what this device holds that
  /// the account may not is queued to be sent. A restore the user asked for
  /// overwrites instead, whatever its age: going back is the point of it.
  Future<BackupImportResult> importEncryptedBackup({
    required String backupPackageJson,
    required AppDatabase db,
    String? masterPassword,
    BackupUnlockMethod unlockWith = BackupUnlockMethod.passphrase,
    AccountKey? accountKey,
    String snapshotDeviceId = '',
    BackupScope allowed = BackupScope.full,
    bool recordAsChange = false,
    bool asGround = false,
  }) async {
    final opened = await _envelope.open(
      envelopeJson: backupPackageJson,
      secret: masterPassword,
      method: unlockWith,
      accountKey: accountKey?.bytes,
    );

    final data = jsonDecode(opened.payloadJson) as Map<String, dynamic>;
    final included = BackupScope.fromManifest(data['included']);

    // Resolve both keys up front -- a locked vault must abort before the
    // transaction opens, not halfway through the restore.
    final backupDek = opened.backupDek;
    final localDek = backupDek == null ? null : await vaultKeyService.getDek();

    final repairs = _RepairCounters();
    var groundRows = 0;

    await db.transaction(() async {
      // Two tables in this payload reference themselves: `hosts.jump_host_id`
      // points at another host, and `host_groups.parent_id` at another group.
      // The rows are restored in whatever order the backup lists them, so a
      // host whose jump host comes later in the list failed its foreign key at
      // the moment it was inserted -- and took the whole restore down with it.
      //
      // Deferring moves every check to COMMIT, by which point all the rows
      // exist. It is also the only ordering-independent answer: topologically
      // sorting two tables today would leave the next self-reference to
      // rediscover this the same way, on someone's phone.
      await db.customStatement('PRAGMA defer_foreign_keys = ON;');

      // Which ids exist once a level has been written. Read from the database
      // rather than from the payload: a partial backup may reference a row
      // this device already has, and that reference is perfectly good.
      Future<Set<String>> idsOf(String table) async {
        final rows = await db.customSelect('SELECT id FROM $table').get();
        return rows.map((r) => r.read<String>('id')).toSet();
      }

      final journal = db.syncJournal;
      final syncClock = data['sync_clock'] as int?;

      // Every syncable row as it stands now, to tell afterwards which ones
      // the restore changed. Only those go out: one that came back as it was
      // is not news, and resending it would overrule a newer edit elsewhere.
      final record =
          recordAsChange &&
          journal != null &&
          await journal.readJoinState() == SyncJoinState.done;
      final before = <String, String>{};
      if (record) {
        for (final type in SyncRowCodec.syncableTypes) {
          for (final id in await idsOf(type)) {
            final row = await SyncRowCodec.read(db, type, id);
            if (row != null) before['$type/$id'] = jsonEncode(row);
          }
        }
      }

      final versions = _readRowVersions(data['sync_versions']);
      final ground = asGround && journal != null && syncClock != null
          ? await _GroundMerge.begin(
              journal,
              data,
              versions: versions,
              fallback: (clock: syncClock, deviceId: snapshotDeviceId),
            )
          : null;

      // 1. Workspaces
      if (data['workspaces'] is List) {
        for (final item in data['workspaces'] as List) {
          await db
              .into(db.workspaces)
              .insertOnConflictUpdate(
                WorkspacesCompanion.insert(
                  id: item['id'] as String,
                  name: item['name'] as String,
                  colorCode: Value(item['colorCode'] as String?),
                  createdAt: DateTime.parse(item['createdAt'] as String),
                ),
              );
        }
      }
      final workspaceIds = await idsOf('workspaces');

      // 2. Identities
      if (data['identities'] is List) {
        for (final item in data['identities'] as List) {
          if (!workspaceIds.contains(item['workspaceId'])) {
            repairs.skippedForMissingWorkspace++;
            continue;
          }
          await db
              .into(db.identities)
              .insertOnConflictUpdate(
                IdentitiesCompanion.insert(
                  id: item['id'] as String,
                  workspaceId: item['workspaceId'] as String,
                  title: item['title'] as String,
                  username: item['username'] as String,
                  // A backup written by a build that still offered the removed
                  // SSH agent option would otherwise reintroduce rows the
                  // v7 migration just rewrote.
                  authType: _normalizeAuthType(item['authType'] as String),
                  passwordEncrypted: Value(
                    await _rewrapSecret(
                      item['passwordEncrypted'] as String?,
                      backupDek,
                      localDek,
                    ),
                  ),
                  privateKeyEncrypted: Value(
                    await _rewrapSecret(
                      item['privateKeyEncrypted'] as String?,
                      backupDek,
                      localDek,
                    ),
                  ),
                  passphraseEncrypted: Value(
                    await _rewrapSecret(
                      item['passphraseEncrypted'] as String?,
                      backupDek,
                      localDek,
                    ),
                  ),
                  createdAt: DateTime.parse(item['createdAt'] as String),
                ),
              );
        }
      }
      final identityIds = await idsOf('identities');

      // 2b. Vault Environment Variables
      //
      // Travels with identities (see `BackupCategory.identities`), and its
      // value is rewrapped the same way an identity secret is: encrypted with
      // the backup's own key, decrypted, and re-encrypted under this device's.
      if (data['vault_env_vars'] is List) {
        for (final item in data['vault_env_vars'] as List) {
          if (!workspaceIds.contains(item['workspaceId'])) {
            repairs.skippedForMissingWorkspace++;
            continue;
          }
          await db
              .into(db.vaultEnvVars)
              .insertOnConflictUpdate(
                VaultEnvVarsCompanion.insert(
                  id: item['id'] as String,
                  workspaceId: item['workspaceId'] as String,
                  name: item['name'] as String,
                  valueEncrypted: (await _rewrapSecret(
                    item['valueEncrypted'] as String?,
                    backupDek,
                    localDek,
                  ))!,
                  createdAt: DateTime.parse(item['createdAt'] as String),
                ),
              );
        }
      }

      // 3. Host Groups
      if (data['host_groups'] is List) {
        for (final item in data['host_groups'] as List) {
          if (!workspaceIds.contains(item['workspaceId'])) {
            repairs.skippedForMissingWorkspace++;
            continue;
          }
          await db
              .into(db.hostGroups)
              .insertOnConflictUpdate(
                HostGroupsCompanion.insert(
                  id: item['id'] as String,
                  workspaceId: item['workspaceId'] as String,
                  parentId: Value(item['parentId'] as String?),
                  name: item['name'] as String,
                  colorTag: Value(item['colorTag'] as String?),
                ),
              );
        }
      }
      final groupIds = await idsOf('host_groups');

      // 4. Hosts
      //
      // `identity_id` is nullable with `ON DELETE SET NULL`, so a host whose
      // identity was left out of the backup is written without
      // one rather than dropped. The schema already sanctions that state; a
      // host that cannot be reached is still better than a restore that stops.
      if (data['hosts'] is List) {
        for (final item in data['hosts'] as List) {
          if (!workspaceIds.contains(item['workspaceId'])) {
            repairs.skippedForMissingWorkspace++;
            continue;
          }

          final identityId = item['identityId'] as String?;
          final keepIdentity =
              identityId != null && identityIds.contains(identityId);
          if (identityId != null && !keepIdentity) {
            repairs.hostsWithoutIdentity++;
          }

          await db
              .into(db.hosts)
              .insertOnConflictUpdate(
                HostsCompanion.insert(
                  id: item['id'] as String,
                  workspaceId: item['workspaceId'] as String,
                  identityId: Value(keepIdentity ? identityId : null),
                  label: item['label'] as String,
                  hostname: item['hostname'] as String,
                  // Absent in backups written before these columns were
                  // exported; the table's own defaults apply then.
                  username: Value(item['username'] as String?),
                  port: Value(item['port'] as int? ?? 22),
                  protocol: Value(item['protocol'] as String? ?? 'ssh'),
                  moshServerPath: Value(item['moshServerPath'] as String?),
                  moshPortRange: Value(item['moshPortRange'] as String?),
                  colorTag: Value(item['colorTag'] as String?),
                  jumpHostId: Value(item['jumpHostId'] as String?),
                  // Snippets are restored after hosts: the reference is filled
                  // in once they are there (step 7b), as a foreign key cannot
                  // point at a row that does not exist yet. Cleared here so a
                  // host the backup shows without one does not keep the local
                  // one on an existing row.
                  startupSnippetId: _ifSent(
                    item,
                    'startupSnippetId',
                    () => null,
                  ),
                  environment: Value(item['environment'] as String? ?? 'dev'),
                  mcpVisible: Value(item['mcpVisible'] as bool? ?? true),
                  mcpDefaultMode: Value(
                    item['mcpDefaultMode'] as String? ?? 'readonly',
                  ),
                  createdAt: DateTime.parse(item['createdAt'] as String),
                ),
              );
        }
      }
      final hostIds = await idsOf('hosts');

      // 4b. Host tags
      //
      // Both ends are NOT NULL foreign keys, so an assignment whose host or
      // tag did not make it is skipped. A snapshot written before hosts could
      // carry several tags has no `host_group_members` key and gives each host
      // one tag in `groupId`: convert that into the membership row with the
      // same deterministic id every other device derives.
      if (data['host_group_members'] is List) {
        for (final item in data['host_group_members'] as List) {
          if (!hostIds.contains(item['hostId']) ||
              !groupIds.contains(item['groupId'])) {
            repairs.skippedHostTags++;
            continue;
          }
          await db
              .into(db.hostGroupMembers)
              .insertOnConflictUpdate(
                HostGroupMembersCompanion.insert(
                  id: item['id'] as String,
                  hostId: item['hostId'] as String,
                  groupId: item['groupId'] as String,
                ),
              );
        }
      } else if (data['hosts'] is List) {
        for (final item in data['hosts'] as List) {
          final hostId = item['id'] as String;
          final groupId = item['groupId'] as String?;
          if (groupId == null || !groupIds.contains(groupId)) continue;
          if (!hostIds.contains(hostId)) continue;
          await db
              .into(db.hostGroupMembers)
              .insert(
                HostGroupMembersCompanion.insert(
                  id: hostGroupMemberId(hostId, groupId),
                  hostId: hostId,
                  groupId: groupId,
                ),
                mode: InsertMode.insertOrIgnore,
              );
        }
      }

      // 5. Known Hosts
      //
      // `insertOnConflictUpdate` only upserts on the primary key (id), but
      // `(hostname, port)` is the actual unique constraint on this table. Two
      // devices that independently TOFU'd the same server end up with the
      // same (hostname, port) under different ids, so a plain id-keyed
      // upsert throws a UNIQUE constraint violation and rolls back the whole
      // restore. Look the row up by (hostname, port) first and update it in
      // place when it already exists.
      if (allowed.contains(BackupCategory.knownHosts) &&
          data['known_hosts'] is List) {
        for (final item in data['known_hosts'] as List) {
          final hostname = item['hostname'] as String;
          final port = item['port'] as int;
          final existing = await db.knownHostsDao.findKnownHost(hostname, port);
          if (existing != null) {
            await db.knownHostsDao.insertOrUpdateKnownHost(
              KnownHostsCompanion(
                id: Value(existing.id),
                hostname: Value(hostname),
                port: Value(port),
                keyType: Value(item['keyType'] as String),
                fingerprintSha256: Value(item['fingerprintSha256'] as String),
                firstSeenAt: Value(
                  DateTime.parse(item['firstSeenAt'] as String),
                ),
              ),
            );
          } else {
            await db.knownHostsDao.insertOrUpdateKnownHost(
              KnownHostsCompanion.insert(
                id: item['id'] as String,
                hostname: hostname,
                port: port,
                keyType: item['keyType'] as String,
                fingerprintSha256: item['fingerprintSha256'] as String,
                firstSeenAt: DateTime.parse(item['firstSeenAt'] as String),
              ),
            );
          }
        }
      }

      // 6. Port Forward Rules
      //
      // `host_id` is NOT NULL, so a rule whose host is missing is a row that
      // cannot exist. Skipping it is the only alternative to failing the whole
      // restore at COMMIT.
      if (data['port_forward_rules'] is List) {
        for (final item in data['port_forward_rules'] as List) {
          if (!hostIds.contains(item['hostId'])) {
            repairs.skippedPortForwards++;
            continue;
          }
          await db
              .into(db.portForwardRules)
              .insertOnConflictUpdate(
                PortForwardRulesCompanion.insert(
                  id: item['id'] as String,
                  hostId: item['hostId'] as String,
                  type: item['type'] as String,
                  localPort: item['localPort'] as int,
                  remoteHost: Value(item['remoteHost'] as String?),
                  remotePort: Value(item['remotePort'] as int?),
                  autoStart: Value(item['autoStart'] as bool? ?? false),
                ),
              );
        }
      }

      // 7. Snippets
      if (data['snippets'] is List) {
        for (final item in data['snippets'] as List) {
          if (!workspaceIds.contains(item['workspaceId'])) {
            repairs.skippedForMissingWorkspace++;
            continue;
          }
          await db
              .into(db.snippets)
              .insertOnConflictUpdate(
                SnippetsCompanion.insert(
                  id: item['id'] as String,
                  workspaceId: item['workspaceId'] as String,
                  title: item['title'] as String,
                  code: item['code'] as String,
                  tags: Value(item['tags'] as String?),
                  variables: _ifSent(
                    item,
                    'variables',
                    () => item['variables'] as String?,
                  ),
                ),
              );
        }
      }

      final snippetIds = await idsOf('snippets');

      // 7b. Host startup snippets
      //
      // Written now that the snippets exist. A host whose snippet is not in
      // the backup simply has none, as it would after deleting the snippet.
      if (data['hosts'] is List) {
        for (final item in data['hosts'] as List) {
          final snippetId = item['startupSnippetId'] as String?;
          if (snippetId == null || !snippetIds.contains(snippetId)) continue;
          if (!hostIds.contains(item['id'])) continue;
          await (db.update(db.hosts)
                ..where((h) => h.id.equals(item['id'] as String)))
              .write(HostsCompanion(startupSnippetId: Value(snippetId)));
        }
      }

      // 8. Runbooks
      if (data['runbooks'] is List) {
        for (final item in data['runbooks'] as List) {
          if (!workspaceIds.contains(item['workspaceId'])) {
            repairs.skippedForMissingWorkspace++;
            continue;
          }
          await db
              .into(db.runbooks)
              .insertOnConflictUpdate(
                RunbooksCompanion.insert(
                  id: item['id'] as String,
                  workspaceId: item['workspaceId'] as String,
                  title: item['title'] as String,
                  description: Value(item['description'] as String?),
                  createdAt: DateTime.parse(item['createdAt'] as String),
                  defaultHostIds: _ifSent(
                    item,
                    'defaultHostIds',
                    () => item['defaultHostIds'] as String?,
                  ),
                  variables: _ifSent(
                    item,
                    'variables',
                    () => item['variables'] as String?,
                  ),
                  tags: _ifSent(item, 'tags', () => item['tags'] as String?),
                ),
              );
        }
      }
      final runbookIds = await idsOf('runbooks');

      // 9. Runbook Steps
      if (data['runbook_steps'] is List) {
        for (final item in data['runbook_steps'] as List) {
          if (!runbookIds.contains(item['runbookId'])) {
            repairs.skippedRunbookSteps++;
            continue;
          }
          await db
              .into(db.runbookSteps)
              .insertOnConflictUpdate(
                RunbookStepsCompanion.insert(
                  id: item['id'] as String,
                  runbookId: item['runbookId'] as String,
                  stepOrder: item['stepOrder'] as int,
                  command: item['command'] as String,
                  expectedExitCode: Value(
                    item['expectedExitCode'] as int? ?? 0,
                  ),
                  expectedOutputPattern: Value(
                    item['expectedOutputPattern'] as String?,
                  ),
                  timeoutSeconds: Value(item['timeoutSeconds'] as int? ?? 30),
                  onFailure: _ifSent(
                    item,
                    'onFailure',
                    () => item['onFailure'] as String? ?? 'stop',
                  ),
                  retries: _ifSent(
                    item,
                    'retries',
                    () => item['retries'] as int? ?? 0,
                  ),
                  kind: _ifSent(
                    item,
                    'kind',
                    () => item['kind'] as String? ?? 'command',
                  ),
                  snippetId: _ifSent(
                    item,
                    'snippetId',
                    () => snippetIds.contains(item['snippetId'])
                        ? item['snippetId'] as String?
                        : null,
                  ),
                ),
              );
        }
      }

      await _dropUnlistedChildren(
        db,
        data,
        parents: 'runbooks',
        children: 'runbook_steps',
        column: 'runbook_id',
        syncClock: syncClock,
        record: record,
        ground: ground,
      );

      // 10. Templates
      if (data['templates'] is List) {
        for (final item in data['templates'] as List) {
          if (!workspaceIds.contains(item['workspaceId'])) {
            repairs.skippedForMissingWorkspace++;
            continue;
          }
          await db
              .into(db.templates)
              .insertOnConflictUpdate(
                TemplatesCompanion.insert(
                  id: item['id'] as String,
                  workspaceId: item['workspaceId'] as String,
                  name: item['name'] as String,
                  description: Value(item['description'] as String?),
                  activePaneId: Value(item['activePaneId'] as String?),
                  createdAt: DateTime.parse(item['createdAt'] as String),
                  onOpenRunbookId: _ifSent(
                    item,
                    'onOpenRunbookId',
                    () => runbookIds.contains(item['onOpenRunbookId'])
                        ? item['onOpenRunbookId'] as String?
                        : null,
                  ),
                  onOpenConfirm: _ifSent(
                    item,
                    'onOpenConfirm',
                    () => item['onOpenConfirm'] as bool? ?? true,
                  ),
                ),
              );
        }
      }
      final templateIds = await idsOf('templates');

      // 11. Template Panes
      //
      // `host_id` here is deliberately not a foreign key -- deleting a host
      // must not rewrite a saved layout -- so a pane whose host did not come
      // with the backup is written as it is and skipped with a warning when
      // the template runs. That is existing behaviour, not a new compromise.
      if (data['template_panes'] is List) {
        for (final item in data['template_panes'] as List) {
          if (!templateIds.contains(item['templateId'])) {
            repairs.skippedTemplatePanes++;
            continue;
          }
          await db
              .into(db.templatePanes)
              .insertOnConflictUpdate(
                TemplatePanesCompanion.insert(
                  id: item['id'] as String,
                  templateId: item['templateId'] as String,
                  paneOrder: item['paneOrder'] as int,
                  parentPaneId: Value(item['parentPaneId'] as String?),
                  splitDirection: Value(item['splitDirection'] as String?),
                  splitRatio: Value(
                    (item['splitRatio'] as num?)?.toDouble() ?? 0.5,
                  ),
                  sessionType: item['sessionType'] as String,
                  hostId: Value(item['hostId'] as String?),
                  title: Value(item['title'] as String?),
                  startupSnippetId: _ifSent(
                    item,
                    'startupSnippetId',
                    () => snippetIds.contains(item['startupSnippetId'])
                        ? item['startupSnippetId'] as String?
                        : null,
                  ),
                  startupRunbookId: _ifSent(
                    item,
                    'startupRunbookId',
                    () => runbookIds.contains(item['startupRunbookId'])
                        ? item['startupRunbookId'] as String?
                        : null,
                  ),
                ),
              );
        }
      }

      await _dropUnlistedChildren(
        db,
        data,
        parents: 'templates',
        children: 'template_panes',
        column: 'template_id',
        syncClock: syncClock,
        record: record,
        ground: ground,
      );

      // 12. Bookmarks
      //
      // Both targets are nullable, so a bookmark survives a backup that left
      // its host or its template behind. One that loses *both* points at
      // nothing and is dropped instead of restored as a dead row.
      if (data['bookmarks'] is List) {
        for (final item in data['bookmarks'] as List) {
          if (!workspaceIds.contains(item['workspaceId'])) {
            repairs.skippedForMissingWorkspace++;
            continue;
          }

          final hostId = item['hostId'] as String?;
          final templateId = item['templateId'] as String?;
          final keepHost = hostId != null && hostIds.contains(hostId);
          final keepTemplate =
              templateId != null && templateIds.contains(templateId);

          if (!keepHost && !keepTemplate) {
            repairs.skippedBookmarks++;
            continue;
          }

          await db
              .into(db.bookmarks)
              .insertOnConflictUpdate(
                BookmarksCompanion.insert(
                  id: item['id'] as String,
                  workspaceId: item['workspaceId'] as String,
                  hostId: Value(keepHost ? hostId : null),
                  templateId: Value(keepTemplate ? templateId : null),
                  position: Value(item['position'] as int? ?? 0),
                  createdAt: DateTime.parse(item['createdAt'] as String),
                ),
              );
        }
      }

      // 13. Self-references, last.
      //
      // `hosts.jump_host_id` and `host_groups.parent_id` point inside their own
      // table, so they cannot be checked while the rows are still arriving.
      // Foreign key checks are deferred to COMMIT, which means one dangling
      // reference would fail the entire restore -- the 2026-09-18 bug class.
      // Clear the ones that never arrived, and count them.
      repairs.hostsWithoutJumpHost += await _clearDanglingSelfReference(
        db,
        table: 'hosts',
        column: 'jump_host_id',
      );
      repairs.groupsWithoutParent += await _clearDanglingSelfReference(
        db,
        table: 'host_groups',
        column: 'parent_id',
      );

      // 14. Where the restored rows now stand in the operation log.
      //
      // Without this they carry no version at all, so the first operation to
      // mention any of them wins by default -- including one this snapshot
      // already superseded. And the cursor stays at zero, which makes the
      // device replay a log it has just restored past.
      //
      // Stamped inside the same transaction as the rows: a version written
      // for rows that were rolled back would defend data this device does not
      // have.
      //
      // Each row at the version the snapshot recorded for it. A snapshot from
      // a build that did not record them, or a row that never had one, stands
      // at the snapshot clock.
      if (journal != null && syncClock != null) {
        for (final type in SyncRowCodec.syncableTypes) {
          final items = data[type];
          if (items is! List) continue;

          final present = await idsOf(type);

          for (final item in items) {
            final id = item is Map ? item['id'] as String? : null;
            if (id == null) continue;
            if (!present.contains(id) && ground == null) continue;

            final row =
                versions[type]?[id] ??
                (clock: syncClock, deviceId: snapshotDeviceId);

            // A change of this device's that has not been sent yet -- its
            // category was off, or it was made offline -- was just
            // overwritten, but its operation is still in the outbox. Sent
            // later, it would put that change on every other device while
            // this one kept the snapshot's row. Settle it the way the log
            // would: the later of the two stays, here and everywhere.
            final local = await journal.pendingFor(
              entityType: type,
              entityId: id,
            );
            if (local != null &&
                _localChangeWins(
                  local,
                  localDeviceId: journal.deviceId,
                  rowClock: row.clock,
                  rowDeviceId: row.deviceId,
                )) {
              await _reapplyPending(db, local);
              await journal.setVersion(
                entityType: type,
                entityId: id,
                logicalClock: local.logicalClock,
                deviceId: journal.deviceId,
              );
              continue;
            }
            if (local != null) await journal.discardPending(local);

            await journal.setVersion(
              entityType: type,
              entityId: id,
              logicalClock: row.clock,
              deviceId: row.deviceId,
            );

            if (ground != null) {
              // What the row could not be written with, or the row itself:
              // its target was deleted here since the ground was taken.
              final said = Map<String, dynamic>.of(
                item as Map<String, dynamic>,
              );
              if (present.contains(id)) {
                groundRows++;
              } else {
                await _rewrapSecrets(type, said, backupDek, localDek);
              }
              await journal.settle(type, id, said);
            }
          }
        }

        await ground?.finish(
          rewrap: (type, row) => _rewrapSecrets(type, row, backupDek, localDek),
        );

        // Never backwards. Restoring an older revision on purpose must not
        // rewind the cursor past operations this device has already applied
        // and would then be offered again.
        final state = await journal.readState();
        final advanced = syncClock > state.pulledThroughClock;
        if (advanced) await journal.acknowledgePull(syncClock);

        // A snapshot that does not carry a position forgets this device's,
        // and the next pull works one out from the clock above -- but only
        // when that clock moved. Then the position is behind the snapshot,
        // and when this restore is the way out of an expired cursor it is
        // the very thing that expired. A snapshot at or behind this device's
        // clock says nothing about its position, and forgetting it sent the
        // next pull back to paging by clock.
        final seq = (data['sync_seq'] as num?)?.toInt();
        if (seq != null || advanced) await journal.restorePullSeq(seq);
      }

      // 15. What the restore changed, as this device's own edits.
      if (record) {
        for (final type in SyncRowCodec.syncableTypes) {
          for (final id in await idsOf(type)) {
            final row = await SyncRowCodec.read(db, type, id);
            if (row == null || before['$type/$id'] == jsonEncode(row)) continue;

            await journal.upsert(
              entityType: type,
              entityId: id,
              write: () async {},
            );
          }
        }
      }
    });

    final settings =
        included.contains(BackupCategory.settings) &&
            allowed.contains(BackupCategory.settings)
        ? data['settings'] as Map<String, dynamic>?
        : null;

    if (backupDek == null) {
      return BackupImportResult(
        secretsRecovered: false,
        warning:
            'This is a legacy (v1) backup: it does not contain the vault '
            'key, so stored passwords and private keys cannot be decrypted on '
            'this device and must be re-entered.',
        unlockedWith: opened.unlockedWith,
        schemaVersion: opened.schemaVersion,
        included: included,
        repairs: repairs.toReport(),
        settings: settings,
        syncKey: opened.syncKey,
        syncClock: data['sync_clock'] as int?,
        groundRows: groundRows,
      );
    }

    return BackupImportResult(
      secretsRecovered: true,
      unlockedWith: opened.unlockedWith,
      schemaVersion: opened.schemaVersion,
      included: included,
      repairs: repairs.toReport(),
      settings: settings,
      syncKey: opened.syncKey,
      syncClock: data['sync_clock'] as int?,
      groundRows: groundRows,
    );
  }

  /// Deletes the [children] of every [parents] row in the backup that the
  /// backup does not list.
  ///
  /// A runbook is its steps and a template its panes, and an edit replaces
  /// them under new ids. Upserted over what this device had, a restored
  /// runbook ran its old steps and its new ones side by side. Only when the
  /// backup carries both lists: one without the children says nothing about
  /// them.
  ///
  /// A child this device changed later stays: one still waiting to be sent,
  /// or one standing at a clock past the snapshot's. With [record] the delete
  /// is journalled like any other.
  ///
  /// With [ground] it goes only when the snapshot's copy of its parent is the
  /// newer one and was written after it, and its version goes too: if the
  /// snapshot was merely taken before the child reached the account, the log
  /// brings it back.
  Future<void> _dropUnlistedChildren(
    AppDatabase db,
    Map<String, dynamic> data, {
    required String parents,
    required String children,
    required String column,
    required int? syncClock,
    required bool record,
    required _GroundMerge? ground,
  }) async {
    final parentItems = data[parents];
    final childItems = data[children];
    if (parentItems is! List || childItems is! List) return;

    final listed = {
      for (final item in childItems)
        if (item is Map) item['id'],
    };
    final journal = db.syncJournal;

    for (final parent in parentItems) {
      final parentId = parent is Map ? parent['id'] : null;
      if (parentId is! String) continue;

      final rows = await db
          .customSelect(
            'SELECT id FROM $children WHERE $column = ?',
            variables: [Variable.withString(parentId)],
          )
          .get();

      final cutoff = ground?.versionOf(parents, parentId).clock ?? syncClock;

      for (final id in rows.map((r) => r.read<String>('id'))) {
        if (listed.contains(id)) continue;
        if (ground?.knows(children, id) ?? false) continue;

        if (journal != null) {
          final pending = await journal.pendingFor(
            entityType: children,
            entityId: id,
          );
          if (pending != null) continue;

          final version = await journal.versionFor(
            entityType: children,
            entityId: id,
          );
          if (cutoff != null &&
              version != null &&
              version.logicalClock > cutoff) {
            continue;
          }
          if (ground != null) await journal.forgetVersion(children, id);
        }

        if (record) {
          await journal!.delete(
            entityType: children,
            entityId: id,
            write: () => SyncRowWriter.deleteRow(db, children, id),
          );
        } else {
          await SyncRowWriter.deleteRow(db, children, id);
        }
      }
    }
  }

  /// Nulls out [column] where it points at a row of [table] that does not
  /// exist, and returns how many rows were changed.
  Future<int> _clearDanglingSelfReference(
    AppDatabase db, {
    required String table,
    required String column,
  }) async {
    final rows = await db
        .customSelect(
          'SELECT COUNT(*) AS n FROM $table '
          'WHERE $column IS NOT NULL '
          'AND $column NOT IN (SELECT id FROM $table)',
        )
        .getSingle();

    final count = rows.read<int>('n');
    if (count == 0) return 0;

    await db.customStatement(
      'UPDATE $table SET $column = NULL '
      'WHERE $column IS NOT NULL '
      'AND $column NOT IN (SELECT id FROM $table)',
    );

    return count;
  }

  /// Whether an unsent change of this device's is later than the restored
  /// row it would replace, by the same `(clock, deviceId)` order the
  /// operation log resolves conflicts with.
  static bool _localChangeWins(
    PendingOperation local, {
    required String localDeviceId,
    required int rowClock,
    required String rowDeviceId,
  }) {
    if (local.logicalClock != rowClock) {
      return local.logicalClock > rowClock;
    }
    // The same clock from this device is this very change: a snapshot taken
    // here while it waited in the outbox. Dropping it would keep it off every
    // other device, which only the outbox can still bring it to.
    return localDeviceId.compareTo(rowDeviceId) >= 0;
  }

  /// The version of every row of [types] this device holds, as
  /// `{type: {id: [clock, deviceId]}}`.
  static Future<Map<String, Map<String, List<Object>>>> _rowVersions(
    AppDatabase db,
    Set<String> types,
  ) async {
    final versions = <String, Map<String, List<Object>>>{};
    for (final version in await db.select(db.syncEntityVersions).get()) {
      if (!types.contains(version.entityType)) continue;
      (versions[version.entityType] ??= {})[version.entityId] = [
        version.logicalClock,
        version.deviceId,
      ];
    }
    return versions;
  }

  /// Reads what [_rowVersions] wrote, skipping anything malformed.
  static Map<String, Map<String, ({int clock, String deviceId})>>
  _readRowVersions(Object? raw) {
    final versions = <String, Map<String, ({int clock, String deviceId})>>{};
    if (raw is! Map) return versions;
    for (final MapEntry(key: type, value: rows) in raw.entries) {
      if (type is! String || rows is! Map) continue;
      final byId = versions[type] = {};
      for (final MapEntry(key: id, value: version) in rows.entries) {
        if (id is! String || version is! List || version.length != 2) continue;
        final [clock, deviceId] = version;
        if (clock is! int || deviceId is! String) continue;
        byId[id] = (clock: clock, deviceId: deviceId);
      }
    }
    return versions;
  }

  /// [_rewrapSecret] for every secret column of [row], in place.
  Future<void> _rewrapSecrets(
    String entityType,
    Map<String, dynamic> row,
    SecretKey? backupDek,
    SecretKey? localDek,
  ) async {
    for (final column
        in SyncRowCodec.secretColumns[entityType] ?? const <String>[]) {
      row[column] = await _rewrapSecret(
        row[column] as String?,
        backupDek,
        localDek,
      );
    }
  }

  /// Puts an unsent change back over the row a restore just wrote.
  Future<void> _reapplyPending(AppDatabase db, PendingOperation local) async {
    if (local.operation == 'delete') {
      await SyncRowWriter.deleteRow(db, local.entityType, local.entityId);
      return;
    }
    final payload = local.payload;
    if (payload == null) return;
    await SyncRowWriter.write(
      db,
      local.entityType,
      jsonDecode(payload) as Map<String, Object?>,
    );
  }

  /// [value] when [item] carries [key], or left as this device has it.
  ///
  /// A key missing from a backup is a column the exporting build did not
  /// have, not one it cleared: the codec writes every column, nulls included.
  /// Overwriting with null or the default instead wiped the newer columns of
  /// every row an older backup was restored over. The same rule as
  /// `SyncRowWriter.write`.
  static Value<T> _ifSent<T>(Object? item, String key, T Function() value) =>
      item is Map && item.containsKey(key) ? Value(value()) : Value<T>.absent();

  /// Maps auth types this build no longer supports onto `'password'`.
  ///
  /// `'agent'` identities were never usable — no connection path read them —
  /// so an imported one is treated the same way the v7 schema migration
  /// treats a local leftover.
  String _normalizeAuthType(String authType) =>
      const {'password', 'key'}.contains(authType) ? authType : 'password';

  /// Re-encrypts one secret from the backup key to this device's vault key.
  ///
  /// Returns the ciphertext unchanged when the backup carries no key (v1).
  ///
  /// Also unchanged when the backup's own key cannot open it -- a secret the
  /// exporting device already could not read, after keychain loss or from
  /// another device's operation. It is kept as it is, which is what sync does
  /// with it too, and the identities list flags it for repair. Throwing here
  /// rolled back the whole restore over one unreadable secret.
  Future<String?> _rewrapSecret(
    String? ciphertext,
    SecretKey? backupDek,
    SecretKey? localDek,
  ) async {
    if (ciphertext == null) return null;
    if (backupDek == null || localDek == null) return ciphertext;

    final String plaintext;
    try {
      plaintext = await _cryptoEngine.decrypt(
        encryptedBase64: ciphertext,
        secretKey: backupDek,
      );
    } on CryptoException {
      return ciphertext;
    }
    return _cryptoEngine.encrypt(plaintext: plaintext, secretKey: localDek);
  }
}

typedef _RowVersion = ({int clock, String deviceId});

/// Settles a sync ground against what this device holds, row by row.
///
/// [begin] runs before anything is written and [finish] after, in the
/// import's transaction. In between the import works on a payload that holds
/// only the rows it should write.
final class _GroundMerge {
  _GroundMerge._(this._journal, this._versions, this._fallback, this._kept);

  final SyncJournal _journal;
  final Map<String, Map<String, _RowVersion>> _versions;

  /// Where a row stands that the snapshot recorded no version for.
  final _RowVersion _fallback;

  /// Rows the writer of the snapshot could not show in full, by type and id.
  final Map<String, Map<String, dynamic>> _kept;

  /// Ids the snapshot lists, by type.
  final Map<String, Set<String>> _listed = {};

  /// Rows here that are newer than the snapshot's.
  final List<(String, String)> _newer = [];

  _RowVersion versionOf(String type, String id) =>
      _versions[type]?[id] ?? _fallback;

  /// Whether the snapshot says anything about the row, a delete included.
  bool knows(String type, String id) =>
      (_listed[type]?.contains(id) ?? false) ||
      (_versions[type]?.containsKey(id) ?? false) ||
      (_kept[type]?.containsKey(id) ?? false);

  static Future<_GroundMerge> begin(
    SyncJournal journal,
    Map<String, dynamic> data, {
    required Map<String, Map<String, _RowVersion>> versions,
    required _RowVersion fallback,
  }) async {
    final merge = _GroundMerge._(journal, versions, fallback, {
      if (data['sync_unresolved'] case final Map<String, dynamic> kept)
        for (final MapEntry(key: type, value: rows) in kept.entries)
          if (rows is Map<String, dynamic>) type: rows,
    });

    for (final type in SyncRowCodec.syncableTypes) {
      final items = data[type];
      if (items is! List) continue;

      final listed = merge._listed[type] = {};
      final wanted = <Object?>[];
      for (final item in items) {
        final id = item is Map ? item['id'] : null;
        if (id is! String) continue;
        listed.add(id);
        if (!await merge._holds(type, id)) wanted.add(item);
      }
      data[type] = wanted;
    }

    // What the snapshot has a version for and no row was deleted, by the
    // account's telling. Recorded even when there is nothing here to delete:
    // without it, an edit made elsewhere before the delete and sent after it
    // brought the row back on this device alone.
    for (final type in SyncRowCodec.syncableTypes) {
      for (final MapEntry(key: id, value: version)
          in (versions[type] ?? const <String, _RowVersion>{}).entries) {
        if (merge._listed[type]?.contains(id) ?? true) continue;
        if (merge._kept[type]?.containsKey(id) ?? false) continue;
        if (await merge._holds(type, id, isDelete: true)) continue;

        final held = await journal.versionFor(entityType: type, entityId: id);
        // A row that never took part in sync is this device's to contribute.
        if (held == null && await journal.currentRow(type, id) != null) {
          continue;
        }
        await journal.applyDelete(type, id);
        await merge._stamp(type, id, version);
      }
    }

    return merge;
  }

  /// Whether this device holds the snapshot's write of the row or a later
  /// one. A later one is noted, to be offered to the account.
  Future<bool> _holds(String type, String id, {bool isDelete = false}) async {
    final version = versionOf(type, id);
    if (!await _journal.covers(
      entityType: type,
      entityId: id,
      clock: version.clock,
      deviceId: version.deviceId,
      isDelete: isDelete,
    )) {
      return false;
    }

    final held = await _journal.versionFor(entityType: type, entityId: id);
    if (held?.logicalClock != version.clock ||
        held?.deviceId != version.deviceId) {
      _newer.add((type, id));
    }

    return true;
  }

  Future<void> _stamp(String type, String id, _RowVersion version) async {
    final lost = await _journal.pendingFor(entityType: type, entityId: id);
    if (lost != null) await _journal.discardPending(lost);

    await _journal.setVersion(
      entityType: type,
      entityId: id,
      logicalClock: version.clock,
      deviceId: version.deviceId,
    );
  }

  Future<void> finish({
    required Future<void> Function(String type, Map<String, dynamic> row)
    rewrap,
  }) async {
    for (final MapEntry(key: type, value: rows) in _kept.entries) {
      if (!SyncRowCodec.syncableTypes.contains(type)) continue;

      for (final MapEntry(key: id, value: body) in rows.entries) {
        if (body is! Map<String, dynamic>) continue;

        final version = versionOf(type, id);
        if (body['id'] == null) {
          // A row the import wrote, less the references the writer was
          // missing. Only if it is the writer's copy that stands here.
          final held = await _journal.versionFor(
            entityType: type,
            entityId: id,
          );
          final row = await _journal.currentRow(type, id);
          if (row == null ||
              held?.logicalClock != version.clock ||
              held?.deviceId != version.deviceId) {
            continue;
          }
          await _journal.settle(type, id, {...row, ...body});
        } else if (!await _holds(type, id)) {
          final row = Map<String, dynamic>.of(body);
          await rewrap(type, row);
          await _stamp(type, id, version);
          await SyncRowWriter.write(_journal.db, type, row);
          await _journal.settle(type, id, row);
        }
      }
    }
    await _journal.clearDanglingSelfReferences();
    await _journal.writeUnresolved();

    // What the account may not have: changed here after the snapshot was
    // taken, or never mentioned in it. Most of it is in the log, and pulling
    // that is what takes it off the queue again.
    for (final (type, id) in _newer) {
      await _journal.offer(entityType: type, entityId: id);
    }
    for (final type in SyncRowCodec.syncableTypes) {
      if (!_listed.containsKey(type)) continue;
      for (final id in await _journal.heldIds(type)) {
        if (!knows(type, id)) {
          await _journal.offer(entityType: type, entityId: id);
        }
      }
    }
  }
}

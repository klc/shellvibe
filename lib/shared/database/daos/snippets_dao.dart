import 'package:drift/drift.dart';
import '../app_database.dart';
import '../tables.dart';

part 'snippets_dao.g.dart';

@DriftAccessor(tables: [Snippets])
class SnippetsDao extends DatabaseAccessor<AppDatabase>
    with _$SnippetsDaoMixin {
  SnippetsDao(super.db);

  Future<List<Snippet>> getAllSnippets() => select(snippets).get();

  Future<List<Snippet>> getSnippetsByWorkspace(String workspaceId) {
    return (select(
      snippets,
    )..where((tbl) => tbl.workspaceId.equals(workspaceId))).get();
  }

  Future<int> insertSnippet(SnippetsCompanion snippet) async {
    if (snippet.workspaceId.present) {
      await db.workspacesDao.ensureWorkspaceExists(snippet.workspaceId.value);
    }

    return db.recordUpsert(
      entityType: 'snippets',
      entityId: snippet.id.value,
      write: () => into(snippets).insert(snippet),
    );
  }

  Future<bool> updateSnippet(SnippetsCompanion snippet) => db.recordUpsert(
    entityType: 'snippets',
    entityId: snippet.id.value,
    write: () => update(snippets).replace(snippet),
  );

  /// Deletes the snippet and its local run history, whose stored output would
  /// otherwise outlive it, as [RunbooksDao.deleteRunbook] does.
  Future<int> deleteSnippet(String id) async {
    final deleted = await db.recordDelete(
      entityType: 'snippets',
      entityId: id,
      write: () => (delete(snippets)..where((tbl) => tbl.id.equals(id))).go(),
    );
    await db.runHistoryDao.clear(snippetId: id);
    return deleted;
  }
}

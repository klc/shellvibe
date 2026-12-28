import 'package:flutter/foundation.dart';

/// Domain model representing a server host configuration.
class HostModel {
  final String id;
  final String workspaceId;

  /// Ids of every tag (host group) this host carries, sorted.
  final List<String> groupIds;
  final String? identityId;
  final String label;
  final String hostname;
  final String? username;
  final int port;
  final String protocol; // 'ssh', 'mosh', 'local'

  /// Remote `mosh-server` executable, when it is not on the login PATH.
  /// Null means `mosh-server`. Only read when [protocol] is `'mosh'`.
  final String? moshServerPath;

  /// UDP range `mosh-server` is asked to bind, as `start:end`. Null means the
  /// mosh default of 60000:61000.
  final String? moshPortRange;

  final String? colorTag;
  final String? jumpHostId;
  final DateTime createdAt;

  /// Snippet sent into this host's terminal when its session first comes up.
  final String? startupSnippetId;

  /// False hides this host from AI agents (MCP) entirely.
  final bool mcpVisible;

  /// The most an AI agent may be granted here: `readonly`, `guarded`,
  /// `auto` or `autonomous`. Stored in the `mcpDefaultMode` column.
  final String mcpMaxMode;

  /// `user@hostname:port`, the user part omitted when there is none.
  String get address =>
      '${username != null && username!.isNotEmpty ? '$username@' : ''}'
      '$hostname:$port';

  const HostModel({
    required this.id,
    required this.workspaceId,
    this.groupIds = const [],
    this.identityId,
    required this.label,
    required this.hostname,
    this.username,
    this.port = 22,
    this.protocol = 'ssh',
    this.moshServerPath,
    this.moshPortRange,
    this.colorTag,
    this.jumpHostId,
    required this.createdAt,
    this.startupSnippetId,
    this.mcpVisible = true,
    this.mcpMaxMode = 'guarded',
  });

  HostModel copyWith({
    String? id,
    String? workspaceId,
    List<String>? groupIds,
    String? identityId,
    String? label,
    String? hostname,
    String? username,
    int? port,
    String? protocol,
    String? moshServerPath,
    String? moshPortRange,
    String? colorTag,
    String? jumpHostId,
    DateTime? createdAt,
    String? startupSnippetId,
    bool? mcpVisible,
    String? mcpMaxMode,
  }) {
    return HostModel(
      id: id ?? this.id,
      workspaceId: workspaceId ?? this.workspaceId,
      groupIds: groupIds ?? this.groupIds,
      identityId: identityId ?? this.identityId,
      label: label ?? this.label,
      hostname: hostname ?? this.hostname,
      username: username ?? this.username,
      port: port ?? this.port,
      protocol: protocol ?? this.protocol,
      moshServerPath: moshServerPath ?? this.moshServerPath,
      moshPortRange: moshPortRange ?? this.moshPortRange,
      colorTag: colorTag ?? this.colorTag,
      jumpHostId: jumpHostId ?? this.jumpHostId,
      createdAt: createdAt ?? this.createdAt,
      startupSnippetId: startupSnippetId ?? this.startupSnippetId,
      mcpVisible: mcpVisible ?? this.mcpVisible,
      mcpMaxMode: mcpMaxMode ?? this.mcpMaxMode,
    );
  }

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is HostModel &&
          runtimeType == other.runtimeType &&
          id == other.id &&
          workspaceId == other.workspaceId &&
          listEquals(groupIds, other.groupIds) &&
          identityId == other.identityId &&
          label == other.label &&
          hostname == other.hostname &&
          username == other.username &&
          port == other.port &&
          protocol == other.protocol &&
          moshServerPath == other.moshServerPath &&
          moshPortRange == other.moshPortRange &&
          colorTag == other.colorTag &&
          jumpHostId == other.jumpHostId &&
          startupSnippetId == other.startupSnippetId &&
          mcpVisible == other.mcpVisible &&
          mcpMaxMode == other.mcpMaxMode &&
          createdAt == other.createdAt;

  @override
  int get hashCode =>
      id.hashCode ^
      workspaceId.hashCode ^
      Object.hashAll(groupIds) ^
      identityId.hashCode ^
      label.hashCode ^
      hostname.hashCode ^
      username.hashCode ^
      port.hashCode ^
      protocol.hashCode ^
      moshServerPath.hashCode ^
      moshPortRange.hashCode ^
      colorTag.hashCode ^
      jumpHostId.hashCode ^
      startupSnippetId.hashCode ^
      mcpVisible.hashCode ^
      mcpMaxMode.hashCode ^
      createdAt.hashCode;
}

/// Whether [host] should be listed for the free-text search [query].
///
/// Shared so the host list and the pickers that open over it agree on what a
/// query means: an empty query matches everything, and anything else is matched
/// case-insensitively against the fields a person would type from memory — what
/// they called it, where it is, who they log in as, and how.
///
/// [query] is matched as given, so a caller that already lower-cased it is not
/// charged for doing so twice per host.
bool hostMatchesQuery(HostModel host, String query) {
  final needle = query.trim().toLowerCase();
  if (needle.isEmpty) return true;
  return host.label.toLowerCase().contains(needle) ||
      host.hostname.toLowerCase().contains(needle) ||
      (host.username ?? '').toLowerCase().contains(needle) ||
      host.protocol.toLowerCase().contains(needle);
}

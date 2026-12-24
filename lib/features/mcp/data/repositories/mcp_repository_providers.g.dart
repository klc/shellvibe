// GENERATED CODE - DO NOT MODIFY BY HAND

part of 'mcp_repository_providers.dart';

// **************************************************************************
// RiverpodGenerator
// **************************************************************************

// GENERATED CODE - DO NOT MODIFY BY HAND
// ignore_for_file: type=lint, type=warning
/// Auto-disposing provider for [McpClientRepository].

@ProviderFor(mcpClientRepository)
final mcpClientRepositoryProvider = McpClientRepositoryProvider._();

/// Auto-disposing provider for [McpClientRepository].

final class McpClientRepositoryProvider
    extends
        $FunctionalProvider<
          McpClientRepository,
          McpClientRepository,
          McpClientRepository
        >
    with $Provider<McpClientRepository> {
  /// Auto-disposing provider for [McpClientRepository].
  McpClientRepositoryProvider._()
    : super(
        from: null,
        argument: null,
        retry: null,
        name: r'mcpClientRepositoryProvider',
        isAutoDispose: true,
        dependencies: null,
        $allTransitiveDependencies: null,
      );

  @override
  String debugGetCreateSourceHash() => _$mcpClientRepositoryHash();

  @$internal
  @override
  $ProviderElement<McpClientRepository> $createElement(
    $ProviderPointer pointer,
  ) => $ProviderElement(pointer);

  @override
  McpClientRepository create(Ref ref) {
    return mcpClientRepository(ref);
  }

  /// {@macro riverpod.override_with_value}
  Override overrideWithValue(McpClientRepository value) {
    return $ProviderOverride(
      origin: this,
      providerOverride: $SyncValueProvider<McpClientRepository>(value),
    );
  }
}

String _$mcpClientRepositoryHash() =>
    r'b361747d6729e595a46178503f67fc8eea5e7474';

/// Provider for [McpGrantRepository]. `keepAlive`: it holds the "this session"
/// grants, which must last as long as the connections they belong to.

@ProviderFor(mcpGrantRepository)
final mcpGrantRepositoryProvider = McpGrantRepositoryProvider._();

/// Provider for [McpGrantRepository]. `keepAlive`: it holds the "this session"
/// grants, which must last as long as the connections they belong to.

final class McpGrantRepositoryProvider
    extends
        $FunctionalProvider<
          McpGrantRepository,
          McpGrantRepository,
          McpGrantRepository
        >
    with $Provider<McpGrantRepository> {
  /// Provider for [McpGrantRepository]. `keepAlive`: it holds the "this session"
  /// grants, which must last as long as the connections they belong to.
  McpGrantRepositoryProvider._()
    : super(
        from: null,
        argument: null,
        retry: null,
        name: r'mcpGrantRepositoryProvider',
        isAutoDispose: false,
        dependencies: null,
        $allTransitiveDependencies: null,
      );

  @override
  String debugGetCreateSourceHash() => _$mcpGrantRepositoryHash();

  @$internal
  @override
  $ProviderElement<McpGrantRepository> $createElement(
    $ProviderPointer pointer,
  ) => $ProviderElement(pointer);

  @override
  McpGrantRepository create(Ref ref) {
    return mcpGrantRepository(ref);
  }

  /// {@macro riverpod.override_with_value}
  Override overrideWithValue(McpGrantRepository value) {
    return $ProviderOverride(
      origin: this,
      providerOverride: $SyncValueProvider<McpGrantRepository>(value),
    );
  }
}

String _$mcpGrantRepositoryHash() =>
    r'b2357954d661d6d8bc46fcaa7726f011eefddd40';

/// Auto-disposing provider for [McpApprovalRepository].

@ProviderFor(mcpApprovalRepository)
final mcpApprovalRepositoryProvider = McpApprovalRepositoryProvider._();

/// Auto-disposing provider for [McpApprovalRepository].

final class McpApprovalRepositoryProvider
    extends
        $FunctionalProvider<
          McpApprovalRepository,
          McpApprovalRepository,
          McpApprovalRepository
        >
    with $Provider<McpApprovalRepository> {
  /// Auto-disposing provider for [McpApprovalRepository].
  McpApprovalRepositoryProvider._()
    : super(
        from: null,
        argument: null,
        retry: null,
        name: r'mcpApprovalRepositoryProvider',
        isAutoDispose: true,
        dependencies: null,
        $allTransitiveDependencies: null,
      );

  @override
  String debugGetCreateSourceHash() => _$mcpApprovalRepositoryHash();

  @$internal
  @override
  $ProviderElement<McpApprovalRepository> $createElement(
    $ProviderPointer pointer,
  ) => $ProviderElement(pointer);

  @override
  McpApprovalRepository create(Ref ref) {
    return mcpApprovalRepository(ref);
  }

  /// {@macro riverpod.override_with_value}
  Override overrideWithValue(McpApprovalRepository value) {
    return $ProviderOverride(
      origin: this,
      providerOverride: $SyncValueProvider<McpApprovalRepository>(value),
    );
  }
}

String _$mcpApprovalRepositoryHash() =>
    r'c349c27d597c14f2fa0d5f4278be79b73659278c';

/// Auto-disposing provider for [McpAuditRepository].

@ProviderFor(mcpAuditRepository)
final mcpAuditRepositoryProvider = McpAuditRepositoryProvider._();

/// Auto-disposing provider for [McpAuditRepository].

final class McpAuditRepositoryProvider
    extends
        $FunctionalProvider<
          McpAuditRepository,
          McpAuditRepository,
          McpAuditRepository
        >
    with $Provider<McpAuditRepository> {
  /// Auto-disposing provider for [McpAuditRepository].
  McpAuditRepositoryProvider._()
    : super(
        from: null,
        argument: null,
        retry: null,
        name: r'mcpAuditRepositoryProvider',
        isAutoDispose: true,
        dependencies: null,
        $allTransitiveDependencies: null,
      );

  @override
  String debugGetCreateSourceHash() => _$mcpAuditRepositoryHash();

  @$internal
  @override
  $ProviderElement<McpAuditRepository> $createElement(
    $ProviderPointer pointer,
  ) => $ProviderElement(pointer);

  @override
  McpAuditRepository create(Ref ref) {
    return mcpAuditRepository(ref);
  }

  /// {@macro riverpod.override_with_value}
  Override overrideWithValue(McpAuditRepository value) {
    return $ProviderOverride(
      origin: this,
      providerOverride: $SyncValueProvider<McpAuditRepository>(value),
    );
  }
}

String _$mcpAuditRepositoryHash() =>
    r'e2741e6719631dc2ac8314d37cf92eecb6ba5718';

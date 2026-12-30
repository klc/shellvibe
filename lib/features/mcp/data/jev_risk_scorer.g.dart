// GENERATED CODE - DO NOT MODIFY BY HAND

part of 'jev_risk_scorer.dart';

// **************************************************************************
// RiverpodGenerator
// **************************************************************************

// GENERATED CODE - DO NOT MODIFY BY HAND
// ignore_for_file: type=lint, type=warning

@ProviderFor(jevRiskScorer)
final jevRiskScorerProvider = JevRiskScorerProvider._();

final class JevRiskScorerProvider
    extends $FunctionalProvider<JevRiskScorer, JevRiskScorer, JevRiskScorer>
    with $Provider<JevRiskScorer> {
  JevRiskScorerProvider._()
    : super(
        from: null,
        argument: null,
        retry: null,
        name: r'jevRiskScorerProvider',
        isAutoDispose: false,
        dependencies: null,
        $allTransitiveDependencies: null,
      );

  @override
  String debugGetCreateSourceHash() => _$jevRiskScorerHash();

  @$internal
  @override
  $ProviderElement<JevRiskScorer> $createElement($ProviderPointer pointer) =>
      $ProviderElement(pointer);

  @override
  JevRiskScorer create(Ref ref) {
    return jevRiskScorer(ref);
  }

  /// {@macro riverpod.override_with_value}
  Override overrideWithValue(JevRiskScorer value) {
    return $ProviderOverride(
      origin: this,
      providerOverride: $SyncValueProvider<JevRiskScorer>(value),
    );
  }
}

String _$jevRiskScorerHash() => r'410e020a118a55dad61a97de550d5de2fd40caaa';

/// Whether this device has a Jev API key. Invalidate after changing it.

@ProviderFor(jevKeySaved)
final jevKeySavedProvider = JevKeySavedProvider._();

/// Whether this device has a Jev API key. Invalidate after changing it.

final class JevKeySavedProvider
    extends $FunctionalProvider<AsyncValue<bool>, bool, FutureOr<bool>>
    with $FutureModifier<bool>, $FutureProvider<bool> {
  /// Whether this device has a Jev API key. Invalidate after changing it.
  JevKeySavedProvider._()
    : super(
        from: null,
        argument: null,
        retry: null,
        name: r'jevKeySavedProvider',
        isAutoDispose: true,
        dependencies: null,
        $allTransitiveDependencies: null,
      );

  @override
  String debugGetCreateSourceHash() => _$jevKeySavedHash();

  @$internal
  @override
  $FutureProviderElement<bool> $createElement($ProviderPointer pointer) =>
      $FutureProviderElement(pointer);

  @override
  FutureOr<bool> create(Ref ref) {
    return jevKeySaved(ref);
  }
}

String _$jevKeySavedHash() => r'4649ab46aa32ae18ce53016587712cb6a8e7276a';

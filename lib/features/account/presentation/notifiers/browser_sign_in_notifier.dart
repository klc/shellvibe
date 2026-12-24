import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../../core/api/api_exception.dart';
import '../../data/account_api.dart';
import 'account_notifier.dart';

/// Where a browser sign-in stands: idle, starting, waiting on [pending], or
/// ended with [error].
@immutable
final class BrowserSignInState {
  final bool starting;
  final BrowserSignIn? pending;
  final String? error;

  const BrowserSignInState({this.starting = false, this.pending, this.error});
}

/// Waits for a browser sign-in to be approved.
///
/// Kept apart from the settings screen because the person is in the browser
/// meanwhile: long enough for the vault to lock and take that screen down,
/// which used to end the wait and drop the approval without a word.
final browserSignInProvider =
    NotifierProvider<BrowserSignInNotifier, BrowserSignInState>(
      BrowserSignInNotifier.new,
    );

class BrowserSignInNotifier extends Notifier<BrowserSignInState> {
  @override
  BrowserSignInState build() => const BrowserSignInState();

  /// Opens a request and starts polling it until it is approved, denied,
  /// expired or cancelled. Returns it so the caller can open its page, or
  /// null when it could not be opened.
  Future<BrowserSignIn?> start() async {
    final account = ref.read(accountProvider.notifier);
    state = const BrowserSignInState(starting: true);
    try {
      final request = await account.startBrowserSignIn();
      if (!ref.mounted) return null;
      state = BrowserSignInState(pending: request);
      unawaited(_wait(account, request));
      return request;
    } on Object catch (e) {
      if (ref.mounted) state = BrowserSignInState(error: _messageFor(e));
      return null;
    }
  }

  void cancel() => state = const BrowserSignInState();

  Future<void> _wait(AccountNotifier account, BrowserSignIn request) async {
    bool gone() => !ref.mounted || !identical(state.pending, request);

    String? error;
    try {
      // The server ends the request after ten minutes, but only a server it
      // can reach can say so.
      final deadline = DateTime.now().add(const Duration(minutes: 10));
      while (true) {
        await Future<void>.delayed(request.interval);
        if (gone()) return;
        if (DateTime.now().isAfter(deadline)) {
          error = 'The sign-in link expired. Sign in again.';
          break;
        }
        try {
          if (await account.pollBrowserSignIn(request)) break;
        } on ApiTransportException {
          // The person is in the browser; a dropped poll is worth another try.
        } on ApiException catch (e) {
          if (!e.isThrottled) rethrow;
          await Future<void>.delayed(
            Duration(seconds: e.retryAfterSeconds ?? 10),
          );
        }
      }
    } on Object catch (e) {
      error = _messageFor(e);
    }
    if (!gone()) state = BrowserSignInState(error: error);
  }

  /// Turns a failure into one sentence the user can act on.
  ///
  /// Branches on `code` only. The server's `message` is a debug summary and the
  /// contract explicitly does not keep it stable.
  String _messageFor(Object error) {
    if (error is ApiTransportException) {
      return error.timedOut
          ? 'The server did not answer in time.'
          : 'The server could not be reached.';
    }
    if (error is! ApiException) {
      debugPrint('Sign-in failed: $error');
      return 'Something went wrong. Please try again.';
    }

    if (error.code == ApiErrorCode.signInDenied) {
      return 'The sign-in was denied in the browser.';
    }

    if (error.code == ApiErrorCode.signInExpired) {
      return 'The sign-in link expired. Sign in again.';
    }

    if (error.isThrottled) {
      final seconds = error.retryAfterSeconds;

      return seconds == null
          ? 'Too many attempts. Wait a moment and try again.'
          : 'Too many attempts. Try again in $seconds seconds.';
    }

    return 'Sign-in failed (${error.code}).'
        '${error.requestId == null ? '' : ' Reference: ${error.requestId}.'}';
  }
}

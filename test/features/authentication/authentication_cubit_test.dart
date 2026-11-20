import 'dart:async';

import 'package:field_service/features/authentication/domain/entities/app_user.dart';
import 'package:field_service/features/authentication/domain/entities/auth_session_event.dart';
import 'package:field_service/features/authentication/domain/usecases/clear_local_session.dart';
import 'package:field_service/features/authentication/domain/usecases/get_current_user.dart';
import 'package:field_service/features/authentication/domain/usecases/sign_in.dart';
import 'package:field_service/features/authentication/domain/usecases/sign_out.dart';
import 'package:field_service/features/authentication/domain/usecases/update_password.dart';
import 'package:field_service/features/authentication/domain/usecases/watch_auth_state_changes.dart';
import 'package:field_service/features/authentication/presentation/cubit/authentication_cubit.dart';
import 'package:field_service/features/authentication/presentation/cubit/authentication_state.dart';
import 'package:field_service/features/authentication/presentation/utils/authentication_error_mapper.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:supabase_flutter/supabase_flutter.dart' show AuthException;

import '../../support/test_authentication_repository.dart';

void main() {
  late TestAuthenticationRepository repository;
  late AuthenticationCubit cubit;

  setUp(() {
    repository = TestAuthenticationRepository()..currentUser = adminUser;
    cubit = AuthenticationCubit(
      signIn: SignIn(repository),
      signOut: SignOut(repository),
      clearLocalSession: ClearLocalSession(repository),
      getCurrentUser: GetCurrentUser(repository),
      updatePassword: UpdatePassword(repository),
      watchAuthStateChanges: WatchAuthStateChanges(repository),
    );
  });

  tearDown(() async {
    await cubit.close();
    await repository.dispose();
  });

  test(
    'signOut calls the existing use case/repository and clears user',
    () async {
      await cubit.checkCurrentUser();
      expect(cubit.state.isAuthenticated, isTrue);
      await cubit.signOut();
      expect(repository.signOutCalls, 1);
      expect(repository.currentUser, isNull);
      expect(cubit.state.status, AuthenticationStatus.unauthenticated);
      expect(cubit.state.user, isNull);
    },
  );

  test(
    'successful signOut updates state even if the auth event is delayed',
    () async {
      repository.emitSignOutEvent = false;
      await cubit.checkCurrentUser();
      await cubit.signOut();
      expect(cubit.state.status, AuthenticationStatus.unauthenticated);
      expect(cubit.state.user, isNull);
    },
  );

  test(
    'clears the local session and account state after account deletion',
    () async {
      await cubit.checkCurrentUser();

      await cubit.clearDeletedOrInvalidAccountSession();

      expect(repository.clearLocalSessionCalls, 1);
      expect(repository.signOutCalls, 0);
      expect(repository.currentUser, isNull);
      expect(cubit.state.status, AuthenticationStatus.unauthenticated);
      expect(cubit.state.user, isNull);
    },
  );

  test('an out-of-band signedOut event updates the shared state', () async {
    await cubit.checkCurrentUser();
    repository.events.add(AuthSessionEvent.signedOut);
    expect(cubit.state.status, AuthenticationStatus.unauthenticated);
    expect(cubit.state.user, isNull);
  });

  test('late startup lookup cannot undo an explicit logout', () async {
    final lookup = Completer<AppUser?>();
    repository.pendingLookup = lookup.future;
    final restoring = cubit.checkCurrentUser();
    await cubit.signOut();
    lookup.complete(adminUser);
    await restoring;
    expect(cubit.state.status, AuthenticationStatus.unauthenticated);
    expect(cubit.state.user, isNull);
  });

  test('late lookup cannot undo an out-of-band signedOut', () async {
    final lookup = Completer<AppUser?>();
    repository.pendingLookup = lookup.future;
    final restoring = cubit.checkCurrentUser();
    repository.events.add(AuthSessionEvent.signedOut);
    lookup.complete(adminUser);
    await restoring;
    expect(cubit.state.status, AuthenticationStatus.unauthenticated);
    expect(cubit.state.user, isNull);
  });

  test(
    'late form signIn cannot restore a session ended in the meantime',
    () async {
      final login = Completer<AppUser>();
      repository.pendingSignIn = login.future;
      final signingIn = cubit.signIn(email: adminUser.email, password: 'test');
      await cubit.signOut();
      login.complete(adminUser);
      await signingIn;
      expect(cubit.state.status, AuthenticationStatus.unauthenticated);
      expect(cubit.state.user, isNull);
    },
  );

  test('recovery wins over an in-flight employee lookup', () async {
    final lookup = Completer<AppUser?>();
    repository.pendingLookup = lookup.future;
    final restoring = cubit.checkCurrentUser();
    repository.events.add(AuthSessionEvent.passwordRecovery);
    lookup.complete(adminUser);
    await restoring;
    expect(cubit.state.status, AuthenticationStatus.passwordRecovery);
    expect(cubit.state.user, isNull);
  });

  test(
    'double logout calls are coalesced while the real request is pending',
    () async {
      await cubit.checkCurrentUser();
      final pending = Completer<void>();
      repository.pendingSignOut = pending;
      final signingOut = cubit.signOut();
      await cubit.signOut();
      repository.events.add(AuthSessionEvent.signedIn);
      expect(repository.signOutCalls, 1);
      expect(repository.currentUserCalls, 1);
      expect(cubit.state.user, adminUser);
      expect(cubit.state.isLoading, isTrue);
      pending.complete();
      await signingOut;
      expect(cubit.state.status, AuthenticationStatus.unauthenticated);
    },
  );

  test(
    'failed logout retains the authenticated employee for a retry',
    () async {
      await cubit.checkCurrentUser();
      repository.signOutError = StateError('network failure');
      await cubit.signOut();
      expect(cubit.state.status, AuthenticationStatus.failure);
      expect(cubit.state.user, adminUser);
      expect(repository.currentUser, adminUser);
      repository.signOutError = null;
      await cubit.signOut();
      expect(repository.signOutCalls, 2);
      expect(cubit.state.status, AuthenticationStatus.unauthenticated);
    },
  );

  test('disposing the owner ignores a late lookup result', () async {
    final lookup = Completer<AppUser?>();
    repository.pendingLookup = lookup.future;
    final restoring = cubit.checkCurrentUser();
    await cubit.close();
    lookup.complete(adminUser);
    await expectLater(restoring, completes);
  });

  group('password recovery update', () {
    const String newPassword = 'NewPassword1!';

    // A recovery deep link has been exchanged for a temporary session.
    void enterRecovery() {
      repository.events.add(AuthSessionEvent.passwordRecovery);
      expect(cubit.state.status, AuthenticationStatus.passwordRecovery);
    }

    // Every status the cubit emits from now on (to prove that no transient
    // `unauthenticated` flashes between saving and the confirmation).
    List<AuthenticationStatus> recordStatuses() {
      final List<AuthenticationStatus> statuses = <AuthenticationStatus>[];
      final StreamSubscription<AuthenticationState> subscription = cubit.stream
          .listen((AuthenticationState state) => statuses.add(state.status));
      addTearDown(subscription.cancel);
      return statuses;
    }

    Future<void> nextEventLoopTurns() async {
      for (int i = 0; i < 3; i++) {
        await Future<void>.delayed(Duration.zero);
      }
    }

    test('success survives a signedOut delivered during the update', () async {
      enterRecovery();
      final List<AuthenticationStatus> statuses = recordStatuses();
      repository.recoverySignOutDelivery = RecoverySignOutDelivery.duringUpdate;

      await cubit.updatePassword(newPassword: newPassword);
      await nextEventLoopTurns();

      expect(repository.updatePasswordCalls, 1);
      expect(repository.recoverySignedOutEvents, 1);
      // Ending the recovery session is not a user sign-out.
      expect(repository.signOutCalls, 0);
      expect(repository.currentUser, isNull);
      expect(cubit.state.status, AuthenticationStatus.passwordResetSuccess);
      expect(cubit.state.user, isNull);
      expect(statuses, <AuthenticationStatus>[
        AuthenticationStatus.loading,
        AuthenticationStatus.passwordResetSuccess,
      ]);
    });

    test('success survives a signedOut delivered after the update', () async {
      enterRecovery();
      final List<AuthenticationStatus> statuses = recordStatuses();
      repository.recoverySignOutDelivery = RecoverySignOutDelivery.afterUpdate;

      await cubit.updatePassword(newPassword: newPassword);
      // The provider event has not arrived yet when the update returns.
      expect(repository.recoverySignedOutEvents, 0);
      expect(cubit.state.status, AuthenticationStatus.passwordResetSuccess);

      await nextEventLoopTurns();

      expect(repository.recoverySignedOutEvents, 1);
      expect(repository.signOutCalls, 0);
      expect(cubit.state.status, AuthenticationStatus.passwordResetSuccess);
      expect(cubit.state.user, isNull);
      expect(statuses, <AuthenticationStatus>[
        AuthenticationStatus.loading,
        AuthenticationStatus.passwordResetSuccess,
      ]);
    });

    test('the confirmation stays until the user returns to login', () async {
      enterRecovery();
      repository.recoverySignOutDelivery = RecoverySignOutDelivery.afterUpdate;

      await cubit.updatePassword(newPassword: newPassword);
      await nextEventLoopTurns();
      expect(cubit.state.status, AuthenticationStatus.passwordResetSuccess);

      // "Back to Sign In" on the success view.
      cubit.clearFeedback();

      expect(cubit.state.status, AuthenticationStatus.unauthenticated);
      expect(cubit.state.user, isNull);
    });

    test('a failed update keeps the recovery session and reports the error, '
        'and a retry can still succeed', () async {
      enterRecovery();
      repository.updatePasswordError = const AuthException(
        'Password is too weak',
        code: 'weak_password',
      );

      await cubit.updatePassword(newPassword: newPassword);
      await nextEventLoopTurns();

      expect(cubit.state.status, AuthenticationStatus.failure);
      expect(cubit.state.errorCode, AuthErrorCode.weakPassword);
      expect(repository.recoverySignedOutEvents, 0);
      expect(repository.signOutCalls, 0);
      expect(repository.currentUser, adminUser);

      repository.updatePasswordError = null;
      repository.recoverySignOutDelivery = RecoverySignOutDelivery.afterUpdate;
      await cubit.updatePassword(newPassword: newPassword);
      await nextEventLoopTurns();

      expect(repository.updatePasswordCalls, 2);
      expect(cubit.state.status, AuthenticationStatus.passwordResetSuccess);
    });

    test('after a failed update a real signedOut is not ignored', () async {
      enterRecovery();
      repository.updatePasswordError = const AuthException(
        'Password is too weak',
        code: 'weak_password',
      );
      await cubit.updatePassword(newPassword: newPassword);
      expect(cubit.state.status, AuthenticationStatus.failure);

      repository.events.add(AuthSessionEvent.signedOut);

      expect(cubit.state.status, AuthenticationStatus.unauthenticated);
      expect(cubit.state.user, isNull);
    });

    test('a signedOut during an update that then fails is applied with the '
        'error, never swallowed', () async {
      // An authenticated employee whose recovery screen was opened directly
      // (enterPasswordRecoveryMode keeps the user in state).
      await cubit.checkCurrentUser();
      cubit.enterPasswordRecoveryMode();
      expect(cubit.state.user, adminUser);
      final Completer<void> pending = Completer<void>();
      repository.pendingUpdatePassword = pending;
      repository.updatePasswordError = const AuthException(
        'Session not found',
        code: 'session_not_found',
      );

      final Future<void> updating = cubit.updatePassword(
        newPassword: newPassword,
      );
      // The session ends out of band while the request is in flight.
      repository.events.add(AuthSessionEvent.signedOut);
      pending.complete();
      await updating;

      expect(cubit.state.status, AuthenticationStatus.failure);
      expect(cubit.state.errorCode, AuthErrorCode.recoverySessionExpired);
      expect(cubit.state.user, isNull);

      // Nothing remains "expected": the next signedOut is handled normally.
      repository.events.add(AuthSessionEvent.signedOut);
      expect(cubit.state.status, AuthenticationStatus.unauthenticated);
    });

    test('only one signedOut is absorbed per successful update', () async {
      enterRecovery();
      repository.recoverySignOutDelivery = RecoverySignOutDelivery.afterUpdate;
      await cubit.updatePassword(newPassword: newPassword);
      await nextEventLoopTurns();
      expect(cubit.state.status, AuthenticationStatus.passwordResetSuccess);

      // A second, unrelated signedOut is a real session change.
      repository.events.add(AuthSessionEvent.signedOut);

      expect(cubit.state.status, AuthenticationStatus.unauthenticated);
    });

    test('an expected signedOut that never arrives cannot swallow a later '
        'sign-out of a normal session', () async {
      enterRecovery();
      repository.recoverySignOutDelivery = RecoverySignOutDelivery.none;
      await cubit.updatePassword(newPassword: newPassword);
      await nextEventLoopTurns();
      expect(cubit.state.status, AuthenticationStatus.passwordResetSuccess);

      cubit.clearFeedback();
      await cubit.signIn(email: adminUser.email, password: newPassword);
      expect(cubit.state.isAuthenticated, isTrue);

      repository.events.add(AuthSessionEvent.signedOut);

      expect(cubit.state.status, AuthenticationStatus.unauthenticated);
      expect(cubit.state.user, isNull);
    });

    test('normal sign-out after a completed recovery is unaffected', () async {
      enterRecovery();
      await cubit.updatePassword(newPassword: newPassword);
      cubit.clearFeedback();
      await cubit.signIn(email: adminUser.email, password: newPassword);
      expect(cubit.state.isAuthenticated, isTrue);

      await cubit.signOut();

      expect(repository.signOutCalls, 1);
      expect(cubit.state.status, AuthenticationStatus.unauthenticated);
      expect(cubit.state.user, isNull);
    });

    test(
      'a repeated submit while saving does not start a second update',
      () async {
        enterRecovery();
        final Completer<void> pending = Completer<void>();
        repository.pendingUpdatePassword = pending;
        repository.recoverySignOutDelivery =
            RecoverySignOutDelivery.afterUpdate;

        final Future<void> first = cubit.updatePassword(
          newPassword: newPassword,
        );
        await cubit.updatePassword(newPassword: newPassword);
        pending.complete();
        await first;
        await nextEventLoopTurns();

        expect(repository.updatePasswordCalls, 1);
        expect(cubit.state.status, AuthenticationStatus.passwordResetSuccess);
      },
    );
  });
}

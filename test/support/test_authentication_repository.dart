import 'dart:async';

import 'package:field_service/features/authentication/domain/entities/account_deletion_preview.dart';
import 'package:field_service/features/authentication/domain/entities/app_user.dart';
import 'package:field_service/features/authentication/domain/entities/auth_session_event.dart';
import 'package:field_service/features/authentication/domain/repositories/authentication_repository.dart';

const AppUser adminUser = AppUser(
  id: 'auth-admin-1',
  email: 'admin@example.com',
  role: 'admin',
);
const AppUser technicianUser = AppUser(
  id: 'auth-technician-1',
  email: 'technician@example.com',
  role: 'technician',
);

/// When the fake delivers the provider `signedOut` event that ends the
/// temporary password-recovery session after a successful
/// [TestAuthenticationRepository.updatePassword].
enum RecoverySignOutDelivery {
  /// Delivered while `updatePassword` is still running (before it returns).
  duringUpdate,

  /// Delivered only after `updatePassword` has returned (a later event-loop
  /// turn), as Supabase may deliver auth events asynchronously.
  afterUpdate,

  /// Never delivered (e.g. the provider's sign-out request failed silently).
  none,
}

/// Test double only. Production always uses AuthenticationRepositoryImpl.
class TestAuthenticationRepository implements AuthenticationRepository {
  AppUser? currentUser;
  int signOutCalls = 0;
  int clearLocalSessionCalls = 0;
  int currentUserCalls = 0;
  int signInCalls = 0;
  int accountDeletionPreviewCalls = 0;
  int accountDeletionConfirmCalls = 0;
  Object? signOutError;
  Object? accountDeletionPreviewError;
  Object? accountDeletionConfirmError;
  AccountDeletionPreview accountDeletionPreview =
      const AccountDeletionPreview();
  Future<AppUser?>? pendingLookup;
  Future<AppUser>? pendingSignIn;
  Completer<void>? pendingSignOut;
  Completer<void>? pendingAccountDeletionPreview;
  Completer<void>? pendingAccountDeletionConfirm;
  bool emitSignOutEvent = true;

  // Password recovery (kept separate from the user-initiated [signOut]).
  int updatePasswordCalls = 0;
  int recoverySignedOutEvents = 0;
  Object? updatePasswordError;
  Completer<void>? pendingUpdatePassword;
  RecoverySignOutDelivery recoverySignOutDelivery =
      RecoverySignOutDelivery.duringUpdate;

  final StreamController<AuthSessionEvent> events =
      StreamController<AuthSessionEvent>.broadcast(sync: true);

  @override
  Future<AppUser?> getCurrentUser() {
    currentUserCalls++;
    return pendingLookup ?? Future<AppUser?>.value(currentUser);
  }

  @override
  Future<AppUser> signIn({
    required String email,
    required String password,
  }) async {
    signInCalls++;
    if (pendingSignIn != null) {
      return pendingSignIn!;
    }
    currentUser = email == adminUser.email ? adminUser : technicianUser;
    events.add(AuthSessionEvent.signedIn);
    return currentUser!;
  }

  @override
  Future<void> signOut() async {
    signOutCalls++;
    if (pendingSignOut != null) {
      await pendingSignOut!.future;
    }
    if (signOutError != null) {
      throw signOutError!;
    }
    currentUser = null;
    if (emitSignOutEvent) {
      events.add(AuthSessionEvent.signedOut);
    }
  }

  @override
  Future<AppUser?> signUp({
    required String fullName,
    required String email,
    required String password,
  }) async => null;

  @override
  Future<void> sendPasswordResetEmail({required String email}) async {}

  /// Mirrors `AuthenticationRepositoryImpl.updatePassword`: the password is
  /// changed, then the temporary recovery session is ended by the provider,
  /// which emits `signedOut`. This is not a user sign-out, so [signOut] and
  /// [signOutCalls] are never involved. A refused update keeps the recovery
  /// session so the user can retry.
  @override
  Future<void> updatePassword({required String newPassword}) async {
    updatePasswordCalls++;
    if (pendingUpdatePassword != null) {
      await pendingUpdatePassword!.future;
    }
    if (updatePasswordError != null) {
      throw updatePasswordError!;
    }
    events.add(AuthSessionEvent.userUpdated);
    currentUser = null;
    switch (recoverySignOutDelivery) {
      case RecoverySignOutDelivery.duringUpdate:
        _emitRecoverySignedOut();
      case RecoverySignOutDelivery.afterUpdate:
        unawaited(Future<void>.delayed(Duration.zero, _emitRecoverySignedOut));
      case RecoverySignOutDelivery.none:
        break;
    }
  }

  void _emitRecoverySignedOut() {
    if (events.isClosed) {
      return;
    }
    recoverySignedOutEvents++;
    events.add(AuthSessionEvent.signedOut);
  }

  @override
  Future<AccountDeletionPreview> previewAccountDeletion() async {
    accountDeletionPreviewCalls++;
    if (pendingAccountDeletionPreview != null) {
      await pendingAccountDeletionPreview!.future;
    }
    if (accountDeletionPreviewError != null) {
      throw accountDeletionPreviewError!;
    }
    return accountDeletionPreview;
  }

  @override
  Future<void> confirmAccountDeletion() async {
    accountDeletionConfirmCalls++;
    if (pendingAccountDeletionConfirm != null) {
      await pendingAccountDeletionConfirm!.future;
    }
    if (accountDeletionConfirmError != null) {
      throw accountDeletionConfirmError!;
    }
  }

  @override
  Future<void> clearLocalSession() async {
    clearLocalSessionCalls++;
    currentUser = null;
    if (emitSignOutEvent) {
      events.add(AuthSessionEvent.signedOut);
    }
  }

  @override
  Stream<AuthSessionEvent> watchAuthStateChanges() => events.stream;

  Future<void> dispose() => events.close();
}

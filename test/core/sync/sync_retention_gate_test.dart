import 'package:drift/drift.dart' hide isNull, isNotNull;
import 'package:drift/native.dart';
import 'package:field_service/core/database/app_database.dart';
import 'package:field_service/core/network/connectivity_service.dart';
import 'package:field_service/core/network/network_info.dart';
import 'package:field_service/core/sync/drift_sync_queue.dart';
import 'package:field_service/core/sync/sync_handler.dart';
import 'package:field_service/core/sync/sync_manager.dart';
import 'package:field_service/core/sync/sync_operation.dart';
import 'package:flutter_test/flutter_test.dart';

/// FU-2: the sync queue's retention and ownership gate.
///
/// `DriftSyncQueue` only hands an operation to the `SyncManager` when:
/// * the operation is scoped to the signed-in account (`sync_operation_scope`),
/// * its job has an ACTIVE `local_job_retention` row that has not expired,
/// * and that row is not reserved for another account
///   (`authorized_sync_user_id`).
///
/// `claimPending` repeats the same checks in SQL, which closes the window
/// between selection and claim. These tests drive the real queue (in-memory
/// Drift) and the real `SyncManager`. Only the remote handler is a recorder,
/// so "nothing was uploaded" is checked directly.

const String _userA = 'user-a';
const String _userB = 'user-b';

/// Records every operation that reached the backend.
class _RecordingHandler implements SyncOperationHandler {
  final List<String> pushed = <String>[];

  @override
  Future<RemotePushResult> push(SyncOperation operation) async {
    pushed.add(operation.id);
    return const RemotePushResult.ok();
  }
}

class _OnlineNetworkInfo implements NetworkInfo {
  @override
  Future<bool> get isConnected async => true;

  @override
  Stream<bool> get onConnectionChanged => Stream<bool>.value(true);
}

void main() {
  late AppDatabase db;
  late DriftSyncQueue queue;
  late _RecordingHandler handler;
  late ConnectivityService connectivity;
  late SyncManager manager;

  // Controllable clock and session, shared by the queue and the manager the
  // same way production wires them (`offline_module.dart`).
  late DateTime now;
  String? signedInUser;

  setUp(() async {
    now = DateTime.utc(2026, 11, 19, 10);
    signedInUser = _userA;
    db = AppDatabase(NativeDatabase.memory());
    queue = DriftSyncQueue(
      db,
      now: () => now,
      currentUserId: () => signedInUser,
    );
    handler = _RecordingHandler();
    final MutableSyncHandlerRegistry registry = MutableSyncHandlerRegistry()
      ..register(SyncEntityType.job, handler)
      ..register(SyncEntityType.jobFile, handler);
    connectivity = ConnectivityService(networkInfo: _OnlineNetworkInfo());
    await connectivity.start();
    await pumpEventQueue();
    expect(connectivity.isOnline, isTrue);
    manager = SyncManager(
      queue: queue,
      connectivity: connectivity,
      handlers: registry,
      currentUserId: () => signedInUser,
    );
  });

  tearDown(() async {
    await manager.dispose();
    await connectivity.dispose();
    await db.close();
  });

  // --- Operation builders (payloads match the real enqueue sites) ----------

  // Drift stores DateTime with second precision, so space operations one
  // second apart. The queue then orders them by creation time, not by id.
  int sequence = 0;
  DateTime nextCreatedAt() => now.add(Duration(seconds: ++sequence));

  SyncOperation jobUpdate(String id, String jobId) => SyncOperation(
    id: id,
    entityType: SyncEntityType.job,
    entityId: jobId,
    type: SyncOperationType.update,
    payload: const <String, Object?>{'status': 'in_progress'},
    createdAt: nextCreatedAt(),
  );

  SyncOperation fileUpload(String id, String jobId) => SyncOperation(
    id: id,
    entityType: SyncEntityType.jobFile,
    entityId: 'file-$id',
    type: SyncOperationType.upload,
    payload: <String, Object?>{'fileId': 'file-$id', 'jobId': jobId},
    createdAt: nextCreatedAt(),
  );

  SyncOperation jobCreate(String id, String jobId) => SyncOperation(
    id: id,
    entityType: SyncEntityType.job,
    entityId: jobId,
    type: SyncOperationType.create,
    payload: <String, Object?>{'created_at': now.toIso8601String()},
    createdAt: nextCreatedAt(),
  );

  Future<({String status, String? lastError})> rowOf(String id) async {
    final QueryRow row = await db
        .customSelect(
          'SELECT status, last_error FROM sync_queue WHERE id = ?',
          variables: <Variable<Object>>[Variable<String>(id)],
        )
        .getSingle();
    return (
      status: row.read<String>('status'),
      lastError: row.read<String?>('last_error'),
    );
  }

  Future<String?> retentionStateOf(String jobId) async {
    final QueryRow? row = await db
        .customSelect(
          'SELECT retention_state FROM local_job_retention WHERE job_id = ?',
          variables: <Variable<Object>>[Variable<String>(jobId)],
        )
        .getSingleOrNull();
    return row?.read<String>('retention_state');
  }

  /// Server-loaded job (`JobsRepositoryImpl` -> `recordRemoteJob(s)`).
  Future<void> loadedFromServer(String jobId, {required Duration age}) =>
      queue.recordRemoteJob(jobId: jobId, createdAt: now.subtract(age));

  group('missing retention row', () {
    test('job updates and file uploads for a job with no retention row are '
        'held back, never pushed, and not lost', () async {
      await queue.enqueue(jobUpdate('op-update', 'job-unknown'));
      await queue.enqueue(fileUpload('op-upload', 'job-unknown'));

      // Stored as pending (not dropped, not falsely blocked)…
      expect((await rowOf('op-update')).status, 'pending');
      expect((await rowOf('op-upload')).status, 'pending');
      expect(await retentionStateOf('job-unknown'), isNull);

      // …but never selected, and the SQL claim refuses them too.
      expect(await queue.nextPending(), isNull);
      expect(await queue.claimPending('op-update'), isFalse);
      expect(await queue.claimPending('op-upload'), isFalse);

      await manager.processPendingOperations();
      expect(handler.pushed, isEmpty);
      expect((await rowOf('op-update')).status, 'pending');
      expect((await rowOf('op-upload')).status, 'pending');

      // Once the job is loaded from the server (retention registered), the
      // same operations sync in their original order.
      await loadedFromServer('job-unknown', age: const Duration(days: 10));
      await manager.processPendingOperations();
      expect(handler.pushed, <String>['op-update', 'op-upload']);
      expect((await rowOf('op-update')).status, 'synced');
      expect((await rowOf('op-upload')).status, 'synced');
    });
  });

  group('expired retention', () {
    test('an expired job blocks every queued operation terminally, nothing '
        'is pushed, and other jobs keep syncing', () async {
      // Created 400 days ago: the one-calendar-year window ended 35 days ago.
      await loadedFromServer('job-old', age: const Duration(days: 400));
      await loadedFromServer('job-new', age: const Duration(days: 10));
      await queue.enqueue(jobUpdate('op-old-update', 'job-old'));
      await queue.enqueue(fileUpload('op-old-upload', 'job-old'));
      await queue.enqueue(jobUpdate('op-new', 'job-new'));

      // Selection skips the expired job's (older) operations and offers the
      // next eligible one.
      expect((await queue.nextPending())?.id, 'op-new');

      await manager.processPendingOperations();

      expect(handler.pushed, <String>['op-new']);
      for (final String id in <String>['op-old-update', 'op-old-upload']) {
        final row = await rowOf(id);
        expect(row.status, 'blocked', reason: id);
        expect(row.lastError, 'terminal:local_retention_elapsed', reason: id);
      }
      expect(await retentionStateOf('job-old'), 'expired_pending_cleanup');
      expect(await retentionStateOf('job-new'), 'active');

      // The Retry action never revives them.
      await manager.retryFailedOperations();
      expect(handler.pushed, <String>['op-new']);
      expect((await rowOf('op-old-update')).status, 'blocked');
      expect((await rowOf('op-old-upload')).status, 'blocked');

      // New work for the expired job is stored blocked from the start…
      await queue.enqueue(fileUpload('op-late-upload', 'job-old'));
      final late = await rowOf('op-late-upload');
      expect(late.status, 'blocked');
      expect(late.lastError, 'terminal:job_retention_not_active');
      await manager.processPendingOperations();
      expect(handler.pushed, <String>['op-new']);

      // …and once the cleaner has purged the job, it cannot be recreated.
      await db.customStatement(
        "UPDATE local_job_retention SET retention_state = 'purged' "
        "WHERE job_id = 'job-old'",
      );
      await expectLater(
        queue.enqueue(jobUpdate('op-after-purge', 'job-old')),
        throwsStateError,
      );
    });

    test('retention that expires between selection and claim is refused by '
        'the claim itself and never pushed', () async {
      // Expires at 2026-11-19T11:00Z, one hour after "now".
      await queue.recordRemoteJob(
        jobId: 'job-edge',
        createdAt: DateTime.utc(2025, 11, 19, 11),
      );
      await queue.enqueue(jobUpdate('op-edge', 'job-edge'));

      final SyncOperation? selected = await queue.nextPending();
      expect(selected?.id, 'op-edge');

      // The deadline passes before the claim.
      now = DateTime.utc(2026, 11, 19, 11, 0, 1);
      expect(await queue.claimPending('op-edge'), isFalse);
      // A fresh selection no longer offers it either.
      expect(await queue.nextPending(), isNull);

      await manager.processPendingOperations();
      expect(handler.pushed, isEmpty);
      expect((await rowOf('op-edge')).status, 'blocked');
      expect(await retentionStateOf('job-edge'), 'expired_pending_cleanup');
    });
  });

  group('per-user scoping', () {
    test('operations queued by one account are never pushed, counted or '
        'retried by another account', () async {
      await loadedFromServer('job-shared', age: const Duration(days: 5));

      // Account A queues two changes; one has already failed once.
      await queue.enqueue(jobUpdate('op-a-pending', 'job-shared'));
      await queue.enqueue(fileUpload('op-a-failed', 'job-shared'));
      expect(await queue.claimPending('op-a-failed'), isTrue);
      await queue.markFailed('op-a-failed', errorMessage: 'Network error.');

      // Account B signs in on the same device.
      signedInUser = _userB;
      expect(await queue.nextPending(), isNull);
      expect(await queue.claimPending('op-a-pending'), isFalse);
      expect(await queue.pendingCount(), 0);
      expect(await queue.failedCount(), 0);
      expect(await queue.recentFailures(), isEmpty);
      expect(await queue.unfinishedEntityIds(SyncEntityType.job), isEmpty);

      await manager.processPendingOperations();
      await queue.requeueFailed();
      await manager.retryFailedOperations();
      expect(handler.pushed, isEmpty);
      expect((await rowOf('op-a-pending')).status, 'pending');
      expect((await rowOf('op-a-failed')).status, 'failed');

      // Back to account A: its own work syncs.
      signedInUser = _userA;
      expect(await queue.pendingCount(), 1);
      expect(await queue.failedCount(), 1);
      await manager.processPendingOperations();
      await manager.retryFailedOperations();
      expect(handler.pushed, <String>['op-a-pending', 'op-a-failed']);
    });

    test('a job created offline by one account is synced only by that '
        'account (authorized_sync_user_id)', () async {
      await queue.enqueue(jobCreate('op-create', 'job-of-a'));

      // B queues its own change for A's offline-created job. The operation
      // is B's, but the job's retention is reserved for A.
      signedInUser = _userB;
      await queue.enqueue(jobUpdate('op-b-update', 'job-of-a'));
      expect((await rowOf('op-b-update')).status, 'pending');
      expect(await queue.nextPending(), isNull);
      expect(await queue.claimPending('op-b-update'), isFalse);
      await manager.processPendingOperations();
      expect(handler.pushed, isEmpty);

      // A syncs its create; B's change is never pushed under A either,
      // because the operation belongs to B. While A's create is in flight,
      // nothing else is offered to A.
      signedInUser = _userA;
      expect((await queue.nextPending())?.id, 'op-create');
      expect(await queue.claimPending('op-create'), isTrue);
      expect(await queue.nextPending(), isNull);
      await queue.releaseInFlight('op-create');
      await manager.processPendingOperations();
      expect(handler.pushed, <String>['op-create']);
      expect((await rowOf('op-b-update')).status, 'pending');

      signedInUser = _userB;
      await manager.processPendingOperations();
      expect(handler.pushed, <String>['op-create']);
    });

    test('nothing is selected or pushed while signed out', () async {
      await loadedFromServer('job-1', age: const Duration(days: 1));
      await queue.enqueue(jobUpdate('op-1', 'job-1'));

      signedInUser = null;
      expect(await queue.nextPending(), isNull);
      expect(await queue.claimPending('op-1'), isFalse);
      await manager.processPendingOperations();
      expect(handler.pushed, isEmpty);
      expect((await rowOf('op-1')).status, 'pending');
    });

    test('legacy rows without an ownership scope stay quarantined', () async {
      await loadedFromServer('job-legacy', age: const Duration(days: 1));
      // A row written before ownership scoping existed: no
      // `sync_operation_scope` entry, so its owner is unknown.
      await db
          .into(db.syncQueueTable)
          .insert(
            SyncQueueTableCompanion.insert(
              id: 'op-legacy',
              entityType: SyncEntityType.job.name,
              entityId: 'job-legacy',
              operation: SyncOperationType.update.name,
              payload: '{}',
              createdAt: now,
              updatedAt: now,
            ),
          );

      expect(await queue.nextPending(), isNull);
      expect(await queue.claimPending('op-legacy'), isFalse);
      await manager.processPendingOperations();
      expect(handler.pushed, isEmpty);
      expect((await rowOf('op-legacy')).status, 'pending');
    });
  });
}

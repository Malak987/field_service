import 'dart:async';
import 'dart:io';

import 'package:drift/drift.dart' hide isNull, isNotNull;
import 'package:drift/native.dart';
import 'package:field_service/core/database/app_database.dart';
import 'package:field_service/core/database/tables/job_files_table.dart';
import 'package:field_service/core/network/connectivity_service.dart';
import 'package:field_service/core/network/network_info.dart';
import 'package:field_service/core/storage/app_file_storage.dart';
import 'package:field_service/core/storage/local_file_storage.dart';
import 'package:field_service/core/sync/drift_sync_queue.dart';
import 'package:field_service/core/sync/sync_handler.dart';
import 'package:field_service/core/sync/sync_manager.dart';
import 'package:field_service/core/sync/sync_operation.dart';
import 'package:field_service/features/jobs/data/datasources/job_files_remote_data_source.dart';
import 'package:field_service/features/jobs/data/sync/job_file_sync_handler.dart';
import 'package:field_service/features/jobs/domain/entities/job_file.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import '../../support/test_photos.dart';

/// FU-1: defence in depth for job-file uploads.
///
/// `JobFileSyncHandler` asks `authorize_job_file_upload` before it sends any
/// bytes, but that preflight can race with the job being unassigned, expired
/// or deleted. The Storage policy and the `register_job_file` RPC therefore
/// repeat the check (see the handler and
/// `supabase/proposals/job_expiry_enforcement_remediation.sql`). These tests
/// cover what happens when the preflight passes and Storage or the RPC
/// refuses afterwards.
///
/// Only the backend is faked. The handler, `LocalFileStorage`,
/// `AppFileStorage` (temp directory), the Drift `SyncQueue` with its
/// retention and ownership rules, and the shared `SyncManager` are all real.
/// The handler and every authorization check run unchanged.

const String _technicianUserId = 'user-tech';

/// The exact errors the server raises (`RAISE EXCEPTION ... ERRCODE='P0001'`).
const PostgrestException _jobExpired = PostgrestException(
  message: 'JOB_EXPIRED: this job is no longer writable.',
  code: 'P0001',
);
const PostgrestException _jobDeleted = PostgrestException(
  message: 'JOB_DELETED: job does not exist.',
  code: 'P0001',
);

/// What Supabase Storage returns when an `INSERT`/upsert on
/// `storage.objects` is denied by RLS. The text is deliberately generic,
/// which is why the handler re-checks the authoritative job state.
const StorageException _storagePolicyDenial = StorageException(
  'new row violates row-level security policy',
  error: 'Unauthorized',
  statusCode: '403',
);

/// Backend fake: Storage + `authorize_job_file_upload` + `register_job_file`.
///
/// The preflight outcome is scripted per job and per call, so a test can make
/// the first check pass and a later re-check report something else. That is
/// the race a real server can produce.
class _PolicyEnforcingRemote implements JobFilesRemoteDataSource {
  /// Ordered log of every backend call, e.g. `authorize:job-1`.
  final List<String> calls = <String>[];

  /// Per job: outcomes for successive `authorize_job_file_upload` calls.
  /// `null` means "allowed". Once a job's script is used up, calls pass.
  final Map<String, List<Object?>> authorizeScript = <String, List<Object?>>{};

  /// Jobs whose Storage policy currently denies object writes.
  final Set<String> storageRefusesJobs = <String>{};

  /// When set, `register_job_file` raises this error.
  Object? registerError;

  /// Storage objects by path (upsert semantics: same path overwrites).
  final Map<String, List<int>> objects = <String, List<int>>{};

  /// `job_files` rows by file id.
  final Map<String, Map<String, Object?>> files =
      <String, Map<String, Object?>>{};

  /// `job_events` rows appended by the RPC.
  final List<Map<String, Object?>> events = <Map<String, Object?>>[];

  List<String> callsFor(String jobId) =>
      calls.where((String c) => c.endsWith(':$jobId')).toList();

  @override
  Future<void> authorizeJobFileUpload({required String jobId}) async {
    calls.add('authorize:$jobId');
    final List<Object?>? script = authorizeScript[jobId];
    if (script != null && script.isNotEmpty) {
      final Object? outcome = script.removeAt(0);
      if (outcome != null) throw outcome;
    }
  }

  @override
  Future<void> uploadPhotoBytes({
    required String storagePath,
    required List<int> bytes,
    String? mimeType,
  }) async {
    final String jobId = storagePath.split('/')[1];
    calls.add('upload:$jobId');
    if (storageRefusesJobs.contains(jobId)) throw _storagePolicyDenial;
    objects[storagePath] = bytes;
  }

  @override
  Future<void> registerJobFile({
    required String fileId,
    required String jobId,
    required String fileType,
    required String storagePath,
    required String fileName,
    String? mimeType,
    int? sizeBytes,
    required DateTime capturedAt,
  }) async {
    calls.add('register:$jobId');
    final Object? error = registerError;
    if (error != null) throw error;
    if (files.containsKey(fileId)) return; // idempotent replay
    files[fileId] = <String, Object?>{
      'id': fileId,
      'job_id': jobId,
      'file_type': fileType,
      'storage_path': storagePath,
      'captured_at': capturedAt,
    };
    events.add(<String, Object?>{
      'job_id': jobId,
      'event_type': '${fileType}_photo_captured',
      'occurred_at': capturedAt,
    });
  }

  @override
  Future<List<JobFile>> getJobFilesByType(String jobId, String fileType) =>
      throw UnimplementedError('Not used by the upload path.');

  @override
  Future<List<JobFile>> getJobBeforePhotos(String jobId) =>
      throw UnimplementedError('Not used by the upload path.');

  @override
  Future<Uint8List> downloadPhotoBytes(String storagePath) =>
      throw UnimplementedError('Not used by the upload path.');
}

/// Connectivity that is online from the first probe on.
class _OnlineNetworkInfo implements NetworkInfo {
  @override
  Future<bool> get isConnected async => true;

  @override
  Stream<bool> get onConnectionChanged => Stream<bool>.value(true);
}

void main() {
  late Directory tempDir;
  late AppDatabase db;
  late DriftSyncQueue queue;
  late AppFileStorage fileStorage;
  late LocalFileStorage localFiles;
  late _PolicyEnforcingRemote remote;
  late ConnectivityService connectivity;
  late SyncManager manager;

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('job_file_refusal');
    db = AppDatabase(NativeDatabase.memory());
    queue = DriftSyncQueue(db, currentUserId: () => _technicianUserId);
    fileStorage = AppFileStorage(baseDirectory: tempDir);

    // A strictly increasing capture clock, so the queue order (by createdAt)
    // is deterministic when several photos are captured in one test.
    DateTime clock = DateTime.utc(2026, 11, 19, 8);
    localFiles = LocalFileStorage(
      fileStorage: fileStorage,
      database: db,
      syncQueue: queue,
      now: () => clock = clock.add(const Duration(seconds: 1)),
    );

    remote = _PolicyEnforcingRemote();
    final MutableSyncHandlerRegistry registry = MutableSyncHandlerRegistry()
      ..register(
        SyncEntityType.jobFile,
        JobFileSyncHandler(
          localFiles: localFiles,
          fileStorage: fileStorage,
          remote: remote,
        ),
      );

    connectivity = ConnectivityService(networkInfo: _OnlineNetworkInfo());
    await connectivity.start();
    await pumpEventQueue();
    expect(connectivity.isOnline, isTrue);

    manager = SyncManager(
      queue: queue,
      connectivity: connectivity,
      handlers: registry,
      currentUserId: () => _technicianUserId,
    );

    // The technician loaded these jobs from the server, which registers
    // their local retention. This is the same call the jobs repository makes.
    final DateTime loadedJobCreatedAt = DateTime.now().toUtc().subtract(
      const Duration(days: 3),
    );
    await queue.recordRemoteJobs(<MapEntry<String, DateTime>>[
      MapEntry<String, DateTime>('job-1', loadedJobCreatedAt),
      MapEntry<String, DateTime>('job-2', loadedJobCreatedAt),
    ]);
  });

  tearDown(() async {
    await manager.dispose();
    await connectivity.dispose();
    await db.close();
    if (await tempDir.exists()) await tempDir.delete(recursive: true);
  });

  Future<String> capture(String jobId) => localFiles.storeBytes(
    bytes: kTestPhotoBytes,
    jobId: jobId,
    fileType: JobFileType.before,
    fileName: 'shot',
  );

  /// The persisted queue row for the upload of [fileId].
  Future<({String status, int attempts, String? lastError})> queueRowFor(
    String fileId,
  ) async {
    final QueryRow row = await db
        .customSelect(
          'SELECT status, attempt_count, last_error FROM sync_queue '
          'WHERE entity_id = ?',
          variables: <Variable<Object>>[Variable<String>(fileId)],
        )
        .getSingle();
    return (
      status: row.read<String>('status'),
      attempts: row.read<int>('attempt_count'),
      lastError: row.read<String?>('last_error'),
    );
  }

  /// The local copy is intact, still `pending`, and was never marked synced.
  Future<void> expectLocalCopyStillPending(String fileId) async {
    final LocalJobFile row = (await localFiles.getFile(fileId))!;
    expect(row.syncStatus, 'pending');
    expect(row.remotePath, isNull);
    expect(row.lastSyncedAt, isNull);
    expect(await fileStorage.read(row.localPath), kTestPhotoBytes);
  }

  test('Storage policy refusal after a passing preflight stays retryable, '
      'registers nothing, and syncs once Storage accepts', () async {
    final String fileId = await capture('job-1');
    remote.storageRefusesJobs.add('job-1');

    await manager.processPendingOperations();

    // Preflight passed, Storage refused, the handler re-checked the job
    // state. Registration never ran.
    expect(remote.calls, <String>[
      'authorize:job-1',
      'upload:job-1',
      'authorize:job-1',
    ]);
    expect(remote.objects, isEmpty);
    expect(remote.files, isEmpty);
    expect(remote.events, isEmpty);

    // Retryable failure (not terminal), with a sanitised reason: the raw
    // policy text is never persisted.
    final first = await queueRowFor(fileId);
    expect(first.status, SyncOperationStatus.failed.name);
    expect(first.attempts, 1);
    expect(first.lastError, 'Sync failed (StorageException).');
    expect(first.lastError, isNot(contains('row-level security')));
    expect(await queue.pendingCount(), 0);
    expect(await queue.failedCount(), 1);
    await expectLocalCopyStillPending(fileId);

    // Retrying while the policy still refuses changes nothing except the
    // attempt counter.
    await manager.retryFailedOperations();
    final second = await queueRowFor(fileId);
    expect(second.status, SyncOperationStatus.failed.name);
    expect(second.attempts, 2);
    expect(remote.objects, isEmpty);
    expect(remote.files, isEmpty);
    expect(remote.events, isEmpty);
    await expectLocalCopyStillPending(fileId);

    // Storage accepts again: the existing retry path completes the upload
    // exactly once, at the deterministic id-based path.
    remote.storageRefusesJobs.clear();
    await manager.retryFailedOperations();

    final String expectedPath = 'jobs/job-1/before/$fileId.png';
    expect((await queueRowFor(fileId)).status, SyncOperationStatus.synced.name);
    expect(await queue.failedCount(), 0);
    expect(remote.objects.keys, <String>[expectedPath]);
    expect(remote.objects[expectedPath], kTestPhotoBytes);
    expect(remote.files.keys, <String>[fileId]);
    expect(remote.events, hasLength(1));
    final LocalJobFile synced = (await localFiles.getFile(fileId))!;
    expect(synced.syncStatus, 'synced');
    expect(synced.remotePath, expectedPath);
  });

  test('Storage refusal whose re-check reports JOB_EXPIRED becomes terminal '
      'for every queued upload of that job, and only that job', () async {
    final String expiredA = await capture('job-1');
    final String expiredB = await capture('job-1');
    final String otherJob = await capture('job-2');

    // Preflight passes, then the job expires before the bytes land.
    remote.authorizeScript['job-1'] = <Object?>[null, _jobExpired];
    remote.storageRefusesJobs.add('job-1');

    await manager.processPendingOperations();

    // job-1: one preflight, one refused upload, one re-check. The second
    // photo of the expired job was never authorized or uploaded.
    expect(remote.callsFor('job-1'), <String>[
      'authorize:job-1',
      'upload:job-1',
      'authorize:job-1',
    ]);
    for (final String fileId in <String>[expiredA, expiredB]) {
      final row = await queueRowFor(fileId);
      expect(row.status, SyncOperationStatus.blocked.name, reason: fileId);
      expect(
        row.lastError,
        'terminal:This task expired and will not be retried.',
        reason: fileId,
      );
      await expectLocalCopyStillPending(fileId);
    }
    expect(
      remote.objects.keys.where((String k) => k.contains('/job-1/')),
      isEmpty,
    );
    expect(
      remote.files.values.where(
        (Map<String, Object?> f) => f['job_id'] == 'job-1',
      ),
      isEmpty,
    );

    // An unrelated job keeps syncing normally ("one bad record must not
    // hold up everything else").
    expect(
      (await queueRowFor(otherJob)).status,
      SyncOperationStatus.synced.name,
    );
    expect(remote.files.keys, <String>[otherJob]);
    expect(remote.events, hasLength(1));

    // The ordinary Retry action never revives the terminal uploads.
    final int callsBeforeRetry = remote.calls.length;
    await manager.retryFailedOperations();
    expect(remote.calls.length, callsBeforeRetry);
    for (final String fileId in <String>[expiredA, expiredB]) {
      expect(
        (await queueRowFor(fileId)).status,
        SyncOperationStatus.blocked.name,
      );
    }
  });

  test('an unreachable re-check does not turn a Storage refusal into expiry '
      'and keeps the original failure retryable', () async {
    final String fileId = await capture('job-1');
    remote.authorizeScript['job-1'] = <Object?>[
      null,
      const SocketException('Network is unreachable'),
    ];
    remote.storageRefusesJobs.add('job-1');

    await manager.processPendingOperations();

    final row = await queueRowFor(fileId);
    expect(row.status, SyncOperationStatus.failed.name);
    // The ORIGINAL Storage failure is what gets recorded, not the network
    // error from the re-check.
    expect(row.lastError, 'Sync failed (StorageException).');
    expect(remote.calls, <String>[
      'authorize:job-1',
      'upload:job-1',
      'authorize:job-1',
    ]);
    expect(remote.files, isEmpty);
    await expectLocalCopyStillPending(fileId);
  });

  test('a re-check refusal other than expiry/deletion (e.g. unassigned) stays '
      'a retryable failure, never terminal and never synced', () async {
    final String fileId = await capture('job-1');
    remote.authorizeScript['job-1'] = <Object?>[
      null,
      const PostgrestException(
        message: 'This job is not assigned to you.',
        code: '42501',
      ),
    ];
    remote.storageRefusesJobs.add('job-1');

    await manager.processPendingOperations();

    final row = await queueRowFor(fileId);
    expect(row.status, SyncOperationStatus.failed.name);
    expect(row.lastError, 'Sync failed (StorageException).');
    expect(remote.objects, isEmpty);
    expect(remote.files, isEmpty);
    expect(remote.events, isEmpty);
    await expectLocalCopyStillPending(fileId);
  });

  test(
    'register_job_file refusing after Storage accepted creates no row or '
    'event, keeps the copy pending, and the retry reuses the same object',
    () async {
      final String fileId = await capture('job-1');
      remote.registerError = const PostgrestException(
        message: 'Only the assigned technician can add job files.',
        code: '42501',
      );

      await manager.processPendingOperations();

      expect(remote.calls, <String>[
        'authorize:job-1',
        'upload:job-1',
        'register:job-1',
      ]);
      final String expectedPath = 'jobs/job-1/before/$fileId.png';
      // The object landed (Storage allowed it); the metadata RPC refused.
      expect(remote.objects.keys, <String>[expectedPath]);
      expect(remote.files, isEmpty);
      expect(remote.events, isEmpty);

      final row = await queueRowFor(fileId);
      expect(row.status, SyncOperationStatus.failed.name);
      expect(
        row.lastError,
        'The backend rules rejected this change (permission denied).',
      );
      await expectLocalCopyStillPending(fileId);

      // Once the RPC accepts, the retry upserts the SAME object path: no
      // second object, exactly one row and one event.
      remote.registerError = null;
      await manager.retryFailedOperations();

      expect(
        (await queueRowFor(fileId)).status,
        SyncOperationStatus.synced.name,
      );
      expect(remote.objects.keys, <String>[expectedPath]);
      expect(remote.files.keys, <String>[fileId]);
      expect(remote.events, hasLength(1));
      expect((await localFiles.getFile(fileId))!.syncStatus, 'synced');
    },
  );

  test(
    'register_job_file reporting JOB_DELETED is terminal and is not retried',
    () async {
      final String fileId = await capture('job-1');
      remote.registerError = _jobDeleted;

      await manager.processPendingOperations();

      final row = await queueRowFor(fileId);
      expect(row.status, SyncOperationStatus.blocked.name);
      expect(
        row.lastError,
        'terminal:This task was deleted and will not be retried.',
      );
      expect(remote.files, isEmpty);
      expect(remote.events, isEmpty);
      await expectLocalCopyStillPending(fileId);

      final int callsBeforeRetry = remote.calls.length;
      await manager.retryFailedOperations();
      expect(remote.calls.length, callsBeforeRetry);
      expect(
        (await queueRowFor(fileId)).status,
        SyncOperationStatus.blocked.name,
      );
    },
  );
}

import 'dart:async';

import 'package:background_downloader/background_downloader.dart';
import 'package:drift/drift.dart' as drift;
import 'package:drift/native.dart';
import 'package:fake_async/fake_async.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:immich_mobile/constants/constants.dart';
import 'package:immich_mobile/data/data_controller.dart';
import 'package:immich_mobile/data/db/main/database.dart';
import 'package:immich_mobile/domain/models/settings_key.dart';
import 'package:immich_mobile/domain/services/background_worker.service.dart';
import 'package:immich_mobile/domain/services/hash.service.dart';
import 'package:immich_mobile/domain/services/local_sync.service.dart';
import 'package:immich_mobile/domain/services/sync_linked_album.service.dart';
import 'package:immich_mobile/domain/services/sync_stream.service.dart';
import 'package:immich_mobile/infrastructure/repositories/settings.repository.dart';
import 'package:immich_mobile/providers/infrastructure/sync.provider.dart';
import 'package:immich_mobile/providers/user.provider.dart';
import 'package:immich_mobile/services/background_upload.service.dart';
import 'package:immich_mobile/services/foreground_upload.service.dart';
import 'package:mocktail/mocktail.dart';

import '../../fixtures/user.stub.dart';
import '../../service.mocks.dart';

class MockDataController extends Mock implements DataController {}

class MockLocalSyncService extends Mock implements LocalSyncService {}

class MockSyncStreamService extends Mock implements SyncStreamService {}

class MockSyncLinkedAlbumService extends Mock implements SyncLinkedAlbumService {}

class MockHashService extends Mock implements HashService {}

void main() {
  late BackgroundWorkerBgService sut;
  late MockSyncStreamService mockRemoteSyncService;
  late MockSyncLinkedAlbumService mockLinkedAlbumService;
  late MockForegroundUploadService mockForegroundUploadService;
  late MockBackgroundUploadService mockBackgroundUploadService;
  late Drift db;

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    registerFallbackValue(Completer<void>());
    registerFallbackValue(const UploadCallbacks());

    db = Drift(drift.DatabaseConnection(NativeDatabase.memory(), closeStreamsSynchronously: true));
    await SettingsRepository.ensureInitialized(db);
    await SettingsRepository.instance.write(SettingsKey.backupEnabled, true);
  });

  tearDownAll(() async {
    debugDefaultTargetPlatformOverride = null;
    await db.close();
  });

  setUp(() {
    final mockLocalSyncService = MockLocalSyncService();
    final mockHashService = MockHashService();
    final mockUserService = MockUserService();
    mockRemoteSyncService = MockSyncStreamService();
    mockLinkedAlbumService = MockSyncLinkedAlbumService();
    mockForegroundUploadService = MockForegroundUploadService();
    mockBackgroundUploadService = MockBackgroundUploadService();

    when(() => mockLocalSyncService.sync()).thenAnswer((_) async {});
    when(() => mockHashService.hashAssets()).thenAnswer((_) async {});
    when(() => mockUserService.tryGetMyUser()).thenReturn(UserStub.admin);
    when(() => mockUserService.watchMyUser()).thenAnswer((_) => const Stream.empty());
    when(() => mockBackgroundUploadService.getActiveTasks(kBackupGroup)).thenAnswer((_) async => []);
    when(() => mockBackgroundUploadService.uploadBackupCandidates(any())).thenAnswer((_) async {});
    when(() => mockBackgroundUploadService.resume()).thenAnswer((_) async {});

    sut = BackgroundWorkerBgService(
      dataController: MockDataController(),
      apiService: MockApiService(),
      overrides: [
        localSyncServiceProvider.overrideWithValue(mockLocalSyncService),
        syncStreamServiceProvider.overrideWithValue(mockRemoteSyncService),
        syncLinkedAlbumServiceProvider.overrideWithValue(mockLinkedAlbumService),
        hashServiceProvider.overrideWithValue(mockHashService),
        currentUserProvider.overrideWith((ref) => CurrentUserProvider(mockUserService)),
        foregroundUploadServiceProvider.overrideWithValue(mockForegroundUploadService),
        backgroundUploadServiceProvider.overrideWithValue(mockBackgroundUploadService),
      ],
    );
  });

  group('onAndroidUpload', () {
    setUp(() async {
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      await SettingsRepository.instance.write(SettingsKey.backupSyncAlbums, true);
      when(
        () => mockLinkedAlbumService.syncLinkedAlbums(UserStub.admin.id, cancellation: any(named: 'cancellation')),
      ).thenAnswer((_) async {});
    });

    tearDown(() async {
      await SettingsRepository.instance.write(SettingsKey.backupSyncAlbums, false);
      debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    });

    void stubUpload({required bool uploadsPhoto}) {
      when(
        () => mockForegroundUploadService.uploadCandidates(
          UserStub.admin.id,
          any(),
          callbacks: any(named: 'callbacks'),
          useSequentialUpload: true,
        ),
      ).thenAnswer((invocation) async {
        if (uploadsPhoto) {
          final callbacks = invocation.namedArguments[#callbacks] as UploadCallbacks;
          callbacks.onSuccess?.call('local', 'remote');
        }
      });
    }

    test('refreshes the remote assets after uploading and then syncs albums', () async {
      when(() => mockRemoteSyncService.sync()).thenAnswer((_) async => true);
      stubUpload(uploadsPhoto: true);

      expect(await sut.onAndroidUpload(null), isFalse);

      verifyInOrder([
        () => mockRemoteSyncService.sync(),
        () => mockForegroundUploadService.uploadCandidates(
          UserStub.admin.id,
          any(),
          callbacks: any(named: 'callbacks'),
          useSequentialUpload: true,
        ),
        () => mockRemoteSyncService.sync(),
        () => mockLinkedAlbumService.syncLinkedAlbums(UserStub.admin.id, cancellation: any(named: 'cancellation')),
      ]);
    });

    test('syncs pending album additions with no new uploads', () async {
      when(() => mockRemoteSyncService.sync()).thenAnswer((_) async => true);
      stubUpload(uploadsPhoto: false);

      expect(await sut.onAndroidUpload(null), isFalse);

      verify(() => mockRemoteSyncService.sync()).called(1);
      verify(
        () => mockLinkedAlbumService.syncLinkedAlbums(UserStub.admin.id, cancellation: any(named: 'cancellation')),
      ).called(1);
    });

    test('requests a retry when the post-upload refresh fails', () async {
      var syncCalls = 0;
      when(() => mockRemoteSyncService.sync()).thenAnswer((_) async => syncCalls++ == 0);
      stubUpload(uploadsPhoto: true);

      expect(await sut.onAndroidUpload(null), isTrue);

      verify(() => mockRemoteSyncService.sync()).called(2);
      verifyNever(() => mockLinkedAlbumService.syncLinkedAlbums(any(), cancellation: any(named: 'cancellation')));
    });
  });

  group('onIosUpload', () {
    test('lists a new batch only after the remote sync finished', () async {
      final remoteSync = Completer<bool>();
      when(() => mockRemoteSyncService.sync()).thenAnswer((_) => remoteSync.future);

      final upload = sut.onIosUpload(true, 20);
      await pumpEventQueue();
      verifyNever(() => mockBackgroundUploadService.uploadBackupCandidates(any()));

      remoteSync.complete(true);
      await upload;
      verify(() => mockBackgroundUploadService.uploadBackupCandidates(UserStub.admin.id)).called(1);
    });

    test('does not list a new batch when the remote sync fails', () async {
      when(() => mockRemoteSyncService.sync()).thenAnswer((_) async => false);

      await sut.onIosUpload(true, 20);

      verifyNever(() => mockBackgroundUploadService.uploadBackupCandidates(any()));
    });

    test('does not list a new batch when the run times out before the remote sync finished', () {
      fakeAsync((async) {
        final remoteSync = Completer<bool>();
        when(() => mockRemoteSyncService.sync()).thenAnswer((_) => remoteSync.future);

        unawaited(sut.onIosUpload(true, 20));
        async.elapse(const Duration(seconds: 20));
        // a cancelled sync can still return true
        remoteSync.complete(true);
        async.flushMicrotasks();

        verifyNever(() => mockBackgroundUploadService.uploadBackupCandidates(any()));
      });
    });

    test('resumes pending uploads without waiting for the remote sync', () async {
      final remoteSync = Completer<bool>();
      when(() => mockRemoteSyncService.sync()).thenAnswer((_) => remoteSync.future);
      when(
        () => mockBackgroundUploadService.getActiveTasks(kBackupGroup),
      ).thenAnswer((_) async => [UploadTask(url: 'https://example.com', filename: 'photo.jpg')]);

      final upload = sut.onIosUpload(true, 20);
      await pumpEventQueue();
      verify(() => mockBackgroundUploadService.resume()).called(1);

      remoteSync.complete(true);
      await upload;
    });
  });
}

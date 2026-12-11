import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:immich_mobile/domain/models/asset/base_asset.model.dart';
import 'package:immich_mobile/domain/services/timeline.service.dart';
import 'package:immich_mobile/presentation/widgets/asset_viewer/asset_page.widget.dart';
import 'package:immich_mobile/presentation/widgets/images/local_image_provider.dart';
import 'package:immich_mobile/presentation/widgets/images/progressive_image.widget.dart';
import 'package:immich_mobile/providers/infrastructure/timeline.provider.dart';

import '../../../fixtures/asset.stub.dart';
import '../../../unit/presentation/presentation_context.dart';

class _DelayedTimelineService extends TimelineService {
  final pendingAssets = [Completer<BaseAsset?>(), Completer<BaseAsset?>()];
  final requestedIndices = <int>[];

  _DelayedTimelineService()
    : super((assetSource: (_, _) async => [], bucketSource: () => const Stream.empty(), origin: TimelineOrigin.main));

  @override
  Future<BaseAsset?> getAssetAsync(int index) {
    requestedIndices.add(index);
    return pendingAssets[index].future;
  }
}

void main() {
  late PresentationContext context;

  setUp(() async {
    context = await PresentationContext.create();
  });

  tearDown(() async {
    await context.dispose();
  });

  Future<void> pumpPage(WidgetTester tester, _DelayedTimelineService timeline, int index) => tester.pumpTestWidget(
    context,
    AssetPage(index: index, heroOffset: 0),
    overrides: [timelineServiceProvider.overrideWithValue(timeline)],
    expectSettle: false,
  );

  testWidgets('loads a photo when the timeline cache misses without leaving the page', (tester) async {
    final timeline = _DelayedTimelineService();
    addTearDown(timeline.dispose);
    await pumpPage(tester, timeline, 0);
    expect(timeline.requestedIndices, [0]);
    expect(find.byType(ProgressiveImage), findsNothing);

    timeline.pendingAssets[0].complete(LocalAssetStub.image1);
    await tester.idle();
    await tester.pump();

    expect(find.byType(ProgressiveImage), findsOneWidget);
    final image = tester.widget<ProgressiveImage>(find.byType(ProgressiveImage));
    expect((image.provider as LocalFullImageProvider).id, LocalAssetStub.image1.id);
  });

  testWidgets('ignores an old photo that loads after the page index changes', (tester) async {
    final timeline = _DelayedTimelineService();
    addTearDown(timeline.dispose);
    await pumpPage(tester, timeline, 0);
    await pumpPage(tester, timeline, 1);
    expect(timeline.requestedIndices, [0, 1]);

    timeline.pendingAssets[1].complete(LocalAssetStub.image2);
    await tester.idle();
    await tester.pump();
    timeline.pendingAssets[0].complete(LocalAssetStub.image1);
    await tester.idle();
    await tester.pump();

    expect(find.byType(ProgressiveImage), findsOneWidget);
    final image = tester.widget<ProgressiveImage>(find.byType(ProgressiveImage));
    expect((image.provider as LocalFullImageProvider).id, LocalAssetStub.image2.id);
  });
}

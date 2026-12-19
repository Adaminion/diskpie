// 2026-12-19
import 'dart:convert';
import 'dart:io';

import 'package:diskpie/home_screen.dart';
import 'package:diskpie/models/snapshot.dart';
import 'package:diskpie/scanner.dart';
import 'package:fl_chart/fl_chart.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
// ignore: depend_on_referenced_packages
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _FakePaths extends PathProviderPlatform {
  _FakePaths(this.dir);
  final String dir;

  @override
  Future<String?> getApplicationDocumentsPath() async => dir;
}

void main() {
  test('snapshot names use the folder name, or root', () {
    final time = DateTime(2026, 12, 18, 9, 5);
    expect(defaultSnapshotName('/Users/a/Music', 'Music', time),
        'pie_Music_20261218_0905');
    expect(defaultSnapshotName('/', '/', time), 'pie_root_20261218_0905');
    expect(defaultSnapshotName('C:\\', 'C:\\', time), 'pie_root_20261218_0905');
    expect(defaultSnapshotName('/tmp/a:b', 'a:b', time),
        'pie_a_b_20261218_0905');
  });

  group('workspace', () {
    late Directory docs;

    setUp(() {
      SharedPreferences.setMockInitialValues({});
      docs = Directory.systemTemp.createTempSync('diskpie_test');
      PathProviderPlatform.instance = _FakePaths(docs.path);
      final root = FileNode(
        path: '/data',
        name: 'data',
        size: 300,
        isFile: false,
        children: [
          FileNode(path: '/data/music', name: 'music', size: 200, isFile: false),
          FileNode(path: '/data/a.bin', name: 'a.bin', size: 100, isFile: true),
        ],
      );
      final snapshot = Snapshot(
        id: 'pie_data',
        scanDate: DateTime(2026, 12, 18),
        scanDurationInSeconds: 1,
        rootPath: '/data',
        rootNode: root,
        totalSize: 300,
        totalFiles: 7,
        diskTotalSpace: 1000,
        diskFreeSpace: 400,
      );
      Directory('${docs.path}/diskpie_snapshots').createSync();
      File('${docs.path}/diskpie_snapshots/pie_data.json')
          .writeAsStringSync(jsonEncode(snapshot.toJson()));
    });

    tearDown(() => docs.deleteSync(recursive: true));

    Future<void> settle(WidgetTester tester) async {
      // The dashboard lists come from real file IO.
      // Each await in the chain needs a real turn followed by a pump.
      for (var i = 0; i < 20; i++) {
        await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 5)));
        await tester.pump();
      }
      await tester.pumpAndSettle();
    }

    Future<void> start(WidgetTester tester, Size size) async {
      tester.view.physicalSize = size;
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(const MaterialApp(home: HomeScreen()));
      await settle(tester);
    }

    testWidgets('new pie splits the tab and keeps the old one', (tester) async {
      await start(tester, const Size(1280, 720));
      await tester.tap(find.text('pie_data'));
      await tester.pumpAndSettle();

      // Stats stored with the snapshot are shown again.
      expect(find.text('Total Size'), findsOneWidget);
      expect(find.text('Disk Size'), findsOneWidget);
      expect(find.text('7'), findsOneWidget);

      // Alone, the pie sits beside the list.
      expect(tester.getCenter(find.byType(PieChart)).dx,
          lessThan(tester.getCenter(find.text('music')).dx));

      await tester.tap(find.text('New Pie'));
      await settle(tester);

      expect(find.text('Scan New Folder'), findsOneWidget);
      expect(find.byType(PieChart), findsOneWidget);
      // Split, the old pie is on the left, with the pie above its list.
      expect(tester.getCenter(find.byType(PieChart)).dx, lessThan(640));
      expect(tester.getCenter(find.byType(PieChart)).dy,
          lessThan(tester.getCenter(find.text('music')).dy));

      await tester.tap(find.byTooltip('Close pie').last);
      await tester.pumpAndSettle();
      expect(find.byType(PieChart), findsOneWidget);
      expect(find.byTooltip('Close pie'), findsNothing);
    });

    testWidgets('tabs keep their own pies', (tester) async {
      await start(tester, const Size(1280, 720));
      await tester.tap(find.text('pie_data'));
      await tester.pumpAndSettle();

      await tester.tap(find.text('New Tab'));
      await settle(tester);
      expect(find.byType(PieChart), findsNothing);

      await tester.tap(find.text('pie_data').first); // first tab's title
      await tester.pumpAndSettle();
      expect(find.byType(PieChart), findsOneWidget);

      await tester.tap(find.byTooltip('Close tab').last);
      await tester.pumpAndSettle();
      expect(find.byTooltip('Close tab'), findsNothing);
      expect(find.byType(PieChart), findsOneWidget);
    });

    testWidgets('many pies in a tiny window do not overflow', (tester) async {
      await start(tester, const Size(400, 300));
      await tester.tap(find.byTooltip('New Pie'));
      await settle(tester);
      await tester.tap(find.byTooltip('New Pie'));
      await settle(tester);
      expect(tester.takeException(), isNull);
    });

    testWidgets('a loaded pie fits a short split window', (tester) async {
      await start(tester, const Size(900, 600));
      await tester.tap(find.text('pie_data'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('New Pie'));
      await settle(tester);
      expect(tester.takeException(), isNull);
    });
  });
}

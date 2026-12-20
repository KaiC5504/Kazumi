// Pins down everything the partner's TestFlight app does, so a change that
// moves server addresses behind build flags can be shown not to touch her.
// Every request goes through a recording HttpClient that remembers the URL
// the app asked for and answers from a local fake server.
//
// Her stored data is seeded with raw Hive keys, not SettingsKeys, so a renamed
// key fails here instead of quietly orphaning what her phone already has.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_modular/flutter_modular.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive.dart';
import 'package:kazumi/bean/dialog/dialog.dart';
import 'package:kazumi/bean/dialog/glass_notice.dart';
import 'package:kazumi/modules/bangumi/bangumi_item.dart';
import 'package:kazumi/modules/bangumi/bangumi_tag.dart';
import 'package:kazumi/modules/history/history_module.dart';
import 'package:kazumi/modules/my/watch_stats.dart';
import 'package:kazumi/navigation.dart';
import 'package:kazumi/pages/download/download_controller.dart';
import 'package:kazumi/pages/my/my_controller.dart';
import 'package:kazumi/pages/my/my_space_view.dart';
import 'package:kazumi/bean/settings/network_mirror_settings.dart';
import 'package:kazumi/bean/settings/settings_list.dart';
import 'package:kazumi/pages/plugin_editor/plugin_catalog_view.dart';
import 'package:kazumi/services/network/rules_mirror.dart';
import 'package:kazumi/pages/onboarding/steps/layout_style_step.dart';
import 'package:kazumi/pages/settings/interface_settings.dart';
import 'package:kazumi/pages/settings/download_settings.dart';
import 'package:kazumi/pages/settings/layout_settings.dart';
import 'package:kazumi/modules/collect/collect_layout.dart';
import 'package:kazumi/pages/video/episode_layout.dart';
import 'package:kazumi/pages/video/episode_selection_panel.dart';
import 'package:kazumi/modules/roads/road_module.dart';
import 'package:kazumi/pages/player/controller/player_syncplay_controller.dart';
import 'package:kazumi/pages/player/player_controller.dart';
import 'package:kazumi/plugins/plugins_controller.dart';
import 'package:kazumi/repositories/download_repository.dart';
import 'package:kazumi/repositories/history_repository.dart';
import 'package:kazumi/repositories/danmaku_shield_repository.dart';
import 'package:kazumi/modules/download/download_module.dart';
import 'package:kazumi/services/layout/classic_layout.dart';
import 'package:kazumi/services/library/library_playback.dart';
import 'package:kazumi/request/apis/plugin_catalog_api.dart';
import 'package:kazumi/request/config/api_endpoints.dart';
import 'package:kazumi/request/core/dio_factory.dart';
import 'package:kazumi/services/download/download_manager.dart';
import 'package:kazumi/services/download/mirror_selector.dart';
import 'package:kazumi/services/library/host_router.dart';
import 'package:kazumi/services/library/library_api.dart';
import 'package:kazumi/services/library/library_controller.dart';
import 'package:kazumi/services/library/library_invite.dart';
import 'package:kazumi/services/platform/tray_service.dart';
import 'package:kazumi/services/player/syncplay_endpoint.dart';
import 'package:kazumi/services/storage/storage.dart';
import 'package:kazumi/services/shaders/shader_asset_service.dart';
import 'package:kazumi/services/upscale/upscale_baker.dart';
import 'package:kazumi/services/upscale/upscale_controller.dart';
import 'package:kazumi/services/update/testflight_update.dart';
import 'package:logger/logger.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';

const librarySite = 'https://kazumi.kaic5504.com';
const syncPlay = 'kazumi.kaic5504.com:8999';

/// The retired HK relay: builds before its retirement saved it, and it no
/// longer answers.
const hkSite = 'https://hk.kaic5504.com';
const hkSyncPlay = 'hk.kaic5504.com:8999';
const room = 'kaic-room';
const viewKey = 'view-key-from-invite';
const herName = '她';
const herDevice = '0123456789abcdef';
const episodeId = 'ep-fate-zero-2';
const bangumiId = 10639;

/// One request as the app made it, before the recorder redirected it.
class Seen {
  Seen(this.method, this.url);
  final String method;
  final Uri url;
  Map<String, dynamic>? body;

  @override
  String toString() => '$method $url';
}

void main() {
  late Directory directory;
  late PathProviderPlatform originalPathProvider;
  late HttpServer fake;
  final seen = <Seen>[];
  final bodies = <String, List<Map<String, dynamic>>>{};
  var latest = <String, dynamic>{};

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    Logger.level = Level.off;
    GlassNotice.debugOnShow = (_) {};
    directory = await Directory.systemTemp.createTemp('kazumi_partner_test_');
    originalPathProvider = PathProviderPlatform.instance;
    PathProviderPlatform.instance = _TestPaths(directory.path);
    Hive.init(directory.path);
    await GStorage.init();
    fake = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    fake.listen((request) async {
      final text = await utf8.decodeStream(request);
      if (text.isNotEmpty) {
        final json = jsonDecode(text) as Map<String, dynamic>;
        bodies.putIfAbsent(request.uri.path, () => []).add(json);
      }
      final body = switch (request.uri.path) {
        '/api/redeem' => {'key': viewKey},
        '/api/config' => {
          'syncplay': syncPlay,
          'syncplayTls': true,
          'room': room,
          'mirrors': <String>[],
        },
        '/api/episodes' => {
          'episodes': [_episodeJson()],
        },
        '/api/room/heartbeat' || '/api/room/select' => {'members': []},
        '/api/room/leave' => <String, dynamic>{},
        '/app/latest.json' => latest,
        _ => null,
      };
      request.response.statusCode = body == null ? 404 : 200;
      if (body != null) request.response.write(jsonEncode(body));
      await request.response.close();
    });
  });

  setUp(() async {
    seen.clear();
    bodies.clear();
    latest = {'build': 28, 'version': '3.2.0', 'notes': ''};
    await GStorage.resetSettings(SettingsKeys.all);
  });

  tearDownAll(() async {
    GlassNotice.debugOnShow = null;
    await fake.close(force: true);
    await Hive.close();
    PathProviderPlatform.instance = originalPathProvider;
    await directory.delete(recursive: true);
  });

  Future<T> recorded<T>(Future<T> Function() body) =>
      HttpOverrides.runWithHttpOverrides(
        body,
        _Recorder(seen, Uri.parse('http://127.0.0.1:${fake.port}')),
      );

  List<String> urls() => [for (final s in seen) '${s.method} ${s.url}'];

  LibraryController library() => LibraryController(
    _FakeRepository(),
    DownloadController(
      _FakeRepository(),
      _FakeDownloadManager(),
      PluginsController(),
    ),
    _FakeDownloadManager(),
  );

  /// What build 27 left in her settings box, written with the raw keys.
  Future<void> seedBuild27({bool routeCheck = true}) async {
    final box = Hive.box<dynamic>('setting');
    await box.putAll({
      'libraryServer': librarySite,
      'libraryKey': viewKey,
      'libraryDisplayName': herName,
      'libraryMirrors': hkSite,
      'libraryRoom': room,
      'syncPlayEndPoint': hkSyncPlay,
      'librarySyncPlayEndPoint': hkSyncPlay,
      'libraryDeviceId': herDevice,
      if (routeCheck)
        'libraryRouteCheck': RouteCheckResult(
          chosenHost: hkSite,
          byHost: const {},
          at: DateTime(2026, 10, 7),
        ).encode(),
    });
  }

  Future<void> until(bool Function() done, String what) async {
    for (var i = 0; i < 100; i++) {
      if (done()) return;
      await Future.delayed(const Duration(milliseconds: 50));
    }
    fail('timed out waiting for $what');
  }

  group('built-in addresses in her build', () {
    test('invite codes are redeemed on the library server', () {
      expect(defaultLibraryServer, librarySite);
    });

    test('the update prompt reads latest.json on the library server and '
        'opens TestFlight', () {
      expect(
        TestflightUpdate.latestUri.toString(),
        '$librarySite/app/latest.json',
      );
      expect(TestflightUpdate.replacesUpstream, isTrue);
      expect(
        TestflightUpdate.testflightUri.toString(),
        'itms-beta://beta.itunes.apple.com/v1/app/6818711929',
      );
    });

    test('rules come through the library server mirror, on by default', () {
      expect(ApiEndpoints.pluginShopMirror, '$librarySite/rules/');
      expect(GStorage.getSetting(SettingsKeys.enableGitProxy), isTrue);
    });
  });

  group('first install: she types the invite code', () {
    test('the code goes to the library server and joins her', () async {
      final c = library();
      final error = await recorded(() => c.redeemCode('kz7m 4qpa'));
      expect(error, isNull);
      expect(urls(), ['POST $librarySite/api/redeem']);
      expect(bodies['/api/redeem'], [
        {'code': 'KZ7M4QPA'},
      ]);
      final invite = c.pendingInvite.value!;
      expect(invite.server, librarySite);
      expect(invite.key, viewKey);

      seen.clear();
      final routes = c.routeVersion.value;
      expect(
        await recorded(() => c.acceptInvite(invite, ' $herName ')),
        isNull,
      );
      expect(urls().first, 'GET $librarySite/api/config');
      expect(c.pendingInvite.value, isNull);
      expect(c.isConfigured, isTrue);
      expect(c.server, librarySite);
      expect(c.key, viewKey);
      expect(c.displayName, herName);
      expect(c.syncRoom, room);
      final box = Hive.box<dynamic>('setting');
      expect(box.get('libraryServer'), librarySite);
      expect(box.get('libraryKey'), viewKey);
      expect(box.get('libraryMirrors'), '');
      expect(box.get('syncPlayEndPoint'), syncPlay);
      expect(box.get('librarySyncPlayEndPoint'), syncPlay);

      // The one-time route check still runs, against the library server only.
      await recorded(
        () => until(() => c.routeVersion.value > routes, 'the route check'),
      );
      expect(
        seen.every((s) => s.url.host == 'kazumi.kaic5504.com'),
        isTrue,
        reason: urls().join('\n'),
      );
    });

    test('a wrong code says so and saves nothing', () async {
      final c = library();
      expect(await recorded(() => c.redeemCode('abc')), contains('8 位'));
      expect(seen, isEmpty);
      expect(c.isConfigured, isFalse);
    });
  });

  group('after an update from build 27', () {
    test('she is still joined, with nothing to re-enter', () async {
      await seedBuild27();
      final c = library();
      expect(c.isConfigured, isTrue);
      expect(c.server, librarySite);
      expect(c.key, viewKey);
      expect(c.displayName, herName);
      expect(c.syncRoom, room);
      expect(c.deviceId, herDevice);
      expect(c.routeMode, RouteMode.auto);
      expect(c.storedRoute?.chosenHost, hkSite);
      expect(c.pendingInvite.value, isNull);
    });

    test('with HK gone the lobby falls back to the library server under her '
        'name, and leaving says so', () {
      return recorded(() async {
        await seedBuild27();
        final c = library();
        await c.enterLobby();
        expect(c.error.value, isNull);
        expect(c.episodes.single.id, episodeId);
        await until(
          () => bodies['/api/room/heartbeat'] != null,
          'the first heartbeat',
        );
        expect(
          urls(),
          containsAll([
            'GET $librarySite/api/config',
            'GET $librarySite/api/episodes',
            'POST $librarySite/api/room/heartbeat',
          ]),
        );
        expect(bodies['/api/room/heartbeat']!.first, {
          'deviceId': herDevice,
          'name': herName,
          'state': 'lobby',
          'episodeId': null,
        });

        seen.clear();
        await c.leaveLobby();
        expect(urls(), ['POST $librarySite/api/room/leave']);
        expect(bodies['/api/room/leave']!.single, {'deviceId': herDevice});
      });
    });

    test('the first lobby refresh drops HK, moves SyncPlay to the library '
        'server and keeps the rest', () {
      return recorded(() async {
        await seedBuild27();
        final box = Hive.box<dynamic>('setting');
        final before = {for (final k in box.keys) k: box.get(k)};
        final c = library();
        await c.enterLobby();
        await c.leaveLobby();
        expect(box.get('libraryMirrors'), '');
        expect(box.get('syncPlayEndPoint'), syncPlay);
        expect(box.get('librarySyncPlayEndPoint'), syncPlay);
        for (final key in [
          'libraryServer',
          'libraryKey',
          'libraryDisplayName',
          'libraryRoom',
          'libraryDeviceId',
          'libraryRouteCheck',
        ]) {
          expect(box.get(key), before[key], reason: key);
        }

        seen.clear();
        await c.enterLobby();
        await c.leaveLobby();
        expect(seen.where((s) => s.url.host != 'kazumi.kaic5504.com'), isEmpty);
      });
    });

    test('after the refresh, streams and downloads use only the library '
        'server', () {
      return recorded(() async {
        await seedBuild27();
        final c = library();
        await c.enterLobby();
        await c.leaveLobby();
        final url = '$librarySite/episodes/$episodeId/video.mp4?token=$viewKey';
        expect(MirrorRegistry.expand!(url), [url]);
        expect(c.router.order.map((h) => h.toString()), [librarySite]);
      });
    });

    test('the stored route check is not run again', () async {
      await seedBuild27();
      final c = library();
      await recorded(() async {
        c.scheduleRouteCheckOnce();
        await Future.delayed(const Duration(seconds: 1));
      });
      expect(seen, isEmpty);
      expect(c.routeVersion.value, 0);
    });

    test('without a stored check it does run (so the test above can fail)', () {
      return recorded(() async {
        await seedBuild27(routeCheck: false);
        final c = library();
        c.scheduleRouteCheckOnce();
        // Waits for the check to finish, so it can't leak into later tests.
        await until(() => c.routeVersion.value > 0, 'the route check');
        expect(seen, isNotEmpty);
      });
    });
  });

  group('starting an episode from the lobby', () {
    test('joins her SyncPlay room under her name and shows her watching', () {
      return recorded(() async {
        await seedBuild27();
        final c = library();
        await c.refresh();
        final player = _FakePlayer();
        c.onEpisodeStarted(2, player, _noEpisodeChange);
        expect(player.rooms, [(room, herName)]);
        await until(
          () => (bodies['/api/room/heartbeat'] ?? []).any(
            (b) => b['state'] == 'watching',
          ),
          'a watching heartbeat',
        );
        expect(
          bodies['/api/room/heartbeat']!.firstWhere(
            (b) => b['state'] == 'watching',
          ),
          {
            'deviceId': herDevice,
            'name': herName,
            'state': 'watching',
            'episodeId': episodeId,
          },
        );

        seen.clear();
        c.onPlaybackClosed();
        await until(
          () => bodies['/api/room/leave'] != null,
          'leaving the room',
        );
        expect(urls(), contains('POST $librarySite/api/room/leave'));
      });
    });

    test('does not open a second room when already in one', () {
      return recorded(() async {
        await seedBuild27();
        final c = library();
        await c.refresh();
        final player = _FakePlayer()..alreadyInRoom = true;
        c.onEpisodeStarted(2, player, _noEpisodeChange);
        expect(player.rooms, isEmpty);
        c.onPlaybackClosed();
        await until(() => bodies['/api/room/leave'] != null, 'leaving');
      });
    });
  });

  group('SyncPlay with her saved settings', () {
    // A local socket stands in for hk:8999. Her two saved endpoints are
    // equal, which is what turns TLS on. Syncplay upgrades with STARTTLS: the
    // client asks in plain JSON, the server agrees, then the TLS handshake
    // starts. The bytes on the wire show what the real player code did.
    Future<({String firstLine, List<int> afterAgree})> talk({
      required bool asSaved,
    }) async {
      final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      final endpoint = '127.0.0.1:${server.port}';
      final box = Hive.box<dynamic>('setting');
      await box.put('syncPlayEndPoint', endpoint);
      await box.put('librarySyncPlayEndPoint', asSaved ? endpoint : '');
      final firstLine = Completer<String>();
      final afterAgree = Completer<List<int>>();
      server.listen((socket) {
        final bytes = <int>[];
        var agreed = false;
        socket.listen((data) {
          if (agreed) {
            if (!afterAgree.isCompleted) afterAgree.complete(data);
            return;
          }
          bytes.addAll(data);
          final text = utf8.decode(bytes, allowMalformed: true);
          final end = text.indexOf('\n');
          if (end < 0 || firstLine.isCompleted) return;
          final line = text.substring(0, end).trim();
          firstLine.complete(line);
          if (line.contains('startTLS')) {
            agreed = true;
            final agree = jsonEncode({
              'TLS': {'startTLS': 'true'},
            });
            socket.write('$agree\r\n');
          }
        }, onError: (_) {});
      });
      final sync = _syncController();
      unawaited(sync.createRoom(room, herName, _noEpisodeChange));
      final line = await firstLine.future.timeout(const Duration(seconds: 10));
      final upgraded = line.contains('startTLS')
          ? await afterAgree.future.timeout(const Duration(seconds: 10))
          : <int>[];
      await sync.dispose();
      await server.close();
      return (firstLine: line, afterAgree: upgraded);
    }

    test('her saved endpoint upgrades to TLS before saying hello', () async {
      final r = await talk(asSaved: true);
      expect(jsonDecode(r.firstLine), {
        'TLS': {'startTLS': 'send'},
      });
      expect(
        r.afterAgree.first,
        0x16,
        reason: 'a TLS ClientHello starts with 0x16',
      );
    });

    test('an endpoint that is not the library one stays plain', () async {
      final r = await talk(asSaved: false);
      final hello = jsonDecode(r.firstLine) as Map<String, dynamic>;
      expect(hello.keys, ['Hello']);
      expect(hello['Hello']['username'], herName);
      expect(hello['Hello']['room']['name'], room);
    });

    test('after the lobby refresh her endpoint is kazumi.kaic5504.com:8999, '
        'still with TLS', () {
      return recorded(() async {
        await seedBuild27();
        final c = library();
        await c.enterLobby();
        await c.leaveLobby();
        final saved = GStorage.getSetting(SettingsKeys.syncPlayEndPoint);
        final parsed = parseSyncPlayEndPoint(saved)!;
        expect(parsed.host, 'kazumi.kaic5504.com');
        expect(parsed.port, 8999);
        expect(
          GStorage.getSetting(SettingsKeys.librarySyncPlayEndPoint),
          saved,
        );
      });
    });
  });

  group('her update prompt', () {
    test(
      'build 27 reads the library server and is offered the newer build',
      () async {
        final update = TestflightUpdate(currentBuild: 27, isIOS: true);
        final release = await recorded(update.fetch);
        expect(urls(), ['GET $librarySite/app/latest.json']);
        expect(release!.build, 28);
        expect(
          updateNeedFor(release, 27, DateTime.utc(2026, 10, 9)),
          UpdateNeed.optional,
        );
      },
    );

    test('the startup check in 我的 goes to the TestFlight checker', () async {
      final my = MyController(
        _FakeHistoryRepository(),
        _FakeRepository(),
        _FakeShieldRepository(),
      );
      expect(await recorded(() => my.checkUpdate(type: 'auto')), isTrue);
      expect(urls(), ['GET $librarySite/app/latest.json']);
    });

    Future<void> pumpApp(WidgetTester tester) => tester.pumpWidget(
      MaterialApp(
        navigatorKey: rootNavigatorKey,
        scaffoldMessengerKey: rootScaffoldMessengerKey,
        navigatorObservers: [KazumiDialog.observer],
        home: const Scaffold(body: Text('home')),
      ),
    );

    testWidgets('build 27 sees 有新版本, and 去更新 opens Kazumi in TestFlight', (
      tester,
    ) async {
      await pumpApp(tester);
      final launched = <Uri>[];
      final update = TestflightUpdate(
        launch: (uri) async {
          launched.add(uri);
          return true;
        },
        currentBuild: 27,
        isIOS: true,
      );
      addTearDown(update.dispose);
      await tester.runAsync(() => recorded(update.check));
      await tester.pumpAndSettle();
      expect(urls(), ['GET $librarySite/app/latest.json']);
      expect(find.text('有新版本 3.2.0 (28)'), findsOneWidget);
      expect(find.text('稍后'), findsOneWidget);

      await tester.tap(find.text('去更新'));
      await tester.pumpAndSettle();
      expect(launched, [TestflightUpdate.testflightUri]);
    });

    testWidgets('a required update gives build 27 no 稍后', (tester) async {
      latest = {
        'build': 28,
        'version': '3.2.0',
        'minBuild': 28,
        'requiredSince': DateTime.now()
            .toUtc()
            .subtract(const Duration(hours: 1))
            .toIso8601String(),
        'notes': '',
      };
      await pumpApp(tester);
      final update = TestflightUpdate(
        launch: (_) async => true,
        currentBuild: 27,
        isIOS: true,
      );
      addTearDown(update.dispose);
      await tester.runAsync(() => recorded(update.check));
      await tester.pumpAndSettle();
      expect(update.shownNeed, UpdateNeed.required);
      expect(find.text('当前版本已停用，请更新'), findsOneWidget);
      expect(find.text('去更新'), findsOneWidget);
      expect(find.text('稍后'), findsNothing);
    });

    testWidgets('build 28 itself is not prompted', (tester) async {
      await pumpApp(tester);
      final update = TestflightUpdate(currentBuild: 28, isIOS: true);
      addTearDown(update.dispose);
      await tester.runAsync(() => recorded(update.check));
      await tester.pumpAndSettle();
      expect(update.shownNeed, UpdateNeed.none);
      expect(find.text('去更新'), findsNothing);
    });

    testWidgets('coming back after 30 min checks again, sooner does not', (
      tester,
    ) async {
      var now = DateTime.utc(2026, 10, 9, 12);
      var fetches = 0;
      final update = TestflightUpdate(
        fetchLatest: () async {
          fetches++;
          return jsonEncode({'build': 27, 'version': '3.1.0', 'notes': ''});
        },
        clock: () => now,
        currentBuild: 27,
        isIOS: true,
      );
      addTearDown(update.dispose);
      await tester.runAsync(update.check);
      expect(fetches, 1);

      // iOS walks through each state on the way out and back in.
      Future<void> backgroundFor(Duration away) async {
        for (final state in [
          AppLifecycleState.inactive,
          AppLifecycleState.hidden,
          AppLifecycleState.paused,
        ]) {
          tester.binding.handleAppLifecycleStateChanged(state);
        }
        now = now.add(away);
        for (final state in [
          AppLifecycleState.hidden,
          AppLifecycleState.inactive,
          AppLifecycleState.resumed,
        ]) {
          tester.binding.handleAppLifecycleStateChanged(state);
        }
        await tester.runAsync(() => Future.delayed(Duration.zero));
        await tester.pump();
      }

      await backgroundFor(const Duration(minutes: 10));
      expect(fetches, 1);
      await backgroundFor(const Duration(minutes: 31));
      expect(fetches, 2);
    });
  });

  group('rules in China', () {
    late List<Uri> requested;

    setUp(() {
      requested = [];
      DioFactory.rulesRepoDio.httpClientAdapter = _RecordingAdapter(requested);
    });
    tearDown(DioFactory.reset);

    test(
      'the rule catalog is fetched from the library server mirror',
      () async {
        await PluginCatalogApi.getPluginList('');
        expect(requested.single.toString(), '$librarySite/rules/index.json');
      },
    );

    test('each rule file is fetched from that mirror too', () async {
      try {
        await PluginCatalogApi.getPlugin('', 'AGE');
      } catch (_) {
        // The fake answers with an empty list, not a rule; only the URL matters.
      }
      expect(requested.single.toString(), '$librarySite/rules/AGE.json');
    });

    test('her phone never set a rule repository, so the catalog and every '
        'rule still come from the official one through the mirror', () async {
      final controller = PluginsController(
        pluginJsonWriter: (_) async {},
        errorReporter: (_, __, ___) {},
      );
      expect(controller.ruleRepository, '');
      await controller.refreshPluginCatalog();
      await controller.tryUpdatePluginByName('AGE');
      expect(requested.map((uri) => uri.toString()), [
        '$librarySite/rules/index.json',
        '$librarySite/rules/AGE.json',
      ]);
    });

    test(
      'her phone never picked a rules mirror, so it stays on the default',
      () async {
        await Hive.box<dynamic>('setting').put('enableGitProxy', true);
        expect(RulesMirror.current, RulesMirror.hk);
        await PluginCatalogApi.getPluginList('');
        expect(requested.single.toString(), '$librarySite/rules/index.json');
      },
    );

    // The pick is written to Hive on disk, which only completes in real time.
    Future<void> pickRulesMirror(WidgetTester tester, String label) async {
      await tester.tap(find.text('规则仓库加速').last);
      await tester.pumpAndSettle();
      await tester.tap(find.text(label).last);
      await tester.pumpAndSettle();
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 50)),
      );
      await tester.pumpAndSettle();
    }

    testWidgets('访问加速 shows 新加坡镜像, and picking it again after another '
        'mirror goes back to it', (tester) async {
      await tester.pumpWidget(
        MaterialApp(
          navigatorKey: rootNavigatorKey,
          navigatorObservers: [KazumiDialog.observer],
          home: const Scaffold(
            body: SettingsList(sections: [NetworkMirrorSettings()]),
          ),
        ),
      );
      expect(find.text('新加坡镜像'), findsOneWidget);

      await pickRulesMirror(tester, 'ghfast');
      await tester.runAsync(() => PluginCatalogApi.getPluginList(''));
      expect(
        requested.last.toString(),
        'https://ghfast.top/${ApiEndpoints.pluginShop}index.json',
      );

      await pickRulesMirror(tester, '新加坡镜像');
      await tester.runAsync(() => PluginCatalogApi.getPluginList(''));
      expect(requested.last.toString(), '$librarySite/rules/index.json');
      // Hive.close in tearDownAll waits on writes started under fake time.
      await tester.runAsync(() => Hive.box<dynamic>('setting').flush());
    });

    testWidgets(
      'when the rule catalog fails, 切换加速 names the mirror and retries '
      'through the mirror she picks',
      (tester) async {
        DioFactory.rulesRepoDio.httpClientAdapter = _RecordingAdapter(
          requested,
          status: 503,
        );
        await tester.pumpWidget(
          MaterialApp(
            navigatorKey: rootNavigatorKey,
            navigatorObservers: [KazumiDialog.observer],
            home: Scaffold(
              body: PluginCatalogView(controller: PluginsController()),
            ),
          ),
        );
        // Loading the catalog and saving the pick both need real time.
        Future<void> settle() async {
          for (var i = 0; i < 3; i++) {
            await tester.runAsync(
              () => Future<void>.delayed(const Duration(milliseconds: 50)),
            );
            await tester.pumpAndSettle();
          }
        }

        await settle();
        expect(requested.single.toString(), '$librarySite/rules/index.json');
        expect(find.textContaining('规则仓库加速：新加坡镜像'), findsOneWidget);

        await tester.tap(find.text('切换加速'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('gh-proxy'));
        await settle();
        expect(
          requested.last.toString(),
          'https://gh-proxy.org/${ApiEndpoints.pluginShop}index.json',
        );
        await tester.runAsync(() => Hive.box<dynamic>('setting').flush());
      },
    );
  });

  group('我的 page', () {
    for (final width in [400.0, 1200.0]) {
      testWidgets('shows 一起看 and opens it (${width.toInt()} px)', (
        tester,
      ) async {
        tester.view.physicalSize = Size(width, 2400);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.reset);
        MyDestination? opened;
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: MySpaceView(
                stats: const WatchStats(),
                onOpen: (d) => opened = d,
              ),
            ),
          ),
        );
        expect(find.text('一起看'), findsOneWidget);
        await tester.tap(find.text('一起看'));
        expect(opened, MyDestination.together);
      });
    }
  });

  group('我的 page with watch history', () {
    final watched = History(
      BangumiItem(
        id: bangumiId,
        type: 2,
        name: 'Fate/Zero',
        nameCn: 'Fate/Zero',
        summary: '',
        airDate: '2011-10-01',
        airWeekday: 6,
        rank: 0,
        images: const {'large': ''},
        tags: const <BangumiTag>[],
        alias: const [],
        ratingScore: 0,
        votes: 0,
        votesCount: const [],
        info: '',
      ),
      2,
      'aafun',
      DateTime(2026, 10, 9, 21),
      '',
      '第2话',
    );
    for (final width in [400.0, 1200.0]) {
      testWidgets('still shows 一起看 and opens it (${width.toInt()} px)', (
        tester,
      ) async {
        tester.view.physicalSize = Size(width, 2400);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.reset);
        MyDestination? opened;
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: MySpaceView(
                stats: const WatchStats(),
                onOpen: (d) => opened = d,
                recent: [watched],
              ),
            ),
          ),
        );
        expect(find.text('继续观看'), findsOneWidget);
        expect(find.text('一起看'), findsOneWidget);
        await tester.tap(find.text('一起看'));
        expect(opened, MyDestination.together);
      });
    }
  });

  group('经典布局', () {
    Future<void> useClassic(WidgetTester tester, bool enabled) =>
        tester.runAsync(() => ClassicLayout.set(enabled));

    setUp(ClassicLayout.debugReset);
    tearDown(() async {
      await GStorage.resetSettings([
        ClassicLayout.setting,
        EpisodeLayout.setting,
        SettingsKeys.defaultCollectLayout,
      ]);
      ClassicLayout.debugReset();
    });

    Future<void> pumpPhone(WidgetTester tester, Widget child) async {
      tester.view.physicalSize = const Size(400, 2400);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(MaterialApp(home: Scaffold(body: child)));
      await tester.pumpAndSettle();
    }

    // The write runs outside fake async, where Hive can finish it.
    Future<void> pick(WidgetTester tester, String style, bool classic) async {
      await tester.runAsync(() async {
        await tester.tap(find.bySemanticsLabel(RegExp('^$style布局')));
        while (ClassicLayout.enabled != classic) {
          await Future<void>.delayed(const Duration(milliseconds: 10));
        }
      });
      await tester.pumpAndSettle();
    }

    Finder style(String name) => find.bySemanticsLabel(RegExp('^$name布局'));

    testWidgets('is off in her app: 外观设置 → 布局 has 新版 picked', (tester) async {
      final semantics = tester.ensureSemantics();
      await pumpPhone(
        tester,
        const SettingsList(sections: [LayoutSettingsSection()]),
      );
      expect(tester.getSemantics(style('新版')), isSemantics(isSelected: true));
      expect(tester.getSemantics(style('经典')), isSemantics(isSelected: false));
      expect(find.text(CollectLayout.list.label), findsOneWidget);
      expect(find.text(EpisodeLayout.auto.label), findsOneWidget);
      semantics.dispose();
    });

    testWidgets('picking 经典 in 外观设置 moves 追番 and 选集 to grids', (tester) async {
      final semantics = tester.ensureSemantics();
      await pumpPhone(
        tester,
        const SettingsList(sections: [LayoutSettingsSection()]),
      );
      await pick(tester, '经典', true);
      expect(tester.getSemantics(style('经典')), isSemantics(isSelected: true));
      expect(find.text(CollectLayout.cards.label), findsOneWidget);
      expect(find.text(EpisodeLayout.grid.label), findsOneWidget);

      await pick(tester, '新版', false);
      expect(find.text(CollectLayout.list.label), findsOneWidget);
      expect(find.text(EpisodeLayout.auto.label), findsOneWidget);
      semantics.dispose();
    });

    testWidgets('界面设置 no longer carries the layout options', (tester) async {
      await pumpPhone(tester, const InterfaceSettingsPage());
      expect(find.text('经典布局'), findsNothing);
      expect(find.text('追番默认布局'), findsNothing);
      expect(find.text('显示评分'), findsOneWidget);
    });

    testWidgets('onboarding offers both styles and keeps the pick', (
      tester,
    ) async {
      final semantics = tester.ensureSemantics();
      await pumpPhone(tester, const LayoutStyleStep());
      expect(find.text('选一个喜欢的布局'), findsOneWidget);
      expect(tester.getSemantics(style('新版')), isSemantics(isSelected: true));
      await pick(tester, '经典', true);
      expect(EpisodeLayout.saved, EpisodeLayout.grid);
      semantics.dispose();
    });

    testWidgets('我的 keeps 一起看 in the list layout at 1200 px', (tester) async {
      await useClassic(tester, true);
      tester.view.physicalSize = const Size(1200, 2400);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      MyDestination? opened;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: MySpaceView(
              stats: const WatchStats(),
              onOpen: (d) => opened = d,
            ),
          ),
        ),
      );
      expect(find.text('数据与应用'), findsOneWidget);
      await tester.tap(find.text('一起看'));
      expect(opened, MyDestination.together);
    });

    testWidgets('turning it on preselects the episode grid', (tester) async {
      await useClassic(tester, true);
      expect(EpisodeLayout.saved, EpisodeLayout.grid);
      await useClassic(tester, false);
      expect(EpisodeLayout.saved, EpisodeLayout.auto);
    });
  });

  group('episode grid on the video page', () {
    Future<List<(int, int)>> pumpPanel(
      WidgetTester tester, {
      required int episodes,
      int selected = 1,
    }) async {
      tester.view.physicalSize = const Size(440, 956);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final picked = <(int, int)>[];
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: EpisodeSelectionPanel(
              title: 'Fate/Zero',
              roads: [
                Road(
                  name: '播放列表1',
                  data: [for (var i = 1; i <= episodes; i++) 'ep$i'],
                  identifier: const [],
                ),
              ],
              selectedRoad: 0,
              selectedEpisode: selected,
              onEpisodeSelected: (episode, road) => picked.add((episode, road)),
              downloads: const {},
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      return picked;
    }

    testWidgets('a 13 episode cour fits on her iPhone, three to a row', (
      tester,
    ) async {
      await pumpPanel(tester, episodes: 13);
      for (var i = 1; i <= 13; i++) {
        expect(find.text('第$i集').hitTestable(), findsOneWidget);
      }
      final second = tester.getTopLeft(find.text('第2集'));
      expect(tester.getTopLeft(find.text('第3集')).dy, second.dy);
      expect(tester.getTopLeft(find.text('第5集')).dy, greaterThan(second.dy));
    });

    testWidgets('tapping an episode plays it on that road', (tester) async {
      final picked = await pumpPanel(tester, episodes: 13);
      await tester.tap(find.text('第5集'));
      expect(picked, [(5, 0)]);
    });

    testWidgets('定位当前集 brings a far episode into view', (tester) async {
      await pumpPanel(tester, episodes: 120, selected: 100);
      expect(find.text('第100集').hitTestable(), findsNothing);
      await tester.tap(find.byTooltip('定位当前集'));
      await tester.pumpAndSettle();
      expect(find.text('第100集').hitTestable(), findsOneWidget);
    });
  });

  group('titled episodes on the video page', () {
    const titles = ['FX战士久留美是怎样炼成的', '有杠杆的地方就有她的身影', '久留美与不可思议的放学后'];

    Future<List<(int, int)>> pumpTitled(WidgetTester tester) async {
      tester.view.physicalSize = const Size(440, 956);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final picked = <(int, int)>[];
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: EpisodeSelectionPanel(
              title: 'FX战士久留美',
              roads: [
                Road(
                  name: '播放列表1',
                  data: [for (var i = 1; i <= titles.length; i++) 'ep$i'],
                  identifier: titles,
                ),
              ],
              selectedRoad: 0,
              selectedEpisode: 1,
              onEpisodeSelected: (episode, road) => picked.add((episode, road)),
              downloads: const {},
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      return picked;
    }

    testWidgets('long names get a full row each and show in full', (
      tester,
    ) async {
      await pumpTitled(tester);
      for (final title in titles) {
        final text = find.text(title);
        expect(text.hitTestable(), findsOneWidget);
        expect(
          tester.renderObject<RenderParagraph>(text).didExceedMaxLines,
          isFalse,
        );
      }
      final first = tester.getTopLeft(find.text(titles[0]));
      final second = tester.getTopLeft(find.text(titles[1]));
      expect(second.dx, first.dx);
      expect(second.dy, greaterThan(first.dy));
    });

    testWidgets('tapping a titled episode plays it', (tester) async {
      final picked = await pumpTitled(tester);
      await tester.tap(find.text(titles[2]));
      expect(picked, [(3, 0)]);
    });
  });

  group('episode layout choice on the video page', () {
    final saved = <EpisodeLayout>[];

    setUp(() async {
      saved.clear();
      EpisodeLayout.debugOnSave = (layout) async => saved.add(layout);
      await GStorage.resetSettings([EpisodeLayout.setting]);
    });
    tearDown(() async {
      EpisodeLayout.debugOnSave = null;
      await GStorage.resetSettings([EpisodeLayout.setting]);
    });

    // Outside fake async, where a Hive write can finish.
    Future<void> useLayout(WidgetTester tester, EpisodeLayout layout) =>
        tester.runAsync(
          () => GStorage.putSetting(EpisodeLayout.setting, layout.name),
        );

    Future<List<(int, int)>> pumpNamed(
      WidgetTester tester,
      List<String> names,
    ) async {
      tester.view.physicalSize = const Size(440, 956);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final picked = <(int, int)>[];
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: EpisodeSelectionPanel(
              title: '测试番剧',
              roads: [
                Road(
                  name: '播放列表1',
                  data: [for (var i = 1; i <= names.length; i++) 'ep$i'],
                  identifier: names,
                ),
              ],
              selectedRoad: 0,
              selectedEpisode: 1,
              onEpisodeSelected: (episode, road) => picked.add((episode, road)),
              downloads: const {},
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      return picked;
    }

    // Compare unselected episodes: the selected one has a status line.
    bool sameRow(WidgetTester tester, String a, String b) =>
        tester.getTopLeft(find.text(a)).dy ==
        tester.getTopLeft(find.text(b)).dy;

    const titled = ['FX战士久留美是怎样炼成的', '有杠杆的地方就有她的身影', '久留美与不可思议的放学后'];

    testWidgets('自动 keeps a grid when names fit a cell in two lines', (
      tester,
    ) async {
      const names = ['第一话 新的开始', '第二话 意外的客人', '第三话 雨中的约定'];
      await pumpNamed(tester, names);
      expect(sameRow(tester, names[1], names[2]), isTrue);
      for (final name in names) {
        expect(
          tester
              .renderObject<RenderParagraph>(find.text(name))
              .didExceedMaxLines,
          isFalse,
        );
      }
    });

    testWidgets('picking 列表 gives every episode a row and is remembered', (
      tester,
    ) async {
      const names = ['第一话 新的开始', '第二话 意外的客人', '第三话 雨中的约定'];
      await pumpNamed(tester, names);
      await tester.tap(find.byTooltip('选集布局：自动'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('列表'));
      await tester.pumpAndSettle();
      expect(sameRow(tester, names[1], names[2]), isFalse);
      expect(saved, [EpisodeLayout.list]);

      await useLayout(tester, EpisodeLayout.list);
      await tester.pumpWidget(const SizedBox());
      await pumpNamed(tester, names);
      expect(find.byTooltip('选集布局：列表'), findsOneWidget);
      expect(sameRow(tester, names[1], names[2]), isFalse);
    });

    testWidgets('网格 keeps long titles in columns, cut to two lines', (
      tester,
    ) async {
      await useLayout(tester, EpisodeLayout.grid);
      final picked = await pumpNamed(tester, titled);
      expect(sameRow(tester, titled[1], titled[2]), isTrue);
      await tester.tap(find.text(titled[2]));
      expect(picked, [(3, 0)]);
    });

    testWidgets('紧凑 fits a 26 episode season on her iPhone', (tester) async {
      await useLayout(tester, EpisodeLayout.compact);
      final names = [for (var i = 1; i <= 26; i++) '第$i集'];
      final picked = await pumpNamed(tester, names);
      for (final name in names) {
        expect(find.text(name).hitTestable(), findsOneWidget);
      }
      await tester.tap(find.text('第26集'));
      expect(picked, [(26, 0)]);
    });
  });

  // Her phone can't bake, but the same build on the PC fills the library she
  // watches from, so its upload and cloud bake settings must stay.
  group('下载设置 on the PC', () {
    testWidgets('still offers 一起看片库 and 云端超分', (tester) async {
      tester.view.physicalSize = const Size(1200, 6000);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final downloads = DownloadController(
        _FakeRepository(),
        _FakeDownloadManager(),
        PluginsController(),
      );
      bootstrapModule(
        createModule(
          register: (c) => c
            ..addInstance<UpscaleController>(
              _NoFfmpeg(
                _FakeRepository(),
                _FakeDownloadManager(),
                downloads,
                ShaderAssetService(),
              ),
            )
            ..addInstance<LibraryController>(library()),
        ),
      );
      await tester.pumpWidget(const MaterialApp(home: DownloadSettingsPage()));
      await tester.pump();
      for (final title in [
        '超分（写入视频，iPad 直接播放）',
        '局域网共享',
        '一起看片库 (上传到服务器，异地一起看)',
        '片库服务器',
        '上传密钥',
        '生成邀请码',
        '超分后自动上传',
        '云端超分 (Runpod)',
        'Runpod API Key',
      ]) {
        expect(find.text(title), findsOneWidget, reason: title);
      }
    });
  });

  // The PC now deletes an original download once its bake is done. Her phone
  // never bakes, so none of her downloads may be touched or lose the
  // shader-free playback they had.
  group('her library downloads after the bake cleanup', () {
    late Directory downloads;
    setUp(
      () async => downloads = await Directory.systemTemp.createTemp(
        'kazumi_partner_downloads_',
      ),
    );
    tearDown(() => downloads.delete(recursive: true));

    (DownloadRecord, DownloadEpisode, File) libraryDownload() {
      final (record, episode) = LibraryEpisode.fromJson(
        _episodeJson(),
      ).manifest.toDownloadEntities();
      final dir = p.join(downloads.path, '${bangumiId}_aafun', '2');
      final video = File(p.join(dir, 'video.mp4'))
        ..createSync(recursive: true)
        ..writeAsStringSync('upscaled by the PC');
      episode
        ..status = DownloadStatus.completed
        ..downloadDirectory = dir
        ..localM3u8Path = video.path
        ..totalBytes = video.lengthSync();
      record.episodes[episode.episodeNumber] = episode;
      return (record, episode, video);
    }

    test('a library episode still plays without shaders on top', () {
      final (_, episode, _) = libraryDownload();
      expect(episode.playsUpscaled, isTrue);
    });

    test('an original-quality download keeps her shader setting', () {
      final (_, episode, _) = libraryDownload();
      episode.preUpscaled = false;
      expect(episode.playsUpscaled, isFalse);
    });

    test('opening the app leaves her downloads as they were', () async {
      final (record, episode, video) = libraryDownload();
      final repository = _RecordsRepository([record]);
      await UpscaleController(
        repository,
        _FakeDownloadManager(),
        DownloadController(
          repository,
          _FakeDownloadManager(),
          PluginsController(),
        ),
        ShaderAssetService(),
      ).init();
      // Cleanup runs after init returns.
      await Future.delayed(const Duration(milliseconds: 200));
      expect(video.readAsStringSync(), 'upscaled by the PC');
      expect(episode.localM3u8Path, video.path);
      expect(episode.status, DownloadStatus.completed);
      expect(episode.playsUpscaled, isTrue);
      expect(repository.puts, 0);
    });
  });

  // Since the upstream merge after 2.4.2, every finished download fetches
  // DanDanPlay danmaku into danmaku.json. A library episode arrives with the
  // danmaku the PC shipped in that same file.
  group('her library download finishing', () {
    late Directory downloads;
    late List<Uri> requested;
    setUp(() async {
      downloads = await Directory.systemTemp.createTemp(
        'kazumi_partner_danmaku_',
      );
      requested = [];
      DioFactory.apiDio.httpClientAdapter = _DanDanAdapter(requested);
    });
    tearDown(() async {
      DioFactory.reset();
      await downloads.delete(recursive: true);
    });

    test('keeps the library danmaku and asks DanDanPlay nothing', () async {
      final (record, episode) = LibraryEpisode.fromJson(
        _episodeJson(),
      ).manifest.toDownloadEntities();
      final dir = p.join(downloads.path, '${bangumiId}_aafun', '2');
      final danmaku = File(p.join(dir, 'danmaku.json'))
        ..createSync(recursive: true)
        ..writeAsStringSync('from the library');
      episode
        ..status = DownloadStatus.downloading
        ..downloadDirectory = dir;
      record.episodes[episode.episodeNumber] = episode;
      final manager = _ProgressManager();
      await DownloadController(
        _EpisodesRepository([record]),
        manager,
        PluginsController(),
      ).init();

      episode.status = DownloadStatus.completed;
      manager.onProgress!(record.key, episode.episodeNumber, episode, 0);
      // The danmaku fetch is fire and forget.
      await Future.delayed(const Duration(milliseconds: 300));
      expect(requested, isEmpty);
      expect(danmaku.readAsStringSync(), 'from the library');
    });
  });

  // Her phone never reaches the tray: it sits behind isDesktop() and Windows
  // window events. The merge moved the PC's tray icon handling into
  // TrayService, which her app now imports.
  group('the PC tray', () {
    const channel = MethodChannel('tray_manager');
    final calls = <String>[];
    setUp(() {
      calls.clear();
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
            calls.add(call.method);
            return null;
          });
    });
    tearDown(
      () => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, null),
    );

    test(
      'shows the icon only while the window is hidden, and quitting removes it',
      () async {
        await TrayService.initialize();
        expect(calls, ['setToolTip', 'setContextMenu']);

        calls.clear();
        await TrayService.setWindowsIconVisible(true);
        await TrayService.setWindowsIconVisible(true);
        expect(calls, ['setIcon']);

        calls.clear();
        await TrayService.setWindowsIconVisible(false);
        expect(calls, ['destroy']);

        // The plugin's destroy assumes an icon, so quitting with the window
        // showing leaves the tray alone.
        calls.clear();
        await TrayService.dispose();
        expect(calls, isEmpty);

        await TrayService.setWindowsIconVisible(true);
        calls.clear();
        await TrayService.dispose();
        expect(calls, ['destroy']);
      },
      skip: !Platform.isWindows,
    );
  });
}

Map<String, dynamic> _episodeJson() => {
  'id': episodeId,
  'version': 1,
  'bangumiId': bangumiId,
  'pluginName': 'aafun',
  'bangumiName': 'Fate/Zero',
  'episodeNumber': 2,
  'watchedBy': [herName],
};

PlayerSyncPlayController _syncController() => PlayerSyncPlayController(
  bangumiId: () => bangumiId,
  currentEpisode: () => 2,
  currentRoad: () => 0,
  playing: () => false,
  currentPosition: () => Duration.zero,
  playerPosition: () => Duration.zero,
  duration: () => const Duration(minutes: 24),
  completed: () => false,
  pause: ({enableSync = true}) async {},
  play: ({enableSync = true}) async {},
  seek: (_, {enableSync = true}) async {},
  setRateFactor: (_) async {},
  clock: DateTime.now,
);

class _FakePlayer implements PlayerController {
  final rooms = <(String, String)>[];
  bool alreadyInRoom = false;
  late final PlayerSyncPlayController _sync = _syncController();

  @override
  int get bangumiId => 10639;

  @override
  PlayerSyncPlayController get syncplay =>
      alreadyInRoom ? _InRoomSync() : _sync;

  @override
  Future<void> createSyncPlayRoom(
    String room,
    String username,
    EpisodeChanger changeEpisode,
  ) async {
    rooms.add((room, username));
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

class _InRoomSync implements PlayerSyncPlayController {
  @override
  bool get inRoom => true;

  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

class _Recorder extends HttpOverrides {
  _Recorder(this.seen, this.target);

  final List<Seen> seen;
  final Uri target;

  @override
  HttpClient createHttpClient(SecurityContext? context) =>
      _RoutingClient(super.createHttpClient(context), seen, target);
}

class _RoutingClient implements HttpClient {
  _RoutingClient(this._real, this._seen, this._target);

  final HttpClient _real;
  final List<Seen> _seen;
  final Uri _target;

  @override
  Future<HttpClientRequest> openUrl(String method, Uri url) {
    _seen.add(Seen(method, url));
    if (url.host == Uri.parse(hkSite).host) {
      return Future.error(SocketException('HK is retired', address: null));
    }
    return _real.openUrl(
      method,
      url.replace(
        scheme: _target.scheme,
        host: _target.host,
        port: _target.port,
      ),
    );
  }

  @override
  Future<HttpClientRequest> getUrl(Uri url) => openUrl('GET', url);

  @override
  Future<HttpClientRequest> postUrl(Uri url) => openUrl('POST', url);

  @override
  Future<HttpClientRequest> deleteUrl(Uri url) => openUrl('DELETE', url);

  @override
  Duration? get connectionTimeout => _real.connectionTimeout;

  @override
  set connectionTimeout(Duration? value) => _real.connectionTimeout = value;

  @override
  void close({bool force = false}) => _real.close(force: force);

  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

class _RecordingAdapter implements HttpClientAdapter {
  _RecordingAdapter(this.urls, {this.status = 200});

  final List<Uri> urls;
  final int status;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<List<int>>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    urls.add(options.uri);
    return ResponseBody.fromString('[]', status);
  }

  @override
  void close({bool force = false}) {}
}

class _FakeRepository implements IDownloadRepository {
  @override
  List<DownloadRecord> getAllRecords() => [];

  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

class _RecordsRepository implements IDownloadRepository {
  _RecordsRepository(this.records);

  final List<DownloadRecord> records;
  int puts = 0;

  @override
  List<DownloadRecord> getAllRecords() => records;

  @override
  DownloadRecord? getRecord(String key) =>
      records.where((r) => r.key == key).firstOrNull;

  @override
  Future<void> putRecord(DownloadRecord record) async => puts++;

  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

class _EpisodesRepository extends _RecordsRepository {
  _EpisodesRepository(super.records);

  @override
  Future<void> updateEpisode(
    String recordKey,
    int episodeNumber,
    DownloadEpisode episode,
  ) async {}
}

class _ProgressManager implements IDownloadManager {
  @override
  void Function(String, int, DownloadEpisode, double)? onProgress;

  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

/// Answers every DanDanPlay call as if it had danmaku for the episode.
class _DanDanAdapter implements HttpClientAdapter {
  _DanDanAdapter(this.urls);

  final List<Uri> urls;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<List<int>>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    urls.add(options.uri);
    return ResponseBody.fromString(
      jsonEncode({
        'errorCode': 0,
        'success': true,
        'errorMessage': '',
        'bangumi': {'animeId': 4242, 'episodes': []},
        'comments': [
          {'cid': 1, 'p': '1.00,1,16777215,0', 'm': 'DanDanPlay'},
        ],
      }),
      200,
      headers: {
        Headers.contentTypeHeader: [Headers.jsonContentType],
      },
    );
  }

  @override
  void close({bool force = false}) {}
}

class _FakeDownloadManager implements IDownloadManager {
  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

/// Answers the settings page's ffmpeg probe without starting a process.
class _NoFfmpeg extends UpscaleController {
  _NoFfmpeg(super.repository, super.manager, super.downloads, super.shaders);

  @override
  Future<(FfmpegInfo?, String?)> detectFfmpeg() async => (null, null);
}

class _FakeHistoryRepository implements IHistoryRepository {
  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

class _FakeShieldRepository implements IDanmakuShieldRepository {
  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

class _TestPaths extends PathProviderPlatform {
  _TestPaths(this.path);
  final String path;

  @override
  Future<String?> getApplicationSupportPath() async => path;
}

Future<void> _noEpisodeChange(
  int episode, {
  int currentRoad = 0,
  int offset = 0,
}) async {}

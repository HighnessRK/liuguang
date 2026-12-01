import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:integration_test/integration_test.dart';
import 'package:liuguang/core/api.dart';
import 'package:liuguang/core/models.dart';
import 'package:liuguang/core/store.dart';
import 'package:liuguang/main.dart';
import 'package:liuguang/screens/editor.dart';
import 'package:liuguang/screens/gen.dart';
import 'package:liuguang/screens/library.dart';
import 'package:liuguang/ui/glass.dart';
import 'package:shared_preferences/shared_preferences.dart';

class Fixture implements HttpClientAdapter {
  Fixture(this.bytes);
  final Uint8List bytes;
  final calls = <RequestOptions>[];
  final stages = <String>[];
  var polls = 0;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? body,
    Future<void>? cancelFuture,
  ) async {
    await body?.drain<void>();
    calls.add(options);
    final route = options.uri.path;
    final Object result;
    if (route.endsWith('/async')) {
      result = {
        'id': 'imgtask_usb_a',
        'poll_url': '/v1/images/tasks/imgtask_usb_a',
      };
    } else if (route.contains('/images/tasks/')) {
      polls++;
      if (polls == 1) {
        result = {'status': 'queued'};
      } else if (polls == 2) {
        result = {'status': 'processing', 'progress': '48%'};
      } else if (polls == 3 &&
          const bool.fromEnvironment('V115_NOTIFICATION_PROBE')) {
        // Keep the 48% notification available for an external USB observation.
        print('LIUGUANG_V115_NOTIFICATION_READY');
        await Future<void>.delayed(const Duration(seconds: 22));
        result = {
          'status': 'completed',
          'image_url': 'https://fixture.invalid/output',
        };
      } else {
        result = {
          'status': 'completed',
          'image_url': 'https://fixture.invalid/output',
        };
      }
    } else if (route == '/output') {
      expect(options.headers['Authorization'], isNull);
      return ResponseBody.fromBytes(bytes, 200);
    } else if (route.endsWith('/chat/completions')) {
      result = {
        'choices': [
          {
            'message': {'content': '["城市开场", "夜晚灯光"]'},
          },
        ],
      };
    } else {
      result = {
        'data': [
          {'b64_json': base64Encode(bytes)},
        ],
      };
    }
    return ResponseBody.fromString(
      jsonEncode(result),
      200,
      headers: {
        'content-type': ['application/json'],
      },
    );
  }

  @override
  void close({bool force = false}) {}
}

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  testWidgets(
    'USB V1.1.5 gen, connection switching, night editor and provider stages',
    (tester) async {
      SharedPreferences.setMockInitialValues({'update_auto': false});
      FlutterSecureStorage.setMockInitialValues({});
      final folder = await Directory.systemTemp.createTemp('liuguang_v115_');
      final file = File('${folder.path}/night.png');
      final image = img.Image(width: 192, height: 128);
      img.fill(image, color: img.ColorRgb8(20, 36, 64));
      final bytes = img.encodePng(image);
      await file.writeAsBytes(bytes);
      final store = AppStore()
        ..directory = folder
        ..prefs = await SharedPreferences.getInstance()
        ..imageApi = EndpointConfig(
          baseUrl: 'https://www.sui-xiang.net/v1',
          key: 'test-sui',
          model: 'gpt-image-2',
          protocol: ApiProtocol.gptImage,
        )
        ..chatApi = EndpointConfig(
          baseUrl: 'https://fixture.invalid/v1',
          key: 'test-chat',
          model: 'fixture-chat',
        );
      store.artworks.add(
        Artwork(
          id: 'fixture',
          path: file.path,
          prompt: '',
          model: '',
          kind: '夜景测试原图',
          created: DateTime(2026),
          width: 192,
          height: 128,
        ),
      );
      final adapter = Fixture(bytes);
      final api = StudioApi(
        store,
        dio: Dio()..httpClientAdapter = adapter,
        pollInterval: const Duration(milliseconds: 900),
      );
      Future<void> tap(Finder finder) async {
        await tester.ensureVisible(finder);
        await tester.pumpAndSettle();
        await tester.tap(finder.hitTestable());
        await tester.pumpAndSettle();
      }

      Future<void> until(bool Function() check) async {
        for (var i = 0; i < 480 && !check(); i++) {
          await tester.pump(const Duration(milliseconds: 40));
          await Future<void>.delayed(const Duration(milliseconds: 40));
        }
        expect(check(), isTrue);
        await tester.pumpAndSettle();
      }

      try {
        await tester.pumpWidget(LiuguangApp(store: store, api: api));
        await tester.pumpAndSettle();
        await tap(find.text('gen'));
        final gen = find.byType(GenScreen);
        expect(gen, findsOneWidget);
        final input = find
            .descendant(of: gen, matching: find.byType(TextField))
            .first;
        await tester.enterText(input, '以夜色为主的场景');
        FocusManager.instance.primaryFocus?.unfocus();
        await tester.pumpAndSettle();
        final start = find.text('开始生成');
        if (start.evaluate().isEmpty) {
          await tester.scrollUntilVisible(
            start,
            220,
            scrollable: find
                .descendant(of: gen, matching: find.byType(Scrollable))
                .first,
          );
        }
        await tester.ensureVisible(start);
        await tester.pumpAndSettle();
        await tester.tap(start.hitTestable());
        await tester.pump(const Duration(milliseconds: 120));
        expect(find.text('gen 正在创作'), findsOneWidget);
        await until(() => adapter.polls >= 3 && start.evaluate().isNotEmpty);
        expect(
          adapter.calls.where((call) => call.method == 'POST'),
          hasLength(1),
        );
        expect(
          adapter.calls.where(
            (call) => call.uri.path.contains('/images/tasks/'),
          ),
          hasLength(3),
        );
        if (find.textContaining('48%').evaluate().isEmpty) {
          await tester.scrollUntilVisible(
            find.textContaining('48%'),
            140,
            scrollable: find
                .descendant(of: gen, matching: find.byType(Scrollable))
                .first,
          );
        }
        expect(find.textContaining('48%'), findsOneWidget);
        if (const bool.fromEnvironment('V115_NOTIFICATION_PROBE')) return;
        final genScroll = find
            .descendant(of: gen, matching: find.byType(Scrollable))
            .first;
        await tester.scrollUntilVisible(
          find.text('存入作品'),
          220,
          scrollable: genScroll,
        );
        await tap(find.text('存入作品'));
        await until(() => store.artworks.any((art) => art.kind == 'gen 工作台'));
        await until(() => find.byType(ArtworkDetail).evaluate().isNotEmpty);
        final detailScroll = find
            .descendant(
              of: find.byType(ArtworkDetail),
              matching: find.byType(Scrollable),
            )
            .first;
        final continueEditing = find.text('继续修图');
        if (continueEditing.evaluate().isEmpty) {
          final position = tester.state<ScrollableState>(detailScroll).position;
          for (
            var offset = 80.0;
            continueEditing.evaluate().isEmpty &&
                offset <= position.maxScrollExtent + 80;
            offset += 80
          ) {
            position.jumpTo(offset.clamp(0, position.maxScrollExtent));
            await tester.pumpAndSettle();
          }
        }
        expect(continueEditing, findsOneWidget);
        await tap(continueEditing);
        final editor = find.byType(EditorScreen);
        await until(
          () => find.byKey(const Key('editor-preview')).evaluate().length == 1,
        );
        await tap(find.byTooltip('展开操作区'));
        expect(find.byKey(const Key('editor-preview')), findsNothing);
        await tap(find.byTooltip('显示照片预览'));
        expect(find.byKey(const Key('editor-preview')), findsOneWidget);
        await tap(
          find.descendant(of: editor, matching: find.text('传奇二瞬')).first,
        );
        final night = find.descendant(of: editor, matching: find.text('夜景美化'));
        final panel = find
            .descendant(of: editor, matching: find.byType(Scrollable))
            .last;
        await tester.scrollUntilVisible(night, 130, scrollable: panel);
        await tap(night);
        await tester.scrollUntilVisible(
          find.text('开始夜景美化'),
          140,
          scrollable: panel,
        );
        expect(find.text('开始夜景美化'), findsOneWidget);
        final visionToggle = find
            .descendant(of: editor, matching: find.byType(GlassToggle))
            .first;
        await tap(visionToggle);
        await tap(find.text('开始夜景美化'));
        await until(
          () => store.artworks.any((art) => art.kind.contains('夜景美化')),
        );
        final nightCall = adapter.calls
            .where((call) => call.uri.path.endsWith('/images/edits/async'))
            .single;
        expect(
          Map.fromEntries((nightCall.data as FormData).fields)['prompt'],
          contains('不把夜景提亮成白天'),
        );
        await store.applyEndpoint(
          EndpointRole.image,
          null,
          newLabel: '第二套测试连接',
        );
        store.imageApi = EndpointConfig(
          baseUrl: 'https://api.tinysnow.one/v1',
          key: 'test-snow',
          model: 'gpt-image-2.6-sunburst',
          protocol: ApiProtocol.gptImage,
        );
        await store.saveSettings(keys: true);
        final data =
            jsonDecode(store.prefs.getString('endpoints_image')!) as Map;
        expect(data['items'], hasLength(2));
        expect(jsonEncode(data), isNot(contains('test-snow')));
        final prior = store.endpoints[EndpointRole.image]!.first;
        expect(prior.config.key, 'test-sui');
        await api.generate(
          prompt: '合成测试',
          options: GenerationOptions(width: 192, height: 128),
          inputs: [file.path, file.path],
        );
        final snow = adapter.calls.last;
        expect(snow.uri.host, 'api.tinysnow.one');
        expect(snow.uri.path, '/v1/images/edits');
        expect(snow.headers['Authorization'], 'Bearer test-snow');
        final form = snow.data as FormData;
        expect(form.files.map((entry) => entry.key), ['image', 'image']);
        expect(Map.fromEntries(form.fields)['response_format'], 'b64_json');
        await store.applyEndpoint(EndpointRole.image, prior);
        expect(store.imageApi.key, 'test-sui');
        expect(store.imageApi.baseUrl, 'https://www.sui-xiang.net/v1');
        expect(tester.takeException(), isNull);
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pumpAndSettle();
        await folder.delete(recursive: true);
      }
    },
  );
}

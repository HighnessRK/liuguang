import 'dart:convert';
import 'dart:typed_data';
import 'dart:ui' show Offset, Rect;

import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:liuguang/core/api.dart';
import 'package:liuguang/core/gen_workflow.dart';
import 'package:liuguang/core/models.dart';
import 'package:liuguang/core/vector_image.dart';
import 'package:liuguang/screens/deepseek.dart';
import 'package:liuguang/screens/gen_canvas.dart';
import 'package:liuguang/screens/gen_gif.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test(
    'night edit fits GPT Image 2 limits and preserves the exact 4:3 ratio',
    () {
      final old = matchedPhotoOptions(4096, 3072);
      final request = compatibleNightOptions(old, 'gpt-image-2.6-sunburst');
      expect(old.size, '4096x3072');
      expect(request.width, lessThanOrEqualTo(3840));
      expect(request.width * request.height, lessThanOrEqualTo(8294400));
      expect(request.width * 3, request.height * 4);
      expect(request.width % 16, 0);
      expect(request.height % 16, 0);
      expect(compatibleNightOptions(old, 'gpt-image-1').size, '1536x1024');
      expect(compatibleNightOptions(old, 'other').size, old.size);
    },
  );

  test(
    'sticker image text excludes ASCII, full-width and nested directions',
    () {
      expect(splitStickerCaption('开心（拿棒棒糖）'), (
        caption: '开心',
        direction: '拿棒棒糖',
      ));
      expect(splitStickerCaption('(吃西瓜)'), (caption: '', direction: '吃西瓜'));
      expect(splitStickerCaption('开心(手持红伞（右手））！（在走路）'), (
        caption: '开心！',
        direction: '手持红伞（右手）；在走路',
      ));
      expect(splitStickerCaption('开始（挥手'), (caption: '开始', direction: '挥手'));
    },
  );

  test('canvas layer coordinates survive persistence and a region mask is transparent only within the selection', () async {
    final source = CanvasNode(
      'arrow',
      const Rect.fromLTWH(40, 80, 90, 30),
      points: const [Offset(40, 80), Offset(130, 110)],
    );
    final restored = CanvasNode.fromJson(
      jsonDecode(jsonEncode(source.toJson())) as Map,
    );
    expect(
      restored.move(const Offset(12, 6)).points.last,
      const Offset(142, 116),
    );
    final bytes = await canvasRegionMask(
      12,
      10,
      const Rect.fromLTRB(.25, .2, .75, .7),
    );
    final mask = img.decodePng(bytes)!;
    expect(mask.getPixel(1, 2).a, 255);
    expect(mask.getPixel(4, 3).a, 0);
    expect(mask.getPixel(9, 7).a, 255);
  });

  test('workflow validates schema and puts references in numeric node order', () {
    const json =
        '{"10":{"class_type":"LoadImage","inputs":{"image":"{{image}}"}},"2":{"class_type":"LoadImage","inputs":{"image":"{{image}}"}},"4":{"class_type":"Prompt","inputs":{"text":"图 {{prompt}}","width":"{{width}}","seed":"{{seed}}"}}}';
    expect(workflowImageCount(json), 2);
    final graph = fillWorkflow(
      json,
      '桥下水面',
      21,
      GenerationOptions(width: 1280),
      ['a.png', 'b.png'],
    );
    expect(graph['2']['inputs']['image'], 'a.png');
    expect(graph['10']['inputs']['image'], 'b.png');
    expect(graph['4']['inputs'], {'text': '图 桥下水面', 'width': 1280, 'seed': 21});
    expect(
      () => fillWorkflow(json, '桥下水面', 21, GenerationOptions(), []),
      throwsA(isA<StudioException>()),
    );
  });

  test(
    'SVG generation omits raster size and denies remote or scripted content',
    () {
      final options = GenerationOptions(format: 'svg');
      final payload = imagePayload(
        EndpointConfig(protocol: ApiProtocol.gptImage),
        options,
        '圆形',
      );
      expect(payload['output_format'], 'svg');
      expect(payload, isNot(contains('size')));
      String? svg(String source) =>
          sanitizeSvg(Uint8List.fromList(utf8.encode(source)));
      expect(
        svg(
          '<svg xmlns="http://www.w3.org/2000/svg"><circle cx="5" cy="5" r="3"/></svg>',
        ),
        contains('<circle'),
      );
      expect(svg('<svg><script>test</script></svg>'), isNull);
      expect(
        svg('<svg><use href="https://example.com/other.svg#x"/></svg>'),
        isNull,
      );
      expect(svg('<svg><style>@import "remote.css";</style></svg>'), isNull);
    },
  );

  test(
    'GIF retains decoded frame durations and exposes a PNG for each frame',
    () {
      final source = img.GifEncoder(repeat: 0);
      source.addFrame(
        img.fill(
          img.Image(width: 10, height: 10),
          color: img.ColorRgb8(0, 0, 0),
        ),
        duration: 12,
      );
      source.addFrame(
        img.fill(
          img.Image(width: 10, height: 10),
          color: img.ColorRgb8(220, 14, 48),
        ),
        duration: 18,
      );
      final decoded = readGenGif(Uint8List.fromList(source.finish()!));
      expect(decoded.durations, [120, 180]);
      expect(img.decodePng(decoded.frames[1])!.getPixel(2, 2).r, 220);
    },
  );
}

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:crypto/crypto.dart';
import 'package:flutter/material.dart';
import 'package:image_picker/image_picker.dart';

import '../core/imaging.dart';
import '../core/store.dart';
import '../ui/glass.dart';
import 'library.dart' show pickArtworkPaths;

enum CanvasTool { move, frame, arrow, pen, text, region }

class CanvasNode {
  const CanvasNode(
    this.type,
    this.bounds, {
    this.content = '',
    this.points = const [],
    this.color = 0xff3654c8,
  });
  final String type, content;
  final Rect bounds;
  final List<Offset> points;
  final int color;
  CanvasNode move(Offset delta) => CanvasNode(
    type,
    bounds.shift(delta),
    content: content,
    color: color,
    points: points.map((point) => point + delta).toList(),
  );

  Map<String, Object> toJson() => {
    'type': type,
    'content': content,
    'color': color,
    'rect': [bounds.left, bounds.top, bounds.width, bounds.height],
    'points': [
      for (final point in points) [point.dx, point.dy],
    ],
  };

  factory CanvasNode.fromJson(Map json) {
    final rect = List<num>.from(json['rect']);
    return CanvasNode(
      json['type'],
      Rect.fromLTWH(
        rect[0].toDouble(),
        rect[1].toDouble(),
        rect[2].toDouble(),
        rect[3].toDouble(),
      ),
      content: json['content'],
      color: json['color'],
      points: [
        for (final point in json['points'] as List)
          Offset((point[0] as num).toDouble(), (point[1] as num).toDouble()),
      ],
    );
  }
}

class CanvasInput {
  const CanvasInput({
    required this.composition,
    required this.references,
    this.mask,
  });
  final String composition;
  final List<String> references;
  final Uint8List? mask;
}

class GenCanvas extends StatefulWidget {
  const GenCanvas({super.key, required this.store, this.incoming = const []});
  final AppStore store;
  final List<String> incoming;

  @override
  State<GenCanvas> createState() => _GenCanvasState();
}

class _GenCanvasState extends State<GenCanvas> {
  static const boardSize = Size(16384, 16384);
  static const origin = Offset(8040, 8050);
  static const colors = [
    0xff3654c8,
    0xffd74c7b,
    0xff168b79,
    0xffdc7b24,
    0xff212634,
  ];
  final transform = TransformationController();
  final list = <CanvasNode>[];
  final snapshots = <List<CanvasNode>>[];
  final redo = <List<CanvasNode>>[];
  final images = <String, ui.Image>{};
  final picked = <int>{};
  CanvasTool tool = CanvasTool.move;
  CanvasNode? drawing;
  Offset? start;
  Rect? region;
  int color = colors.first;
  bool initialized = false, busy = false, multiSelect = false;
  int? dragged;
  Offset? momentum;
  late final directory = Directory('${widget.store.directory.path}/gen_canvas');
  late final document = File('${directory.path}/board.json');
  Future<void> writes = Future.value();

  @override
  void initState() {
    super.initState();
    unawaited(load());
  }

  Future<void> load() async {
    try {
      if (await document.exists()) {
        final content = jsonDecode(await document.readAsString()) as List;
        final saved = content
            .take(300)
            .map((row) => CanvasNode.fromJson(row as Map))
            .toList();
        for (final path
            in saved
                .where((node) => node.type == 'image')
                .map((node) => node.content)
                .toSet()) {
          try {
            await decode(path);
          } catch (_) {
            /* Keep the layer visible even if its file is missing. */
          }
        }
        if (!mounted) return;
        setState(() => list.addAll(saved));
      }
      if (!mounted) return;
      final prefs = widget.store.prefs;
      final pending = prefs.getStringList('gen_canvas_results') ?? [];
      for (final path in {...pending, ...widget.incoming.take(8)}) {
        if (await File(path).exists()) await insertImage(path);
      }
      await writes;
      if (pending.isNotEmpty) await prefs.remove('gen_canvas_results');
    } catch (_) {
      if (mounted) toast(context, '部分画布内容无法读取');
    }
  }

  Future<ui.Image> decode(String path) async {
    final cached = images[path];
    if (cached != null) return cached;
    final buffer = await ui.ImmutableBuffer.fromFilePath(path);
    final descriptor = await ui.ImageDescriptor.encoded(buffer);
    try {
      final scale = math.min(
        1.0,
        1536 / math.max(descriptor.width, descriptor.height),
      );
      final codec = await descriptor.instantiateCodec(
        targetWidth: (descriptor.width * scale).round().clamp(1, 1536),
        targetHeight: (descriptor.height * scale).round().clamp(1, 1536),
      );
      try {
        final image = (await codec.getNextFrame()).image;
        if (!mounted) {
          image.dispose();
          throw StateError('Canvas closed');
        }
        return images[path] = image;
      } finally {
        codec.dispose();
      }
    } finally {
      descriptor.dispose();
      buffer.dispose();
    }
  }

  void save() {
    final data = jsonEncode(list.map((node) => node.toJson()).toList());
    writes = writes.catchError((Object _) {}).then((_) async {
      await directory.create(recursive: true);
      final temp = await File('${document.path}.tmp')
          .writeAsString(data, flush: true);
      await temp.rename(document.path);
    });
    unawaited(
      writes.catchError((Object _) {
        if (mounted) toast(context, '画布保存失败');
      }),
    );
  }

  void remember() {
    snapshots.add(List.of(list));
    if (snapshots.length > 40) snapshots.removeAt(0);
    redo.clear();
  }

  void change(VoidCallback mutation) {
    remember();
    setState(mutation);
    save();
  }

  void undo(bool forward) {
    final source = forward ? redo : snapshots;
    if (source.isEmpty) return;
    final target = forward ? snapshots : redo;
    target.add(List.of(list));
    setState(() {
      list
        ..clear()
        ..addAll(source.removeLast());
      picked.clear();
    });
    save();
  }

  Future<void> insertImage(String input) async {
    if (!mounted || list.length >= 300) return;
    final source = File(input);
    final fingerprint = await sha256.bind(source.openRead()).first;
    final copy = File('${directory.path}/$fingerprint');
    final existing = list.indexWhere(
      (node) =>
          node.type == 'image' &&
          (node.content == input || node.content == copy.path),
    );
    if (!mounted) return;
    if (existing >= 0) {
      setState(
        () => picked
          ..clear()
          ..add(existing),
      );
      return;
    }
    if (images.length >= 24) throw StateError('画布最多加载 24 张图片');
    await directory.create(recursive: true);
    if (copy.path != input && !await copy.exists())
      await File(input).copy(copy.path);
    final image = await decode(copy.path);
    if (!mounted) return;
    final leftTop =
        transform.toScene(const Offset(32, 42)) +
        Offset(16.0 * (list.length % 7), 16.0 * (list.length % 7));
    final width = image.width >= image.height
        ? 245.0
        : 245.0 * image.width / image.height;
    final height = image.width >= image.height
        ? 245.0 * image.height / image.width
        : 245.0;
    change(() {
      picked
        ..clear()
        ..add(list.length);
      list.add(
        CanvasNode('image', leftTop & Size(width, height), content: copy.path),
      );
    });
  }

  Future<void> importImage(bool gallery) async {
    try {
      final paths = gallery
          ? await pickArtworkPaths(context, widget.store, limit: 8)
          : (await ImagePicker().pickMultiImage(limit: 8))
                .map((file) => file.path)
                .toList();
      for (final path in paths) {
        await insertImage(path);
      }
    } catch (_) {
      if (mounted) toast(context, '无法导入图片或画布图片已达上限');
    }
  }

  void selectAt(Offset position) {
    final index = list.lastIndexWhere(
      (node) => node.bounds.inflate(10).contains(position),
    );
    setState(() {
      if (!multiSelect) picked.clear();
      if (index >= 0 && !picked.add(index) && multiSelect) picked.remove(index);
    });
  }

  Future<void> putText(Offset point) async {
    var value = '';
    final accepted = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('添加文字'),
        content: TextField(
          autofocus: true,
          maxLength: 150,
          onChanged: (text) => value = text,
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('取消'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('添加'),
          ),
        ],
      ),
    );
    if (!mounted ||
        accepted != true ||
        value.trim().isEmpty ||
        list.length >= 300)
      return;
    change(
      () => list.add(
        CanvasNode(
          'text',
          point & const Size(206, 84),
          content: value.trim(),
          color: color,
        ),
      ),
    );
  }

  void startDrag(Offset point) {
    if (tool == CanvasTool.move) {
      final index = list.lastIndexWhere(
        (node) => node.bounds.inflate(8).contains(point),
      );
      if (index < 0) return;
      remember();
      dragged = index;
      momentum = point;
      if (!picked.contains(index))
        picked
          ..clear()
          ..add(index);
      setState(() {});
    } else if (tool != CanvasTool.text) {
      start = point;
      drawing = CanvasNode(
        tool.name,
        point & Size.zero,
        points: [point],
        color: color,
      );
    }
  }

  void drag(Offset point) {
    if (dragged != null && momentum != null) {
      final delta = point - momentum!;
      setState(() {
        for (final index in picked) {
          list[index] = list[index].move(delta);
        }
      });
      momentum = point;
      return;
    }
    final begin = start;
    final previous = drawing;
    if (begin == null || previous == null) return;
    final points = tool == CanvasTool.pen
        ? [...previous.points, point]
        : [begin, point];
    final bounds = tool == CanvasTool.pen
        ? previous.bounds.expandToInclude(point & const Size(1, 1))
        : Rect.fromPoints(begin, point);
    final node = CanvasNode(tool.name, bounds, points: points, color: color);
    setState(() => drawing = node);
  }

  void endDrag() {
    if (dragged != null) {
      dragged = null;
      momentum = null;
      save();
      return;
    }
    final node = drawing;
    if (node != null && node.bounds.longestSide >= 5) {
      if (tool == CanvasTool.region) {
        setState(() => region = node.bounds);
      } else if (list.length < 300) {
        change(() => list.add(node));
      }
    }
    start = null;
    setState(() => drawing = null);
  }

  void scaleSelected(double multiplier) {
    if (picked.isEmpty) return;
    final bounds = picked
        .map((index) => list[index].bounds)
        .reduce((a, b) => a.expandToInclude(b));
    final center = bounds.center;
    Offset adjust(Offset point) => center + (point - center) * multiplier;
    change(() {
      for (final index in picked) {
        final node = list[index];
        list[index] = CanvasNode(
          node.type,
          Rect.fromPoints(
            adjust(node.bounds.topLeft),
            adjust(node.bounds.bottomRight),
          ),
          content: node.content,
          color: node.color,
          points: node.points.map(adjust).toList(),
        );
      }
    });
  }

  void front() {
    if (picked.isEmpty) return;
    final chosen = picked.toList()..sort();
    final layers = chosen.map((index) => list[index]).toList();
    change(() {
      for (final index in chosen.reversed) {
        list.removeAt(index);
      }
      final start = list.length;
      list.addAll(layers);
      picked
        ..clear()
        ..addAll([for (var i = start; i < list.length; i++) i]);
    });
  }

  Future<void> export({required bool forAI}) async {
    if (busy || list.isEmpty) return;
    setState(() => busy = true);
    try {
      final chosen = picked.isEmpty || !forAI
          ? List<CanvasNode>.of(list)
          : [for (final index in picked.toList()..sort()) list[index]];
      var bounds = chosen
          .map((node) => node.bounds)
          .reduce((a, b) => a.expandToInclude(b))
          .inflate(16);
      final area = region;
      final selectedImage = chosen.length == 1 && chosen.single.type == 'image'
          ? chosen.single
          : null;
      if (area != null) bounds = bounds.expandToInclude(area);
      final scale = math.min(3.0, 1536 / math.max(bounds.width, bounds.height));
      final recorder = ui.PictureRecorder();
      final canvas = Canvas(recorder)
        ..scale(scale)
        ..translate(-bounds.left, -bounds.top);
      canvas.drawRect(bounds, Paint()..color = const Color(0xfff7f8fd));
      CanvasPainter(chosen, images, grid: false).paintNodes(canvas);
      final picture = recorder.endRecording();
      Uint8List bytes;
      try {
        final image = await picture.toImage(
          (bounds.width * scale).ceil(),
          (bounds.height * scale).ceil(),
        );
        try {
          bytes = (await image.toByteData(format: ui.ImageByteFormat.png))!
              .buffer
              .asUint8List();
        } finally {
          image.dispose();
        }
      } finally {
        picture.dispose();
      }
      if (!forAI) {
        await saveArtwork(
          widget.store,
          bytes,
          prompt: '',
          model: '',
          kind: 'gen 画布',
        );
        if (mounted) toast(context, '画布已存入作品');
        return;
      }
      final temp = await safeTemporaryDirectory();
      final file = await File(
        '${temp.path}/gen-canvas-${DateTime.now().microsecondsSinceEpoch}.png',
      ).writeAsBytes(bytes);
      Uint8List? mask;
      if (selectedImage != null && area != null) {
        final overlap = selectedImage.bounds.intersect(area);
        if (!overlap.isEmpty) {
          final source = images[selectedImage.content]!;
          final shape = await renderEdited(
            selectedImage.content,
            Adjustments(),
            maxEdge: 1536,
          );
          final width = shape['width'] as int? ?? source.width;
          final height = shape['height'] as int? ?? source.height;
          final editSource = await File(
            '${temp.path}/gen-edit-${DateTime.now().microsecondsSinceEpoch}.png',
          ).writeAsBytes(shape['bytes'] as Uint8List);
          final normalized = Rect.fromLTRB(
            (overlap.left - selectedImage.bounds.left) /
                selectedImage.bounds.width,
            (overlap.top - selectedImage.bounds.top) /
                selectedImage.bounds.height,
            (overlap.right - selectedImage.bounds.left) /
                selectedImage.bounds.width,
            (overlap.bottom - selectedImage.bounds.top) /
                selectedImage.bounds.height,
          );
          mask = await canvasRegionMask(width, height, normalized);
          if (mounted)
            Navigator.pop(
              context,
              CanvasInput(
                composition: file.path,
                references: [editSource.path],
                mask: mask,
              ),
            );
          return;
        }
      }
      final refs = chosen
          .where(
            (node) => node.type == 'image' && images.containsKey(node.content),
          )
          .map((node) => node.content)
          .toSet()
          .take(7)
          .toList();
      if (mounted)
        Navigator.pop(
          context,
          CanvasInput(composition: file.path, references: refs),
        );
    } catch (_) {
      if (mounted) toast(context, '画布导出失败，请检查图片与可用空间');
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  @override
  void dispose() {
    transform.dispose();
    for (final image in images.values) {
      image.dispose();
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    body: StudioBackground(
      child: SafeArea(
        child: Column(
          children: [
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 12),
              child: Row(
                children: [
                  GlassIcon(
                    Icons.arrow_back_rounded,
                    tooltip: '返回工作台',
                    onTap: busy ? null : () => Navigator.pop(context),
                  ),
                  const SizedBox(width: 12),
                  const Expanded(
                    child: Text(
                      '自由画布',
                      style: TextStyle(
                        fontWeight: FontWeight.w700,
                        fontSize: 21,
                      ),
                    ),
                  ),
                  GlassIcon(
                    Icons.undo_rounded,
                    tooltip: '撤销画布操作',
                    onTap: busy || snapshots.isEmpty ? null : () => undo(false),
                  ),
                  GlassIcon(
                    Icons.redo_rounded,
                    tooltip: '重做画布操作',
                    onTap: busy || redo.isEmpty ? null : () => undo(true),
                  ),
                ],
              ),
            ),
            Expanded(
              child: ClipRect(
                child: LayoutBuilder(
                  builder: (context, bounds) {
                    if (!initialized) {
                      transform.value = Matrix4.translationValues(
                        -origin.dx + 18,
                        -origin.dy + 25,
                        0,
                      );
                      initialized = true;
                    }
                    return RepaintBoundary(
                      child: InteractiveViewer(
                        constrained: false,
                        minScale: .18,
                        maxScale: 5,
                        panEnabled: tool == CanvasTool.move && !busy,
                        scaleEnabled: tool == CanvasTool.move && !busy,
                        transformationController: transform,
                        child: GestureDetector(
                          behavior: HitTestBehavior.opaque,
                          onTapUp: busy
                              ? null
                              : (details) {
                                  if (tool == CanvasTool.text) {
                                    unawaited(putText(details.localPosition));
                                  } else if (tool == CanvasTool.move) {
                                    selectAt(details.localPosition);
                                  }
                                },
                          onLongPressStart: tool == CanvasTool.move && !busy
                              ? (details) => startDrag(details.localPosition)
                              : null,
                          onLongPressMoveUpdate:
                              tool == CanvasTool.move && !busy
                              ? (details) => drag(details.localPosition)
                              : null,
                          onLongPressEnd: tool == CanvasTool.move && !busy
                              ? (_) => endDrag()
                              : null,
                          onPanStart: busy || tool == CanvasTool.move
                              ? null
                              : (details) => startDrag(details.localPosition),
                          onPanUpdate: busy || tool == CanvasTool.move
                              ? null
                              : (details) => drag(details.localPosition),
                          onPanEnd: busy || tool == CanvasTool.move
                              ? null
                              : (_) => endDrag(),
                          onPanCancel: busy || tool == CanvasTool.move
                              ? null
                              : endDrag,
                          child: CustomPaint(
                            size: boardSize,
                            painter: CanvasPainter(
                              [...list, if (drawing != null) drawing!],
                              images,
                              grid: true,
                              selected: Set.of(picked),
                              region: region,
                              dark: isDark(context),
                            ),
                          ),
                        ),
                      ),
                    );
                  },
                ),
              ),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(12, 8, 12, 12),
              child: Glass(
                blur: false,
                padding: const EdgeInsets.fromLTRB(8, 8, 8, 8),
                child: Column(
                  children: [
                    SingleChildScrollView(
                      scrollDirection: Axis.horizontal,
                      child: Row(
                        children: [
                          for (final (index, item) in CanvasTool.values.indexed)
                            Padding(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 2,
                              ),
                              child: GlassButton(
                                const [
                                  '移动',
                                  '框',
                                  '连线',
                                  '画笔',
                                  '文字',
                                  '选区',
                                ][index],
                                icon: const [
                                  Icons.pan_tool_alt_outlined,
                                  Icons.crop_square,
                                  Icons.arrow_outward_rounded,
                                  Icons.brush_outlined,
                                  Icons.text_fields,
                                  Icons.select_all,
                                ][index],
                                primary: tool == item,
                                small: true,
                                onTap: busy
                                    ? null
                                    : () => setState(() => tool = item),
                              ),
                            ),
                        ],
                      ),
                    ),
                    const SizedBox(height: 6),
                    SingleChildScrollView(
                      scrollDirection: Axis.horizontal,
                      child: Row(
                        children: [
                          GlassIcon(
                            Icons.add_photo_alternate_outlined,
                            tooltip: '添加相册图到画布',
                            onTap: busy ? null : () => importImage(false),
                          ),
                          GlassIcon(
                            Icons.collections_outlined,
                            tooltip: '从作品添加到画布',
                            onTap: busy ? null : () => importImage(true),
                          ),
                          GlassIcon(
                            multiSelect
                                ? Icons.library_add_check
                                : Icons.library_add_check_outlined,
                            tooltip: '多选画布图层',
                            onTap: busy
                                ? null
                                : () => setState(
                                    () => multiSelect = !multiSelect,
                                  ),
                          ),
                          GlassIcon(
                            Icons.delete_outline,
                            tooltip: '删除图层或选区',
                            onTap: busy || (picked.isEmpty && region == null)
                                ? null
                                : () {
                                    final indices = picked.toList()
                                      ..sort((a, b) => b.compareTo(a));
                                    change(() {
                                      for (final i in indices) {
                                        list.removeAt(i);
                                      }
                                      picked.clear();
                                      region = null;
                                    });
                                  },
                          ),
                          if (picked.isNotEmpty) ...[
                            GlassIcon(
                              Icons.zoom_out_rounded,
                              tooltip: '缩小选中图层',
                              onTap: busy ? null : () => scaleSelected(.83),
                            ),
                            GlassIcon(
                              Icons.zoom_in_rounded,
                              tooltip: '放大选中图层',
                              onTap: busy ? null : () => scaleSelected(1.2),
                            ),
                            GlassIcon(
                              Icons.flip_to_front,
                              tooltip: '置顶选中图层',
                              onTap: busy ? null : front,
                            ),
                          ],
                          for (final swatch in colors)
                            GestureDetector(
                              onTap: busy
                                  ? null
                                  : () => setState(() => color = swatch),
                              child: Container(
                                width: 21,
                                height: 21,
                                margin: const EdgeInsets.all(5),
                                decoration: BoxDecoration(
                                  shape: BoxShape.circle,
                                  color: Color(swatch),
                                  border: color == swatch
                                      ? Border.all(
                                          color: Colors.white,
                                          width: 2,
                                        )
                                      : null,
                                ),
                              ),
                            ),
                        ],
                      ),
                    ),
                    const SizedBox(height: 6),
                    Row(
                      children: [
                        Expanded(
                          child: GlassButton(
                            '存入作品',
                            small: true,
                            onTap: busy || list.isEmpty
                                ? null
                                : () => export(forAI: false),
                          ),
                        ),
                        const SizedBox(width: 6),
                        Expanded(
                          child: GlassButton(
                            region == null ? '用于生成' : '使用选区',
                            small: true,
                            primary: true,
                            onTap: busy || list.isEmpty
                                ? null
                                : () => export(forAI: true),
                          ),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
            ),
          ],
        ),
      ),
    ),
  );
}

Future<Uint8List> canvasRegionMask(
  int width,
  int height,
  Rect normalized,
) async {
  final recorder = ui.PictureRecorder();
  final canvas = Canvas(recorder)..drawColor(Colors.white, BlendMode.src);
  canvas.drawRect(
    Rect.fromLTRB(
      normalized.left * width,
      normalized.top * height,
      normalized.right * width,
      normalized.bottom * height,
    ),
    Paint()..blendMode = BlendMode.clear,
  );
  final picture = recorder.endRecording();
  try {
    final image = await picture.toImage(width, height);
    try {
      return (await image.toByteData(format: ui.ImageByteFormat.png))!.buffer
          .asUint8List();
    } finally {
      image.dispose();
    }
  } finally {
    picture.dispose();
  }
}

class CanvasPainter extends CustomPainter {
  CanvasPainter(
    this.nodes,
    this.images, {
    required this.grid,
    this.selected = const {},
    this.region,
    this.dark = false,
  });
  final List<CanvasNode> nodes;
  final Map<String, ui.Image> images;
  final bool grid, dark;
  final Set<int> selected;
  final Rect? region;

  @override
  void paint(Canvas canvas, Size size) {
    if (grid) {
      final rect = canvas.getLocalClipBounds().intersect(Offset.zero & size);
      final paint = Paint()
        ..color = Color(dark ? 0xff626e85 : 0xffcbd3e6)
        ..strokeWidth = 1;
      final spacing = rect.width > 2000 ? 56 : 24;
      final dots = <Offset>[];
      for (
        var y = (rect.top / spacing).floor() * spacing;
        y <= rect.bottom;
        y += spacing
      ) {
        for (
          var x = (rect.left / spacing).floor() * spacing;
          x <= rect.right;
          x += spacing
        ) {
          dots.add(Offset(x.toDouble(), y.toDouble()));
        }
      }
      canvas.drawPoints(ui.PointMode.points, dots, paint);
    }
    paintNodes(canvas);
    if (region case final rect?) {
      canvas.drawRect(rect, Paint()..color = const Color(0x333d81f2));
      canvas.drawRect(
        rect,
        Paint()
          ..color = const Color(0xff3d81f2)
          ..style = PaintingStyle.stroke
          ..strokeWidth = 2,
      );
    }
    for (final i in selected.where((i) => i < nodes.length)) {
      canvas.drawRRect(
        RRect.fromRectAndRadius(
          nodes[i].bounds.inflate(5),
          const Radius.circular(8),
        ),
        Paint()
          ..color = const Color(0xff4b91f8)
          ..style = PaintingStyle.stroke
          ..strokeWidth = 2,
      );
    }
  }

  void paintNodes(Canvas canvas) {
    for (final node in nodes) {
      final paint = Paint()
        ..color = Color(node.color)
        ..strokeWidth = 3
        ..strokeCap = StrokeCap.round
        ..strokeJoin = StrokeJoin.round
        ..style = PaintingStyle.stroke;
      switch (node.type) {
        case 'image':
          final image = images[node.content];
          if (image != null)
            canvas.drawImageRect(
              image,
              Rect.fromLTWH(
                0,
                0,
                image.width.toDouble(),
                image.height.toDouble(),
              ),
              node.bounds,
              Paint()..filterQuality = FilterQuality.medium,
            );
        case 'frame':
          canvas.drawRRect(
            RRect.fromRectAndRadius(node.bounds, const Radius.circular(8)),
            paint,
          );
        case 'arrow':
          if (node.points.length < 2) break;
          final start = node.points.first, end = node.points.last;
          final angle = (end - start).direction;
          canvas.drawLine(start, end, paint);
          for (final turn in [-.5, .5]) {
            canvas.drawLine(
              end,
              end - Offset.fromDirection(angle + turn, 14),
              paint,
            );
          }
        case 'pen':
          canvas.drawPoints(ui.PointMode.polygon, node.points, paint);
        case 'text':
          final text = TextPainter(
            text: TextSpan(
              text: node.content,
              style: TextStyle(color: Color(node.color), fontSize: 22),
            ),
            textDirection: TextDirection.ltr,
            maxLines: 3,
          )..layout(maxWidth: node.bounds.width);
          text.paint(canvas, node.bounds.topLeft);
          text.dispose();
        case 'region':
          canvas.drawRect(node.bounds, paint);
      }
    }
  }

  @override
  bool shouldRepaint(CanvasPainter oldDelegate) => true;
}

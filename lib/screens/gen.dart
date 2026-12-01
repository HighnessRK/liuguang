import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:image_picker/image_picker.dart';

import '../core/api.dart';
import '../core/gif_availability.dart';
import '../core/imaging.dart' show saveArtwork;
import '../core/models.dart';
import '../core/store.dart';
import '../ui/glass.dart';
import 'create.dart' show GenerationSettings;
import 'library.dart' show pickArtworkPaths;

const _ideas = [
  ('电影剧照', '35mm 电影镜头，丰富的明暗层次，保留真实纹理，低饱和电影调色。'),
  ('杂志封面', '留出刊头空间，明确视觉中心，克制配色，编辑摄影与印刷纸张质感。'),
  ('角色三视图', '同一角色的正面、侧面、背面并排，保持比例、服饰和配色一致。'),
  ('微缩模型', '桌面微缩场景，手工材质，柔和侧光，浅景深，细腻的边缘。'),
  ('产品陈列', '干净影棚，高光沿产品轮廓，桌面接触阴影自然，避免文字和水印。'),
  ('连环分镜', '故事分镜，保持角色设定一致，安排全景、中景和特写。'),
  ('软陶插画', '手作软陶质感，圆润造型和细腻按压痕迹，柔和布光。'),
  ('城市夜景', '真实夜景，灯牌光色克制，保留暗部层次和霓虹边缘。'),
  ('精致毛绒', '可辨纤维、柔顺绒向和细致缝线，暖色柔光。'),
  ('柔雾玻璃', '半透玻璃、轻微边缘高光和柔和折射，控制背景杂乱。'),
  ('循环动图', '固定机位，设计小幅动作的起止关键姿态，平滑循环并保持角色一致。'),
  ('留白海报', '构图采用对角线，引导视线，预留排版区，背景延伸到画面边缘。'),
];

class GenScreen extends StatefulWidget {
  const GenScreen({
    super.key,
    required this.store,
    required this.api,
    required this.onSettings,
    required this.onArtwork,
  });
  final AppStore store;
  final StudioApi api;
  final VoidCallback onSettings;
  final ValueChanged<Artwork> onArtwork;

  @override
  State<GenScreen> createState() => _GenScreenState();
}

class _GenScreenState extends State<GenScreen> {
  final prompt = TextEditingController();
  final scroll = ScrollController();
  final strokes = <List<Offset>>[];
  final references = <String>[];
  final candidates =
      <({String path, String prompt, String model, GenerationOptions spec})>[];
  final requestLog = <String>[];
  final selectedConnections = <String>{};
  final selectedIdeas = <String>{};
  final watch = Stopwatch();
  late final spec = GenerationOptions.fromJson(widget.store.defaults.toJson())
    ..count = 1;
  CancelToken? token;
  Timer? ticker;
  String stage = '';
  int mode = 0, batchSize = 4, session = 0;
  bool busy = false, saving = false;
  ({int width, int height})? drawingSize;
  double? progress;

  @override
  void initState() {
    super.initState();
    prompt.text = widget.store.prefs.getString('gen_prompt') ?? '';
    try {
      final saved = jsonDecode(
        widget.store.prefs.getString('gen_spec') ?? '{}',
      );
      if (saved is Map && saved.isNotEmpty) {
        final prior = GenerationOptions.fromJson(
          Map<String, dynamic>.from(saved),
        );
        spec.width = prior.width;
        spec.height = prior.height;
        spec.quality = prior.quality;
        spec.format = prior.format;
        spec.moderation = prior.moderation;
        spec.compression = prior.compression;
        spec.count = prior.count.clamp(1, 4);
        spec.advanced = Map.of(prior.advanced);
      }
    } catch (_) {
      /* Use app creation defaults. */
    }
    selectedIdeas.addAll(widget.store.prefs.getStringList('gen_ideas') ?? []);
    batchSize = (widget.store.prefs.getInt('gen_batch') ?? 4).clamp(2, 12);
  }

  @override
  void dispose() {
    token?.cancel();
    ticker?.cancel();
    prompt.dispose();
    scroll.dispose();
    super.dispose();
  }

  Future<void> addReference() async {
    final remaining = 8 - references.length;
    if (remaining <= 0) return;
    final source = await glassSheet<String>(
      context,
      Builder(
        builder: (context) => Column(
          children: [
            GlassButton(
              '从相册选择',
              icon: Icons.photo_library_outlined,
              onTap: () => Navigator.pop(context, 'album'),
            ),
            const SizedBox(height: 8),
            GlassButton(
              '从作品选择',
              icon: Icons.collections_outlined,
              onTap: () => Navigator.pop(context, 'works'),
            ),
          ],
        ),
      ),
    );
    if (!mounted || source == null) return;
    try {
      final paths = source == 'album'
          ? (await ImagePicker().pickMultiImage(limit: remaining))
                .map((f) => f.path)
                .toList()
          : await pickArtworkPaths(context, widget.store, limit: remaining);
      if (!mounted || paths.isEmpty) return;
      final first = references.isEmpty;
      final size = first ? await referenceDimensions(paths.first) : drawingSize;
      if (!mounted) return;
      setState(() {
        references.addAll(paths.take(8 - references.length));
        if (first) {
          strokes.clear();
          drawingSize = size;
        }
      });
    } catch (_) {
      if (mounted) toast(context, '无法读取参考图，请重新选择');
    }
  }

  Future<void> removeReference(String path) async {
    final removedFirst = references.isNotEmpty && references.first == path;
    setState(() {
      references.remove(path);
      if (removedFirst) {
        strokes.clear();
        drawingSize = null;
      }
    });
    if (!removedFirst || references.isEmpty) return;
    final next = references.first;
    try {
      final size = await referenceDimensions(next);
      if (mounted && references.isNotEmpty && references.first == next) {
        setState(() => drawingSize = size);
      }
    } catch (_) {
      if (mounted) toast(context, '无法读取参考图，请重新选择');
    }
  }

  Future<void> reuseCandidate(String path, String candidatePrompt) async {
    try {
      final size = await referenceDimensions(path);
      if (!mounted || busy) return;
      setState(() {
        references.remove(path);
        if (references.length >= 8) references.removeLast();
        references.insert(0, path);
        strokes.clear();
        drawingSize = size;
        prompt.text = candidatePrompt;
        mode = 0;
      });
      unawaited(widget.store.prefs.setString('gen_prompt', prompt.text));
      if (scroll.hasClients) {
        unawaited(
          scroll.animateTo(
            0,
            duration: const Duration(milliseconds: 180),
            curve: studioEaseOut,
          ),
        );
      }
    } catch (_) {
      if (mounted) toast(context, '无法读取候选图，请重新生成');
    }
  }

  Future<void> ideas() async {
    var favorites = false;
    final search = TextEditingController();
    try {
      final chosen = await glassSheet<String>(
        context,
        StatefulBuilder(
          builder: (context, update) => Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              const SectionLabel('提示词灵感'),
              GlassField(
                controller: search,
                hint: '查找风格、题材或光线',
                onChanged: (_) => update(() {}),
              ),
              const SizedBox(height: 8),
              GlassSegments(
                labels: const ['全部灵感', '收藏'],
                selected: favorites ? 1 : 0,
                onChanged: (i) => update(() => favorites = i == 1),
              ),
              for (final (title, text) in _ideas)
                if ((!favorites || selectedIdeas.contains(title)) &&
                    '$title$text'.contains(search.text.trim()))
                  ListTile(
                    title: Text(title),
                    subtitle: Text(text),
                    onTap: () => Navigator.pop(context, text),
                    trailing: IconButton(
                      tooltip: '收藏$title',
                      icon: Icon(
                        selectedIdeas.contains(title)
                            ? Icons.bookmark_rounded
                            : Icons.bookmark_outline_rounded,
                      ),
                      onPressed: () {
                        update(() {
                          if (!selectedIdeas.add(title))
                            selectedIdeas.remove(title);
                        });
                        widget.store.prefs.setStringList(
                          'gen_ideas',
                          selectedIdeas.toList(),
                        );
                      },
                    ),
                  ),
            ],
          ),
        ),
      );
      if (chosen == null || !mounted) return;
      prompt.text = [
        prompt.text.trim(),
        chosen,
      ].where((s) => s.isNotEmpty).join('\n');
      widget.store.prefs.setString('gen_prompt', prompt.text);
    } finally {
      Future<void>.delayed(const Duration(milliseconds: 250), search.dispose);
    }
  }

  List<SavedEndpoint> get connections {
    final store = widget.store;
    return [
      SavedEndpoint(
        'current',
        '当前 · ${store.imageApi.model}',
        store.imageApi.snapshot(),
      ),
      for (final entry in store.endpoints[EndpointRole.image]!)
        if (entry.id != store.activeEndpoints[EndpointRole.image] &&
            entry.config.ready)
          entry,
    ];
  }

  List<EndpointConfig> compareEndpoints() => [
    for (final entry in connections)
      if (selectedConnections.contains(entry.id) && entry.config.ready)
        entry.config.snapshot(),
    for (final model in widget.store.imageApi.models)
      if (model != widget.store.imageApi.model &&
          selectedConnections.contains('model:$model'))
        widget.store.imageApi.snapshot()..model = model,
  ];

  Future<List<String>> plan(String input, CancelToken cancel) async {
    final response = await widget.api.chat([
      ChatMessage(
        'user',
        '把下面的创作需求拆成 $batchSize 个彼此不同、风格统一的画面。每个画面独立完整。只返回 JSON 字符串数组。\n$input',
      ),
    ], cancelToken: cancel);
    final start = response.indexOf('['), end = response.lastIndexOf(']');
    if (start < 0 || end <= start) throw StudioException('没有收到可用的分镜，请重试');
    final scenes = jsonDecode(response.substring(start, end + 1));
    if (scenes is! List) throw StudioException('没有收到可用的分镜，请重试');
    final result = scenes
        .whereType<String>()
        .map((s) => s.trim())
        .where((s) => s.isNotEmpty)
        .toSet()
        .take(batchSize)
        .toList();
    if (result.isEmpty) throw StudioException('没有收到可用的分镜，请重试');
    return result;
  }

  Future<String> renderSketch() async {
    final bytes = await sketchBytes(1024, 640, mask: false);
    final cache = await safeTemporaryDirectory();
    return (await File(
      '${cache.path}/sketch-${DateTime.now().microsecondsSinceEpoch}.png',
    ).writeAsBytes(bytes)).path;
  }

  Future<Uint8List> sketchBytes(
    int width,
    int height, {
    required bool mask,
  }) async {
    final recorder = ui.PictureRecorder();
    final canvas = Canvas(recorder);
    final size = Size(width.toDouble(), height.toDouble());
    canvas.drawColor(Colors.white, BlendMode.src);
    _SketchPainter(strokes, Colors.black, cutout: mask).paint(canvas, size);
    final picture = recorder.endRecording();
    final image = await picture.toImage(width, height);
    picture.dispose();
    try {
      final bytes = await image.toByteData(format: ui.ImageByteFormat.png);
      return bytes!.buffer.asUint8List();
    } finally {
      image.dispose();
    }
  }

  Future<({int width, int height})> referenceDimensions(String path) async {
    final buffer = await ui.ImmutableBuffer.fromFilePath(path);
    try {
      final image = await ui.ImageDescriptor.encoded(buffer);
      try {
        return (width: image.width, height: image.height);
      } finally {
        image.dispose();
      }
    } finally {
      buffer.dispose();
    }
  }

  void report(String label) {
    if (!mounted || label == stage) return;
    setState(() {
      stage = label;
      progress = stageProgress(label);
      requestLog.insert(0, '${watch.elapsed.inSeconds} 秒  ·  $label');
      if (requestLog.length > 10) requestLog.removeLast();
    });
  }

  Future<void> generate() async {
    if (busy) return;
    final instruction = prompt.text.trim();
    if (instruction.isEmpty) {
      toast(context, '请填写创作提示词');
      return;
    }
    if (spec.format == 'gif' && !widget.store.gifEnabled) {
      toast(context, gifUnavailableMessage);
      return;
    }
    final currentMode = mode;
    final endpoints = currentMode == 3
        ? compareEndpoints()
        : [widget.store.imageApi.snapshot()];
    if (currentMode == 3 && endpoints.length < 2) {
      toast(context, '请选择至少两个可用模型');
      return;
    }
    if (endpoints.any((c) => !c.ready) ||
        (currentMode == 1 && !widget.store.chatApi.ready)) {
      widget.onSettings();
      return;
    }
    FocusManager.instance.primaryFocus?.unfocus();
    final cancel = token = CancelToken();
    watch
      ..reset()
      ..start();
    setState(() {
      busy = true;
      requestLog.clear();
      progress = null;
      stage = '';
    });
    ticker = Timer.periodic(const Duration(seconds: 1), (_) {
      if (mounted) setState(() {});
    });
    String? sketch;
    int produced = 0;
    final errors = <String>[];
    try {
      await beginProcessing();
      report(currentMode == 1 ? '对话模型正在规划画面' : '正在准备工作台任务');
      final prompts = currentMode == 1
          ? await plan(instruction, cancel)
          : [instruction];
      Uint8List? mask;
      if (currentMode == 2 && strokes.isNotEmpty) {
        final size = drawingSize;
        if (references.isEmpty || size == null) {
          sketch = await renderSketch();
        } else {
          const maxPixels = 33554432;
          if (size.width * size.height > maxPixels) {
            throw StudioException('底图超过 3200 万像素，请先在修图页缩小');
          }
          mask = await sketchBytes(size.width, size.height, mask: true);
        }
      }
      final output = GenerationOptions.fromJson(spec.toJson())
        ..count = currentMode == 0 ? spec.count : 1;
      final total = endpoints.length * prompts.length;
      final files = [...references, if (sketch != null) sketch];
      final dir = await safeTemporaryDirectory();
      for (final provider in endpoints) {
        for (final (index, text) in prompts.indexed) {
          if (cancel.isCancelled) throw cancel.cancelError!;
          final label = total == 1
              ? provider.model
              : '${provider.model} · ${index + 1}/${prompts.length}';
          try {
            await widget.api.generateAt(
              endpointOverride: provider,
              prompt: mask != null
                  ? '$text\n仅修改蒙版透明的区域，保留底图其余内容。'
                  : sketch == null
                  ? text
                  : '$text\n以参考图末尾的草图作为构图和局部位置指引，去除手绘标记。保持底图的主体与未指定区域。',
              options: output,
              inputs: files,
              mask: mask,
              cancelToken: cancel,
              operation:
                  'gen ${const ['工作台', '对话批量', '草图画布', '模型对比'][currentMode]}',
              onStage: (phase) => report('$label · $phase'),
              onResult: (reply) async {
                for (final bytes in reply.images) {
                  if (output.format == 'gif' &&
                      imageExtension(bytes) != 'gif') {
                    throw ResultValidationException('模型未返回原生 GIF 动图');
                  }
                  final file = File(
                    '${dir.path}/gen-${DateTime.now().microsecondsSinceEpoch}-${session++}.${imageExtension(bytes)}',
                  );
                  await file.writeAsBytes(bytes);
                  produced++;
                  if (mounted)
                    setState(
                      () => candidates.insert(0, (
                        path: file.path,
                        prompt: text,
                        model: provider.model,
                        spec: output,
                      )),
                    );
                }
              },
            );
          } catch (error) {
            if (cancel.isCancelled) rethrow;
            errors.add('$label  ${describeError(error)}');
            report(errors.last);
          }
        }
      }
      if (mounted)
        toast(
          context,
          errors.isEmpty
              ? '已生成 $produced 张候选图'
              : '已生成 $produced 张，${errors.length} 项未完成',
        );
    } catch (error) {
      if (mounted) toast(context, describeError(error));
    } finally {
      if (sketch != null)
        await File(sketch).delete().catchError((Object _) => File(sketch!));
      ticker?.cancel();
      watch.stop();
      await endProcessing();
      if (mounted) setState(() => busy = false);
    }
  }

  Future<void> save(int index) async {
    if (saving) return;
    final item = candidates[index];
    setState(() => saving = true);
    try {
      final art = await saveArtwork(
        widget.store,
        await File(item.path).readAsBytes(),
        prompt: item.prompt,
        model: item.model,
        kind: 'gen 工作台',
        parameters: item.spec.toJson(),
      );
      if (mounted) widget.onArtwork(art);
    } catch (error) {
      if (mounted) toast(context, describeError(error));
    } finally {
      if (mounted) setState(() => saving = false);
    }
  }

  @override
  Widget build(BuildContext context) => ListView(
    controller: scroll,
    keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
    padding: EdgeInsets.fromLTRB(22, 4, 22, StudioTabInset.of(context) + 20),
    children: [
      PageHeader(
        title: 'gen',
        action: GlassIcon(
          Icons.lightbulb_outline_rounded,
          tooltip: '提示词灵感',
          onTap: busy ? null : ideas,
        ),
      ),
      GlassSegments(
        labels: const ['工作台', '对话批量', '画布', '模型对比'],
        selected: mode,
        onChanged: (v) {
          if (!busy) setState(() => mode = v);
        },
      ),
      const SizedBox(height: 16),
      GlassField(
        controller: prompt,
        minLines: 3,
        maxLines: 7,
        readOnly: busy,
        hint: mode == 1 ? '例如：为开业活动设计一组风格统一的配图' : '描述画面或要修改的内容',
        onChanged: (value) => widget.store.prefs.setString('gen_prompt', value),
      ),
      if (mode == 1) ...[
        const SizedBox(height: 16),
        GlassSlider(
          label: '分镜数量',
          value: batchSize.toDouble(),
          min: 2,
          max: 12,
          valueLabel: '$batchSize 张',
          onChanged: (value) {
            if (busy) return;
            setState(() => batchSize = value.round());
            widget.store.prefs.setInt('gen_batch', batchSize);
          },
        ),
      ],
      if (mode == 2) ...[
        SectionLabel(
          '草图',
          action: GlassIcon(
            Icons.undo_rounded,
            tooltip: '撤销一笔',
            onTap: busy || strokes.isEmpty
                ? null
                : () => setState(() => strokes.removeLast()),
          ),
        ),
        LayoutBuilder(
          builder: (context, bounds) {
            final size = drawingSize;
            final height = size == null
                ? 190.0
                : (bounds.maxWidth * size.height / size.width).clamp(
                    100.0,
                    280.0,
                  );
            final width = size == null
                ? bounds.maxWidth
                : (height * size.width / size.height).clamp(
                    1.0,
                    bounds.maxWidth,
                  );
            Offset point(DragUpdateDetails details) => Offset(
              (details.localPosition.dx / width).clamp(0, 1),
              (details.localPosition.dy / height).clamp(0, 1),
            );
            return Glass(
              radius: 20,
              padding: EdgeInsets.zero,
              child: GestureDetector(
                behavior: HitTestBehavior.opaque,
                onPanStart: busy
                    ? null
                    : (details) => setState(
                        () => strokes.add([
                          Offset(
                            details.localPosition.dx / width,
                            details.localPosition.dy / height,
                          ),
                        ]),
                      ),
                onPanUpdate: busy
                    ? null
                    : (details) =>
                          setState(() => strokes.last.add(point(details))),
                child: SizedBox(
                  width: double.infinity,
                  height: height,
                  child: CustomPaint(
                    painter: _SketchPainter(strokes, ink(context)),
                  ),
                ),
              ),
            );
          },
        ),
      ],
      if (mode == 3) ...[
        const SectionLabel('选择要对比的模型'),
        for (final entry in connections)
          _choice(entry.id, entry.label, entry.config.ready),
        for (final name in widget.store.imageApi.models.where(
          (name) => name != widget.store.imageApi.model,
        ))
          _choice('model:$name', name, widget.store.imageApi.ready),
      ],
      SectionLabel(
        '参考图',
        caption: '${references.length}/8',
        action: GlassIcon(
          Icons.add_rounded,
          tooltip: '添加参考图',
          onTap: busy || references.length >= 8 ? null : addReference,
        ),
      ),
      if (references.isNotEmpty)
        SizedBox(
          height: 74,
          child: ListView.separated(
            scrollDirection: Axis.horizontal,
            itemCount: references.length,
            separatorBuilder: (_, _) => const SizedBox(width: 8),
            itemBuilder: (context, index) {
              final image = FileImage(File(references[index]));
              return Stack(
                children: [
                  ClipRRect(
                    borderRadius: BorderRadius.circular(12),
                    child: ZoomableImage(
                      image: image,
                      child: Image(
                        image: ResizeImage(image, width: 160),
                        width: 72,
                        height: 72,
                        fit: BoxFit.cover,
                      ),
                    ),
                  ),
                  Positioned(
                    right: 0,
                    child: IconButton(
                      tooltip: '移除参考图',
                      onPressed: busy
                          ? null
                          : () => removeReference(image.file.path),
                      color: Colors.white,
                      icon: const Icon(
                        Icons.cancel_rounded,
                        shadows: [Shadow(blurRadius: 6, color: Colors.black)],
                      ),
                    ),
                  ),
                ],
              );
            },
          ),
        ),
      const SizedBox(height: 14),
      GlassButton(
        '${spec.resolution} · ${spec.aspectLabel} · ${spec.format.toUpperCase()}${mode == 0 ? ' · ${spec.count} 张' : ''}',
        icon: Icons.tune_rounded,
        onTap: busy
            ? null
            : () async {
                await glassSheet<GenerationOptions>(
                  context,
                  GenerationSettings(
                    initial: spec,
                    maxCount: mode == 0 ? 4 : 1,
                    onChanged: (options) {
                      unawaited(
                        widget.store.prefs.setString(
                          'gen_spec',
                          jsonEncode(options.toJson()),
                        ),
                      );
                    },
                  ),
                );
                if (mounted) setState(() {});
              },
      ),
      const SizedBox(height: 12),
      if (busy)
        TaskStatusCard(
          title: 'gen 正在创作',
          stage: stage,
          seconds: watch.elapsed.inSeconds,
          progress: progress,
          onCancel: () => token?.cancel(),
        )
      else
        GlassButton(
          '开始生成',
          primary: true,
          icon: Icons.auto_awesome_rounded,
          onTap: generate,
          unavailable:
              spec.format == 'gif' && !StudioScope.of(context).gifEnabled,
        ),
      if (requestLog.isNotEmpty) ...[
        const SectionLabel('处理进度'),
        Glass(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              for (final entry in requestLog.take(busy ? 4 : 5))
                Padding(
                  padding: const EdgeInsets.only(bottom: 6),
                  child: Text(
                    entry,
                    style: TextStyle(fontSize: 12, color: muted(context)),
                  ),
                ),
            ],
          ),
        ),
      ],
      if (candidates.isNotEmpty) ...[
        if (mode == 3 && candidates.length >= 2) ...[
          const SectionLabel('并排比较'),
          SizedBox(
            height: 164,
            child: ListView.separated(
              scrollDirection: Axis.horizontal,
              itemCount: candidates.length,
              separatorBuilder: (_, _) => const SizedBox(width: 8),
              itemBuilder: (context, index) {
                final item = candidates[index];
                final art = FileImage(File(item.path));
                return SizedBox(
                  width: 152,
                  child: Column(
                    children: [
                      Expanded(
                        child: ClipRRect(
                          borderRadius: BorderRadius.circular(16),
                          child: ZoomableImage(
                            image: art,
                            child: Image(
                              image: ResizeImage(art, width: 350),
                              fit: BoxFit.contain,
                            ),
                          ),
                        ),
                      ),
                      const SizedBox(height: 6),
                      Text(item.model, overflow: TextOverflow.ellipsis),
                    ],
                  ),
                );
              },
            ),
          ),
        ],
        const SectionLabel('候选图'),
        for (final (index, item) in candidates.indexed)
          Padding(
            padding: const EdgeInsets.only(bottom: 10),
            child: Glass(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  ClipRRect(
                    borderRadius: BorderRadius.circular(14),
                    child: ZoomableImage(
                      image: FileImage(File(item.path)),
                      child: Image.file(
                        File(item.path),
                        height: 200,
                        cacheWidth: 700,
                        fit: BoxFit.contain,
                      ),
                    ),
                  ),
                  const SizedBox(height: 8),
                  Text(
                    item.model,
                    style: TextStyle(color: muted(context), fontSize: 12),
                  ),
                  Text(
                    item.prompt,
                    maxLines: 3,
                    overflow: TextOverflow.ellipsis,
                  ),
                  const SizedBox(height: 8),
                  OverflowBar(
                    spacing: 8,
                    overflowSpacing: 6,
                    children: [
                      GlassButton(
                        '再编辑',
                        small: true,
                        icon: Icons.edit_outlined,
                        onTap: busy
                            ? null
                            : () => reuseCandidate(item.path, item.prompt),
                      ),
                      GlassButton(
                        '存入作品',
                        primary: true,
                        small: true,
                        icon: Icons.bookmark_add_outlined,
                        onTap: saving ? null : () => save(index),
                      ),
                    ],
                  ),
                ],
              ),
            ),
          ),
      ],
    ],
  );

  Widget _choice(String id, String label, bool enabled) => CheckboxListTile(
    title: Text(label),
    value: selectedConnections.contains(id),
    onChanged: busy || !enabled
        ? null
        : (value) {
            setState(() {
              if (value == true) {
                selectedConnections.add(id);
              } else {
                selectedConnections.remove(id);
              }
            });
          },
  );
}

class _SketchPainter extends CustomPainter {
  _SketchPainter(this.strokes, this.color, {this.cutout = false});
  final List<List<Offset>> strokes;
  final Color color;
  final bool cutout;

  @override
  void paint(Canvas canvas, Size size) {
    final p = Paint()
      ..color = color
      ..strokeWidth = size.shortestSide * (cutout ? .065 : .025)
      ..blendMode = cutout ? BlendMode.clear : BlendMode.srcOver
      ..strokeCap = StrokeCap.round;
    for (final line in strokes) {
      Offset scale(Offset o) => Offset(o.dx * size.width, o.dy * size.height);
      if (line.length == 1)
        canvas.drawCircle(scale(line.first), p.strokeWidth / 2, p);
      for (var i = 1; i < line.length; i++) {
        canvas.drawLine(scale(line[i - 1]), scale(line[i]), p);
      }
    }
  }

  @override
  bool shouldRepaint(_SketchPainter oldDelegate) => true;
}

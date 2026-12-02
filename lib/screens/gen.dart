import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter/foundation.dart' show compute;
import 'package:image_picker/image_picker.dart';
import 'package:flutter_svg/flutter_svg.dart';
import 'package:flutter/services.dart';
import 'package:share_plus/share_plus.dart';

import '../core/api.dart';
import '../core/gif_availability.dart';
import '../core/gen_workflow.dart';
import '../core/imaging.dart' show compositeMasked, saveArtwork;
import '../core/models.dart';
import '../core/store.dart';
import '../ui/glass.dart';
import 'create.dart' show GenerationSettings;
import 'gen_canvas.dart';
import 'gen_gif.dart';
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

const _subjects = [
  '城市夜景',
  '旧书店',
  '海边咖啡馆',
  '雨夜车站',
  '高山湖泊',
  '林间小屋',
  '城市通勤',
  '花艺静物',
  '天文台',
  '音乐封面',
  '甜点陈列',
  '雨林步道',
  '旅行手账',
  '复古汽车',
  '未来街区',
  '骑行公路',
  '展览海报',
  '童话市集',
  '插画人物',
  '节日贺卡',
];
const _lighting = ['蓝调时分，强调冷暖对比', '窗边漫反射柔光', '轻雾晨光，通透明暗', '傍晚侧逆光，细节自然'];
final _ideaBank = <(String, String)>[
  ..._ideas,
  for (final subject in _subjects)
    for (final style in _ideas.take(9))
      for (final light in _lighting)
        (
          '$subject · ${style.$1} · ${light.split('，').first}',
          '以$subject为主体。${style.$2} $light。保持画面简洁并突出主体。',
        ),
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
  CanvasInput? canvasInput;
  final workflows = <GenWorkflow>[];
  int selectedWorkflow = 0;
  final references = <String>[];
  final candidates =
      <({String path, String prompt, String model, GenerationOptions spec})>[];
  final requestLog = <String>[];
  final series = <String, String>{};
  String? activeSeries;
  bool loadingHistory = true;
  Future<void> historyQueue = Future.value();
  late final historyFile = File(
    '${widget.store.directory.path}/gen-history.json',
  );
  late final historyDirectory = Directory(
    '${widget.store.directory.path}/gen-output',
  );
  final selectedConnections = <String>{};
  String workbenchConnection = 'current';
  String? workbenchModel;
  final selectedIdeas = <String>{};
  final watch = Stopwatch();
  late final spec = GenerationOptions.fromJson(widget.store.defaults.toJson())
    ..count = 1;
  CancelToken? token;
  Timer? ticker;
  String stage = '';
  int mode = 0, batchSize = 4, session = 0;
  bool busy = false, saving = false;
  double? progress;

  @override
  void initState() {
    super.initState();
    prompt.text = widget.store.prefs.getString('gen_prompt') ?? '';
    workbenchConnection =
        widget.store.prefs.getString('gen_connection') ?? 'current';
    workbenchModel = widget.store.prefs.getString('gen_model');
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
    try {
      final rows = jsonDecode(
        widget.store.prefs.getString('gen_workflows') ?? '[]',
      ) as List;
      workflows.addAll(
        rows.take(12).map((row) => GenWorkflow.fromJson(row as Map)),
      );
      if (workflows.isNotEmpty)
        selectedWorkflow =
            (widget.store.prefs.getInt('gen_workflow_index') ?? 0).clamp(
              0,
              workflows.length - 1,
            );
    } catch (_) {
      /* Ignore malformed saved layouts. */
    }
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) unawaited(loadHistory());
    });
    selectedIdeas.addAll(widget.store.prefs.getStringList('gen_ideas') ?? []);
    batchSize = (widget.store.prefs.getInt('gen_batch') ?? 4).clamp(2, 12);
  }

  Future<void> loadHistory() async {
    try {
      if (!await historyFile.exists()) return;
      final rows = jsonDecode(await historyFile.readAsString()) as List;
      for (final row in rows.take(60).whereType<Map>()) {
        final file = row['file'] as String;
        if (file.contains('/') || file.contains('\\')) continue;
        final path = '${historyDirectory.path}/$file';
        if (!await File(path).exists()) continue;
        if (!mounted) return;
        candidates.add((
          path: path,
          prompt: row['prompt'] as String,
          model: row['model'] as String,
          spec: GenerationOptions.fromJson(
            Map<String, dynamic>.from(row['spec']),
          ),
        ));
        series[path] = row['series'] as String;
      }
    } catch (_) {
      if (mounted) toast(context, '部分 gen 版本记录无法读取');
    } finally {
      if (mounted) setState(() => loadingHistory = false);
    }
  }

  void saveHistory() {
    final content = jsonEncode([
      for (final item in candidates.take(60))
        {
          'file': item.path.split(RegExp(r'[/\\]')).last,
          'prompt': item.prompt,
          'model': item.model,
          'spec': item.spec.toJson(),
          'series': series[item.path],
        },
    ]);
    historyQueue = historyQueue.catchError((Object _) {}).then((_) async {
      final temporary = await File('${historyFile.path}.tmp')
          .writeAsString(content, flush: true);
      await temporary.rename(historyFile.path);
    });
    unawaited(
      historyQueue.catchError((Object _) {
        if (mounted) toast(context, 'gen 版本记录未能保存');
      }),
    );
  }

  Future<String> addCandidate(
    Uint8List bytes,
    String prompt,
    String model,
    GenerationOptions spec,
    String? seriesId,
  ) async {
    final folder = await historyDirectory.create(recursive: true);
    final id = '${DateTime.now().microsecondsSinceEpoch}-${session++}';
    final file = await File('${folder.path}/gen-$id.${imageExtension(bytes)}')
        .writeAsBytes(bytes, flush: true);
    if (!mounted) return file.path;
    setState(() {
      candidates.insert(0, (
        path: file.path,
        prompt: prompt,
        model: model,
        spec: spec,
      ));
      series[file.path] = seriesId ?? id;
    });
    saveHistory();
    return file.path;
  }

  Future<void> showVersions(String path) async {
    final items = candidates
        .where((item) => series[item.path] == series[path])
        .toList();
    await glassSheet<void>(
      context,
      Column(
        children: [
          const SectionLabel('生成版本'),
          for (final (index, item) in items.reversed.indexed)
            ListTile(
              title: Text('版本 ${index + 1} · ${item.model}'),
              subtitle: Text(
                item.prompt,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
              ),
              trailing: IconButton(
                tooltip: '查看版本',
                icon: const Icon(Icons.fullscreen_rounded),
                onPressed: () {
                  if (item.path.endsWith('.svg')) {
                    Navigator.of(context).push(
                      MaterialPageRoute<void>(
                        builder: (_) => Scaffold(
                          body: Center(child: vectorPreview(item.path)),
                        ),
                      ),
                    );
                  } else {
                    showZoomImage(context, FileImage(File(item.path)));
                  }
                },
              ),
              onTap: () {
                if (item.path.endsWith('.svg')) return;
                Navigator.pop(context);
                unawaited(reuseCandidate(item.path, item.prompt));
              },
            ),
        ],
      ),
    );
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
      setState(
        () => references.addAll(
          paths
              .where((p) => !references.contains(p))
              .take(8 - references.length),
        ),
      );
    } catch (_) {
      if (mounted) toast(context, '无法读取参考图，请重新选择');
    }
  }

  Future<void> reuseCandidate(String path, String candidatePrompt) async {
    try {
      if (!await File(path).exists())
        throw const FileSystemException('候选文件不存在');
      if (!mounted || busy) return;
      setState(() {
        references.remove(path);
        if (references.length >= 8) references.removeLast();
        references.insert(0, path);
        prompt.text = candidatePrompt;
        activeSeries = series[path];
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
    var showMore = 18;
    final search = TextEditingController();
    try {
      final chosen = await glassSheet<String>(
        context,
        StatefulBuilder(
          builder: (context, update) {
            final term = search.text.trim().toLowerCase();
            final matching = _ideaBank
                .where(
                  (item) =>
                      (!favorites || selectedIdeas.contains(item.$1)) &&
                      '${item.$1}${item.$2}'.toLowerCase().contains(term),
                )
                .toList();
            return Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                const SectionLabel('提示词灵感'),
                GlassField(
                  controller: search,
                  hint: '查找风格、题材或光线',
                  onChanged: (_) => update(() => showMore = 18),
                ),
                const SizedBox(height: 8),
                GlassSegments(
                  labels: const ['全部灵感', '收藏'],
                  selected: favorites ? 1 : 0,
                  onChanged: (i) => update(() {
                    favorites = i == 1;
                    showMore = 18;
                  }),
                ),
                for (final (title, text) in matching.take(showMore))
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
                if (matching.isEmpty)
                  const Padding(
                    padding: EdgeInsets.all(16),
                    child: Text('没有符合条件的灵感'),
                  ),
                if (showMore < matching.length)
                  GlassButton(
                    '更多灵感 · ${matching.length - showMore}',
                    small: true,
                    onTap: () => update(() => showMore += 18),
                  ),
              ],
            );
          },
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

  SavedEndpoint get currentConnection => connections.firstWhere(
    (entry) => entry.id == workbenchConnection,
    orElse: () => connections.first,
  );

  EndpointConfig get workbenchEndpoint {
    final config = currentConnection.config.snapshot();
    final model = workbenchModel;
    if (model != null && config.models.contains(model)) config.model = model;
    return config;
  }

  Future<void> chooseWorkbenchModel() async {
    final available = [
      for (final entry in connections)
        for (final model in {entry.config.model, ...entry.config.models})
          if (entry.config.ready && model.isNotEmpty)
            (entry: entry, model: model),
    ];
    if (available.isEmpty) {
      widget.onSettings();
      return;
    }
    final chosen = await glassSheet<({SavedEndpoint entry, String model})>(
      context,
      SafeArea(
        top: false,
        child: ListView(
          shrinkWrap: true,
          padding: const EdgeInsets.fromLTRB(22, 8, 22, 20),
          children: [
            const SectionLabel('选择生图模型'),
            for (final option in available)
              ListTile(
                title: Text(option.model),
                subtitle: Text(option.entry.label),
                selected:
                    currentConnection.id == option.entry.id &&
                    workbenchEndpoint.model == option.model,
                onTap: () => Navigator.pop(context, option),
              ),
          ],
        ),
      ),
    );
    if (!mounted || chosen == null) return;
    setState(() {
      workbenchConnection = chosen.entry.id;
      workbenchModel = chosen.model;
    });
    await widget.store.prefs.setString('gen_connection', chosen.entry.id);
    await widget.store.prefs.setString('gen_model', chosen.model);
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

  void saveWorkflows() {
    unawaited(
      widget.store.prefs.setString(
        'gen_workflows',
        jsonEncode(workflows.map((w) => w.toJson()).toList()),
      ),
    );
    unawaited(
      widget.store.prefs.setInt('gen_workflow_index', selectedWorkflow),
    );
  }

  Future<void> editWorkflow([int? selected]) async {
    final prior = selected == null ? null : workflows[selected];
    GenWorkflow? saved;
    await glassSheet<void>(
      context,
      _WorkflowForm(prior: prior, onSave: (value) => saved = value),
    );
    final value = saved;
    if (!mounted || value == null) return;
    setState(() {
      if (selected == null) {
        workflows.add(value);
        selectedWorkflow = workflows.length - 1;
      } else {
        workflows[selected] = value;
      }
    });
    saveWorkflows();
  }

  Future<void> generateWorkflow(String instruction) async {
    if (workflows.isEmpty) {
      await editWorkflow();
      return;
    }
    final workflow = workflows[selectedWorkflow];
    final seriesId = activeSeries;
    final cancel = token = CancelToken();
    final input = List<String>.of(references);
    final output = GenerationOptions.fromJson(spec.toJson());
    FocusManager.instance.primaryFocus?.unfocus();
    watch
      ..reset()
      ..start();
    setState(() {
      busy = true;
      requestLog.clear();
      progress = null;
      stage = '正在准备工作流';
    });
    ticker = Timer.periodic(const Duration(seconds: 1), (_) {
      if (mounted) setState(() {});
    });
    await StudioImageNotification.run('gen 工作流 · ${workflow.name}', () async {
      try {
        await beginProcessing();
        final bytes = await GenWorkflowApi().run(
          workflow,
          instruction,
          output,
          input,
          cancel,
          report,
        );
        report('正在保存工作流结果');
        await addCandidate(bytes, instruction, workflow.name, output, seriesId);
      } catch (error) {
        StudioImageNotification.current?.finish(
          cancel.isCancelled ? '已取消' : '处理失败',
        );
        if (mounted) toast(context, describeError(error));
      } finally {
        ticker?.cancel();
        watch.stop();
        await endProcessing();
        if (mounted) setState(() => busy = false);
      }
    });
  }

  Future<void> editGif(String path, String originalPrompt) async {
    final endpoint = workbenchEndpoint;
    final enabled =
        widget.store.gifEnabled &&
        supportsNativeGif(endpoint.model) &&
        endpoint.protocol == ApiProtocol.gptImage;
    final revision = await Navigator.of(context).push<GifRevision>(
      MaterialPageRoute(
        builder: (_) => GenGifTools(path: path, editEnabled: enabled),
      ),
    );
    if (!mounted || revision == null) return;
    await reuseCandidate(
      path,
      '$originalPrompt\n根据以下逐帧批注重绘动图，保持角色和背景连续一致，不在图中显示批注。\n${revision.prompt}',
    );
    if (!mounted) return;
    setState(() {
      spec.format = 'gif';
      spec.advanced = {
        'frame_count': revision.frames,
        'frame_duration_ms': revision.milliseconds,
      };
    });
  }

  Future<void> openCanvas([List<String> incoming = const []]) async {
    final result = await Navigator.of(context).push<CanvasInput>(
      MaterialPageRoute(
        builder: (_) => GenCanvas(store: widget.store, incoming: incoming),
      ),
    );
    if (!mounted || result == null) return;
    setState(() {
      mode = 2;
      canvasInput = result;
    });
  }

  void report(String label) {
    StudioImageNotification.current?.update(label);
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
    if (mode == 4) {
      await generateWorkflow(instruction);
      return;
    }
    if (spec.format == 'gif' && !widget.store.gifEnabled) {
      toast(context, gifUnavailableMessage);
      return;
    }
    final currentMode = mode;
    if (spec.format == 'svg' && (references.isNotEmpty || currentMode == 2)) {
      toast(context, 'SVG 只支持文生图，请移除参考图或切换工作台');
      return;
    }
    final endpoints = currentMode == 3
        ? compareEndpoints()
        : [workbenchEndpoint];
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
    final canvas = currentMode == 2 ? canvasInput : null;
    int produced = 0;
    final errors = <String>[];
    return StudioImageNotification.run(
      'gen ${const ['工作台', '对话批量', '草图画布', '模型对比'][currentMode]}',
      () async {
        try {
          await beginProcessing();
          report(currentMode == 1 ? '对话模型正在规划画面' : '正在准备工作台任务');
          final prompts = currentMode == 1
              ? await plan(instruction, cancel)
              : [instruction];
          final mask = canvas?.mask;
          final output = GenerationOptions.fromJson(spec.toJson())
            ..count = currentMode == 0 ? spec.count : 1;
          final total = endpoints.length * prompts.length;
          final files = canvas == null
              ? List<String>.of(references)
              : mask != null
              ? canvas.references
              : [
                  ...canvas.references,
                  canvas.composition,
                  ...references.where(
                    (file) => !canvas.references.contains(file),
                  ),
                ].take(9).toList();
          final seriesId = activeSeries;
          Future<void> submit(EndpointConfig provider) async {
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
                      : canvas == null
                      ? text
                      : '$text\n参考提供的画布构图、线条和文字。除非用户要求，将引导线和绘画标记转为实际场景。',
                  options: output,
                  inputs: files,
                  mask: mask,
                  cancelToken: cancel,
                  operation:
                      'gen ${const ['工作台', '对话批量', '草图画布', '模型对比'][currentMode]}',
                  onStage: (phase) => report('$label · $phase'),
                  onResult: (reply) async {
                    for (var bytes in reply.images) {
                      if (mask != null && output.format != 'gif') {
                        bytes = await compute(compositeMasked, {
                          'original': await File(files.first).readAsBytes(),
                          'generated': bytes,
                          'mask': mask,
                        });
                      }
                      if (output.format == 'gif' &&
                          imageExtension(bytes) != 'gif') {
                        throw ResultValidationException('模型未返回原生 GIF 动图');
                      }
                      final path = await addCandidate(
                        bytes,
                        text,
                        provider.model,
                        output,
                        seriesId,
                      );
                      if (canvas != null) {
                        final prefs = widget.store.prefs;
                        final pending =
                            prefs.getStringList('gen_canvas_results') ?? [];
                        await prefs.setStringList(
                          'gen_canvas_results',
                          [
                            ...pending,
                            path,
                          ].reversed.take(24).toList().reversed.toList(),
                        );
                      }
                      produced++;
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

          if (currentMode == 3) {
            for (var index = 0; index < endpoints.length; index += 3) {
              await Future.wait(endpoints.skip(index).take(3).map(submit));
            }
          } else {
            await submit(endpoints.single);
          }
          if (errors.isNotEmpty) {
            StudioImageNotification.current?.finish(
              produced == 0 ? '处理失败' : '已生成 $produced 张，${errors.length} 项未完成',
            );
          }
          if (mounted)
            toast(
              context,
              errors.isEmpty
                  ? '已生成 $produced 张候选图'
                  : '已生成 $produced 张，${errors.length} 项未完成',
            );
        } catch (error) {
          StudioImageNotification.current?.finish(
            cancel.isCancelled ? '已取消' : '处理失败',
          );
          if (mounted) toast(context, describeError(error));
        } finally {
          ticker?.cancel();
          watch.stop();
          await endProcessing();
          if (mounted) setState(() => busy = false);
        }
      },
    );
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
        labels: const ['工作台', '对话批量', '画布', '模型对比', '工作流'],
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
        const SizedBox(height: 16),
        GlassButton(
          '打开自由画布',
          icon: Icons.dashboard_customize_outlined,
          onTap: busy ? null : () => openCanvas(references),
        ),
        if (canvasInput case final input?) ...[
          const SizedBox(height: 10),
          ListTile(
            leading: const Icon(Icons.layers_outlined),
            title: Text(input.mask == null ? '已加入画布构图' : '已加入局部选区'),
            trailing: GlassIcon(
              Icons.close_rounded,
              tooltip: '移除画布输入',
              onTap: busy ? null : () => setState(() => canvasInput = null),
            ),
          ),
        ],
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
      if (mode == 4) ...[
        SectionLabel(
          'ComfyUI 工作流',
          action: GlassIcon(
            Icons.add_rounded,
            tooltip: '添加工作流',
            onTap: busy || workflows.length >= 12 ? null : () => editWorkflow(),
          ),
        ),
        for (final (index, workflow) in workflows.indexed)
          ListTile(
            selected: selectedWorkflow == index,
            leading: Icon(
              selectedWorkflow == index
                  ? Icons.check_circle_rounded
                  : Icons.account_tree_outlined,
            ),
            title: Text(
              workflow.name,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
            onTap: busy
                ? null
                : () {
                    setState(() => selectedWorkflow = index);
                    saveWorkflows();
                  },
            trailing: PopupMenuButton<String>(
              enabled: !busy,
              onSelected: (action) async {
                if (action == 'edit') {
                  await editWorkflow(index);
                  return;
                }
                setState(() {
                  workflows.removeAt(index);
                  if (index < selectedWorkflow) selectedWorkflow--;
                  selectedWorkflow = workflows.isEmpty
                      ? 0
                      : selectedWorkflow.clamp(0, workflows.length - 1);
                });
                saveWorkflows();
              },
              itemBuilder: (_) => const [
                PopupMenuItem(value: 'edit', child: Text('编辑')),
                PopupMenuItem(value: 'remove', child: Text('移除')),
              ],
            ),
          ),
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
                          : () => setState(() => references.removeAt(index)),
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
      const SizedBox(height: 8),
      if (mode < 4 && mode != 2)
        GlassButton(
          spec.format == 'svg' ? 'SVG 矢量输出已开启' : '使用 SVG 矢量输出',
          small: true,
          icon: Icons.gesture_rounded,
          onTap: busy
              ? null
              : () {
                  if (references.isNotEmpty) {
                    toast(context, '移除参考图后可使用 SVG');
                    return;
                  }
                  setState(() {
                    spec.format = spec.format == 'svg' ? 'png' : 'svg';
                    spec.advanced.clear();
                  });
                  unawaited(
                    widget.store.prefs.setString(
                      'gen_spec',
                      jsonEncode(spec.toJson()),
                    ),
                  );
                },
        ),
      if (mode < 3) ...[
        const SizedBox(height: 8),
        GlassButton(
          workbenchEndpoint.ready ? workbenchEndpoint.model : '选择生图模型',
          icon: Icons.swap_horiz_rounded,
          small: true,
          onTap: busy ? null : chooseWorkbenchModel,
        ),
      ],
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
          onTap: loadingHistory ? null : generate,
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
                          child: item.path.endsWith('.svg')
                              ? vectorPreview(item.path)
                              : ZoomableImage(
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
        for (final (index, item) in candidates.take(24).indexed)
          Padding(
            padding: const EdgeInsets.only(bottom: 10),
            child: Glass(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  ClipRRect(
                    borderRadius: BorderRadius.circular(14),
                    child: item.path.endsWith('.svg')
                        ? SizedBox(height: 200, child: vectorPreview(item.path))
                        : ZoomableImage(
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
                      if (candidates
                              .where(
                                (candidate) =>
                                    series[candidate.path] == series[item.path],
                              )
                              .length >
                          1)
                        GlassButton(
                          '查看版本',
                          small: true,
                          icon: Icons.history_rounded,
                          onTap: () => showVersions(item.path),
                        ),
                      if (item.path.endsWith('.svg')) ...[
                        GlassButton(
                          '复制 SVG',
                          small: true,
                          icon: Icons.copy_outlined,
                          onTap: () async {
                            await Clipboard.setData(
                              ClipboardData(
                                text: await File(item.path).readAsString(),
                              ),
                            );
                            if (context.mounted) toast(context, '已复制 SVG 源码');
                          },
                        ),
                        GlassButton(
                          '导出 SVG',
                          primary: true,
                          small: true,
                          icon: Icons.ios_share_outlined,
                          onTap: () => SharePlus.instance.share(
                            ShareParams(
                              files: [
                                XFile(item.path, mimeType: 'image/svg+xml'),
                              ],
                            ),
                          ),
                        ),
                      ] else ...[
                        GlassButton(
                          '再编辑',
                          small: true,
                          icon: Icons.edit_outlined,
                          onTap: busy
                              ? null
                              : () => reuseCandidate(item.path, item.prompt),
                        ),
                        if (item.path.toLowerCase().endsWith('.gif'))
                          GlassButton(
                            '逐帧编辑',
                            small: true,
                            icon: Icons.animation_rounded,
                            onTap: busy
                                ? null
                                : () => editGif(item.path, item.prompt),
                          ),
                        GlassButton(
                          '放入画布',
                          small: true,
                          icon: Icons.dashboard_customize_outlined,
                          onTap: busy ? null : () => openCanvas([item.path]),
                        ),
                        GlassButton(
                          '存入作品',
                          primary: true,
                          small: true,
                          icon: Icons.bookmark_add_outlined,
                          onTap: saving ? null : () => save(index),
                        ),
                      ],
                    ],
                  ),
                ],
              ),
            ),
          ),
      ],
    ],
  );

  Widget vectorPreview(String path) => GestureDetector(
    onTap: () => Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (context) => Scaffold(
          body: StudioBackground(
            child: SafeArea(
              child: Stack(
                children: [
                  Positioned.fill(
                    child: InteractiveViewer(
                      maxScale: 10,
                      child: Padding(
                        padding: const EdgeInsets.all(24),
                        child: SvgPicture.file(File(path), fit: BoxFit.contain),
                      ),
                    ),
                  ),
                  Positioned(
                    top: 8,
                    left: 16,
                    child: GlassIcon(
                      Icons.close_rounded,
                      tooltip: '关闭 SVG',
                      onTap: () => Navigator.pop(context),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    ),
    child: SvgPicture.file(File(path), fit: BoxFit.contain),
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

class _WorkflowForm extends StatefulWidget {
  const _WorkflowForm({this.prior, required this.onSave});
  final GenWorkflow? prior;
  final ValueChanged<GenWorkflow> onSave;
  @override
  State<_WorkflowForm> createState() => _WorkflowFormState();
}

class _WorkflowFormState extends State<_WorkflowForm> {
  late final name = TextEditingController(text: widget.prior?.name);
  late final url = TextEditingController(text: widget.prior?.baseUrl);
  late final graph = TextEditingController(text: widget.prior?.graph);
  @override
  void dispose() {
    name.dispose();
    url.dispose();
    graph.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      const SectionLabel('ComfyUI 连接'),
      GlassField(controller: name, hint: '工作流名称'),
      const SizedBox(height: 8),
      GlassField(controller: url, hint: 'ComfyUI 基础地址'),
      const SizedBox(height: 8),
      GlassField(
        controller: graph,
        hint: '粘贴 API 工作流 JSON',
        maxLines: 8,
        minLines: 4,
      ),
      const SizedBox(height: 8),
      const Text(
        '支持 {{prompt}}、{{seed}}、{{width}}、{{height}} 和 Load Image 节点的 {{image}}。',
      ),
      const SizedBox(height: 12),
      GlassButton(
        '保存工作流',
        primary: true,
        onTap: () {
          try {
            if (name.text.trim().isEmpty) throw StudioException('请填写工作流名称');
            apiUri(url.text, 'prompt');
            final count = workflowImageCount(graph.text);
            fillWorkflow(
              graph.text,
              '提示词',
              1,
              GenerationOptions(),
              List.filled(count, 'reference.png'),
            );
            widget.onSave(
              GenWorkflow(
                name: name.text.trim(),
                baseUrl: url.text.trim(),
                graph: graph.text,
              ),
            );
            Navigator.pop(context);
          } catch (error) {
            toast(context, describeError(error));
          }
        },
      ),
    ],
  );
}

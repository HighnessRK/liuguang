import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:image/image.dart' as img;
import 'package:share_plus/share_plus.dart';

import '../core/api.dart';
import '../core/store.dart';
import '../ui/glass.dart';

class GifRevision {
  const GifRevision(this.prompt, this.frames, this.milliseconds);
  final String prompt;
  final int frames, milliseconds;
}

({List<Uint8List> frames, List<int> durations}) readGenGif(Uint8List bytes) {
  final decoder = img.GifDecoder();
  final data = decoder.startDecode(bytes);
  if (data == null ||
      data.numFrames < 2 ||
      data.numFrames > 90 ||
      data.width * data.height * data.numFrames > 32 * 1024 * 1024) {
    throw StudioException('暂不能逐帧打开此 GIF，仍可分享原文件');
  }
  final animation = decoder.decode(bytes)!;
  return (
    frames: animation.frames
        .map(img.encodePng)
        .map(Uint8List.fromList)
        .toList(),
    durations: animation.frames
        .map((frame) => frame.frameDuration == 0 ? 100 : frame.frameDuration)
        .toList(),
  );
}

class GenGifTools extends StatefulWidget {
  const GenGifTools({super.key, required this.path, required this.editEnabled});
  final String path;
  final bool editEnabled;

  @override
  State<GenGifTools> createState() => _GenGifToolsState();
}

class _GenGifToolsState extends State<GenGifTools> {
  List<Uint8List> frames = [];
  List<int> durations = [];
  final notes = <int, List<({Offset point, String text})>>{};
  bool loading = true, playing = false, saving = false, showAll = false;
  int selected = 0;
  double speed = 1;
  Timer? timer;

  @override
  void initState() {
    super.initState();
    unawaited(load());
  }

  Future<void> load() async {
    try {
      final value = await compute(
        readGenGif,
        await File(widget.path).readAsBytes(),
      );
      if (mounted)
        setState(() {
          frames = value.frames;
          durations = value.durations;
        });
    } catch (error) {
      if (mounted) toast(context, describeError(error));
    } finally {
      if (mounted) setState(() => loading = false);
    }
  }

  void schedule() {
    timer?.cancel();
    if (!playing || frames.isEmpty) return;
    timer = Timer(
      Duration(milliseconds: (durations[selected] / speed).round()),
      () {
        if (!mounted || !playing) return;
        setState(() => selected = (selected + 1) % frames.length);
        schedule();
      },
    );
  }

  Future<void> annotate(Offset point) async {
    if (!widget.editEnabled || frames.isEmpty) return;
    final index = selected;
    setState(() => playing = false);
    schedule();
    var input = '';
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text('第 ${index + 1} 帧的修改意见'),
        content: TextField(
          autofocus: true,
          maxLength: 200,
          onChanged: (v) => input = v,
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
    if (mounted && confirmed == true && input.trim().isNotEmpty) {
      setState(
        () => (notes[index] ??= []).add((point: point, text: input.trim())),
      );
    }
  }

  Future<void> export({bool frame = false, bool adjusted = false}) async {
    if (saving) return;
    setState(() => saving = true);
    try {
      var file = File(widget.path);
      if (frame || adjusted) {
        final path = (await safeTemporaryDirectory()).path;
        final id = DateTime.now().microsecondsSinceEpoch;
        final multiplier = speed;
        final bytes = frame
            ? frames[selected]
            : await compute(
                (({List<Uint8List> frames, List<int> durations}) payload) {
                  final encoder = img.GifEncoder(repeat: 0);
                  for (final (index, bytes) in payload.frames.indexed) {
                    encoder.addFrame(
                      img.decodePng(bytes)!,
                      duration: (payload.durations[index] / 10).round().clamp(
                        2,
                        200,
                      ),
                    );
                  }
                  return Uint8List.fromList(encoder.finish()!);
                },
                (
                  frames: frames,
                  durations: durations
                      .map((duration) => (duration / multiplier).round())
                      .toList(),
                ),
              );
        file = await File('$path/gen-gif-$id.${frame ? 'png' : 'gif'}')
            .writeAsBytes(bytes);
      }
      await SharePlus.instance.share(ShareParams(files: [XFile(file.path)]));
    } catch (error) {
      if (mounted) toast(context, describeError(error));
    } finally {
      if (mounted) setState(() => saving = false);
    }
  }

  @override
  void dispose() {
    timer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    body: StudioBackground(
      child: SafeArea(
        child: ListView(
          padding: const EdgeInsets.fromLTRB(18, 6, 18, 24),
          children: [
            PageHeader(
              title: 'GIF 逐帧编辑',
              action: GlassIcon(
                Icons.close,
                tooltip: '关闭',
                onTap: () => Navigator.pop(context),
              ),
            ),
            if (loading) const LinearProgressIndicator(),
            if (frames.isNotEmpty) ...[
              SizedBox(
                height: 250,
                child: LayoutBuilder(
                  builder: (context, constraints) {
                    final markers = showAll
                        ? notes.values.expand((entries) => entries).toList()
                        : notes[selected] ?? [];
                    return GestureDetector(
                      behavior: HitTestBehavior.opaque,
                      onTapUp: (details) => annotate(
                        Offset(
                          details.localPosition.dx / constraints.maxWidth,
                          details.localPosition.dy / constraints.maxHeight,
                        ),
                      ),
                      child: Stack(
                        fit: StackFit.expand,
                        children: [
                          Image.memory(
                            frames[selected],
                            fit: BoxFit.contain,
                            gaplessPlayback: true,
                          ),
                          for (final marker in markers)
                            Positioned(
                              left: (marker.point.dx * constraints.maxWidth - 8)
                                  .clamp(0, constraints.maxWidth - 17),
                              top: (marker.point.dy * constraints.maxHeight - 8)
                                  .clamp(0, constraints.maxHeight - 17),
                              child: const Icon(
                                Icons.location_pin,
                                size: 18,
                                color: Color(0xffdc5382),
                              ),
                            ),
                        ],
                      ),
                    );
                  },
                ),
              ),
              Row(
                children: [
                  GlassIcon(
                    playing ? Icons.pause : Icons.play_arrow_rounded,
                    tooltip: playing ? '暂停' : '播放',
                    onTap: () {
                      setState(() => playing = !playing);
                      schedule();
                    },
                  ),
                  const SizedBox(width: 8),
                  Text('${selected + 1} / ${frames.length}'),
                  const Spacer(),
                  DropdownButton<double>(
                    value: speed,
                    items: [
                      for (final v in const [.25, .5, .75, 1.0, 1.5, 2.0])
                        DropdownMenuItem(value: v, child: Text('${v}×')),
                    ],
                    onChanged: (v) {
                      if (v != null) {
                        setState(() => speed = v);
                        schedule();
                      }
                    },
                  ),
                ],
              ),
              SizedBox(
                height: 63,
                child: ListView.builder(
                  scrollDirection: Axis.horizontal,
                  itemCount: frames.length,
                  itemBuilder: (context, index) => Padding(
                    padding: const EdgeInsets.all(3),
                    child: InkWell(
                      onTap: () {
                        setState(() {
                          selected = index;
                          playing = false;
                        });
                        schedule();
                      },
                      child: Container(
                        width: 58,
                        decoration: BoxDecoration(
                          border: Border.all(
                            color: index == selected
                                ? accentInk(context)
                                : Colors.transparent,
                            width: 2,
                          ),
                          borderRadius: BorderRadius.circular(8),
                        ),
                        child: Image.memory(
                          frames[index],
                          fit: BoxFit.contain,
                          cacheWidth: 100,
                        ),
                      ),
                    ),
                  ),
                ),
              ),
              const SizedBox(height: 8),
              Wrap(
                spacing: 6,
                runSpacing: 6,
                children: [
                  GlassButton(
                    '保存当前帧',
                    small: true,
                    onTap: saving ? null : () => export(frame: true),
                  ),
                  GlassButton(
                    '导出当前倍速',
                    small: true,
                    onTap: saving ? null : () => export(adjusted: true),
                  ),
                ],
              ),
              if (widget.editEnabled) ...[
                SectionLabel(
                  '帧批注',
                  action: GlassButton(
                    showAll ? '仅当前帧' : '查看全部帧',
                    small: true,
                    onTap: () => setState(() => showAll = !showAll),
                  ),
                ),
                if (notes.isEmpty) const Text('点按画面位置添加修改意见。'),
                for (final entry in notes.entries.where(
                  (e) => showAll || e.key == selected,
                ))
                  for (final (index, note) in entry.value.indexed)
                    ListTile(
                      contentPadding: EdgeInsets.zero,
                      title: Text(note.text),
                      subtitle: Text('第 ${entry.key + 1} 帧'),
                      trailing: IconButton(
                        icon: const Icon(Icons.close),
                        onPressed: () => setState(() {
                          entry.value.removeAt(index);
                          if (entry.value.isEmpty) notes.remove(entry.key);
                        }),
                      ),
                    ),
                if (notes.isNotEmpty)
                  GlassButton(
                    '按批注重新生成动图',
                    primary: true,
                    onTap: () => Navigator.pop(
                      context,
                      GifRevision(
                        [
                          for (final entry in notes.entries)
                            for (final note in entry.value)
                              '第 ${entry.key + 1} 帧 (${(note.point.dx * 100).round()}%, ${(note.point.dy * 100).round()}%)：${note.text}',
                        ].join('\n'),
                        frames.length.clamp(2, 16),
                        (durations.reduce((a, b) => a + b) / durations.length)
                            .round()
                            .clamp(20, 2000),
                      ),
                    ),
                  ),
              ],
            ],
            const SizedBox(height: 8),
            GlassButton(
              '分享原始 GIF',
              small: true,
              icon: Icons.ios_share_rounded,
              onTap: saving ? null : () => export(),
            ),
          ],
        ),
      ),
    ),
  );
}

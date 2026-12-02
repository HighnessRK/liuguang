import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart' show compute;

import 'api.dart';
import 'image_transport.dart';
import 'models.dart';

class GenWorkflow {
  const GenWorkflow({
    required this.name,
    required this.baseUrl,
    required this.graph,
  });
  final String name, baseUrl, graph;

  factory GenWorkflow.fromJson(Map json) => GenWorkflow(
    name: json['name'] as String,
    baseUrl: json['url'] as String,
    graph: json['graph'] as String,
  );
  Map<String, String> toJson() => {
    'name': name,
    'url': baseUrl,
    'graph': graph,
  };
}

Map<String, dynamic> _workflowGraph(String source) {
  if (source.length > 1024 * 1024) throw StudioException('工作流 JSON 不能超过 1 MB');
  final dynamic parsed;
  try {
    parsed = jsonDecode(source);
  } on FormatException {
    throw StudioException('工作流内容不是有效 JSON');
  }
  if (parsed is! Map<String, dynamic> ||
      parsed.isEmpty ||
      parsed.length > 500 ||
      parsed.values.any(
        (node) =>
            node is! Map ||
            node['class_type'] is! String ||
            node['inputs'] is! Map,
      )) {
    throw StudioException('请从 ComfyUI 导出 API 格式的工作流 JSON');
  }
  return parsed;
}

int workflowImageCount(String source) => _workflowGraph(source).values
    .where(
      (node) =>
          const ['{{image}}', '%image%'].contains(node['inputs']['image']),
    )
    .length;

Map<String, dynamic> fillWorkflow(
  String source,
  String prompt,
  int seed,
  GenerationOptions options,
  List<String> filenames,
) {
  final graph = _workflowGraph(source);
  if (workflowImageCount(source) != filenames.length)
    throw StudioException('参考图数量和工作流的图片输入槽位不匹配');
  final entries = graph.entries.toList()
    ..sort((a, b) {
      final one = int.tryParse(a.key), two = int.tryParse(b.key);
      return one != null && two != null
          ? one.compareTo(two)
          : a.key.compareTo(b.key);
    });
  var promptUsed = false, nextImage = 0;
  final substitutions = {
    '{{prompt}}': prompt,
    '%prompt%': prompt,
    '{{seed}}': seed,
    '%seed%': seed,
    '{{width}}': options.width,
    '{{height}}': options.height,
  };
  dynamic inject(dynamic value) {
    if (value is String) {
      if (value.contains('{{prompt}}') || value.contains('%prompt%'))
        promptUsed = true;
      if (substitutions[value] is int) return substitutions[value];
      return value.replaceAllMapped(
        RegExp(r'\{\{(?:prompt|seed|width|height)\}\}|%(?:prompt|seed)%'),
        (match) => '${substitutions[match.group(0)]}',
      );
    }
    if (value is List) return value.map(inject).toList();
    if (value is Map)
      return value.map((key, child) => MapEntry(key, inject(child)));
    return value;
  }

  final result = <String, dynamic>{};
  for (final entry in entries) {
    final node = Map<String, dynamic>.from(entry.value);
    final inputs = Map<String, dynamic>.from(node['inputs']);
    if (const ['{{image}}', '%image%'].contains(inputs['image'])) {
      final savedName = filenames[nextImage++];
      inputs.remove('image');
      node['inputs'] = {...inject(inputs) as Map, 'image': savedName};
    } else {
      node['inputs'] = inject(inputs);
    }
    result[entry.key] = node;
  }
  if (!promptUsed) throw StudioException('工作流需要在文本输入中包含 {{prompt}}');
  return result;
}

class GenWorkflowApi {
  GenWorkflowApi({Dio? dio})
    : dio =
          dio ??
          Dio(
            BaseOptions(
              connectTimeout: const Duration(seconds: 12),
              receiveTimeout: const Duration(seconds: 30),
            ),
          );
  final Dio dio;

  Future<Uint8List> run(
    GenWorkflow workflow,
    String prompt,
    GenerationOptions options,
    List<String> inputs,
    CancelToken cancel,
    void Function(String) progress,
  ) async {
    final count = workflowImageCount(workflow.graph);
    if (count != inputs.length)
      throw StudioException('工作流需要 $count 张参考图，已提供 ${inputs.length} 张');
    final seed = Random.secure().nextInt(1 << 31);
    fillWorkflow(
      workflow.graph,
      prompt,
      seed,
      options,
      List.filled(count, 'validation'),
    );
    final base = apiUri(workflow.baseUrl, 'prompt');
    Uri endpoint(String path) => base.resolve(path);
    final noRedirects = Options(followRedirects: false);
    final names = <String>[];
    for (final (i, path) in inputs.indexed) {
      progress('正在上传工作流参考图 ${i + 1}/${inputs.length}');
      final normalized = await compute(prepareImageInput, {
        'bytes': await File(path).readAsBytes(),
      });
      final bytes = normalized['bytes'] as Uint8List;
      final form = FormData.fromMap({
        'image': MultipartFile.fromBytes(
          bytes,
          filename:
              'liuguang-${DateTime.now().microsecondsSinceEpoch}.${imageExtension(bytes)}',
          contentType: DioMediaType.parse(imageMime(bytes)),
        ),
      });
      final answer = (await dio.postUri(
        endpoint('upload/image'),
        data: form,
        options: noRedirects,
        cancelToken: cancel,
      )).data;
      if (answer is! Map ||
          answer['name'] is! String ||
          !RegExp(r'^[^/\\]{1,240}$').hasMatch(answer['name']))
        throw StudioException('ComfyUI 未返回有效的上传文件名');
      final subfolder = answer['subfolder'];
      names.add(
        subfolder is String && subfolder.isNotEmpty
            ? '$subfolder/${answer['name']}'
            : answer['name'],
      );
    }
    progress('正在提交 ComfyUI 工作流');
    final response = (await dio.postUri(
      base,
      data: {
        'prompt': fillWorkflow(workflow.graph, prompt, seed, options, names),
      },
      options: noRedirects,
      cancelToken: cancel,
    )).data;
    final id = response is Map ? response['prompt_id'] : null;
    if (id is! String || !RegExp(r'^[\w-]{1,150}$').hasMatch(id))
      throw StudioException('ComfyUI 没有返回任务号');
    final deadline = DateTime.now().add(const Duration(minutes: 10));
    var attempt = 0;
    while (DateTime.now().isBefore(deadline)) {
      await Future.any<void>([
        Future.delayed(const Duration(seconds: 2)),
        cancel.whenCancel.then((e) => throw e),
      ]);
      progress('工作流队列或渲染中 · 第 ${++attempt} 次查询');
      final data = (await dio.getUri(
        endpoint('history/$id'),
        options: noRedirects,
        cancelToken: cancel,
      )).data;
      final value = data is Map ? data[id] : null;
      if (value is! Map) continue;
      final status = value['status'];
      if (status is Map && status['status_str'] == 'error')
        throw StudioException('ComfyUI 执行失败，请查看服务端任务详情');
      final outputs = value['outputs'];
      if (outputs is Map) {
        for (final node in outputs.values.whereType<Map>()) {
          final images = node['images'];
          if (images is! List) continue;
          for (final image in images.whereType<Map>()) {
            if (image['filename'] is! String || image['type'] != 'output')
              continue;
            progress('正在接收工作流图片');
            final received = await dio.getUri<List<int>>(
              endpoint('view').replace(
                queryParameters: {
                  'filename': image['filename'],
                  'subfolder': image['subfolder']?.toString() ?? '',
                  'type': 'output',
                },
              ),
              options: Options(
                followRedirects: false,
                responseType: ResponseType.bytes,
              ),
              cancelToken: cancel,
              onReceiveProgress: (count, _) {
                if (count > 60 * 1024 * 1024) cancel.cancel('图片超过 60 MB');
              },
            );
            final bytes = received.data;
            if (bytes == null ||
                bytes.length < 8 ||
                bytes.length > 60 * 1024 * 1024)
              throw StudioException('工作流未返回有效图片');
            return Uint8List.fromList(bytes);
          }
        }
      }
      if (status is Map && status['completed'] == true)
        throw StudioException('工作流完成但未找到图片，请确认包含 Save Image 节点');
    }
    throw StudioException('等待工作流超时，请在 ComfyUI 查阅任务状态');
  }
}

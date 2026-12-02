import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'appearance.dart';
import 'gif_availability.dart';
import 'models.dart';
import 'updates.dart';

Future<Directory> safeTemporaryDirectory() async {
  try {
    return await getTemporaryDirectory();
  } catch (_) {
    final dir = Directory('${Directory.systemTemp.path}/liuguang-cache');
    await dir.create(recursive: true);
    return dir;
  }
}

class AppStore extends ChangeNotifier {
  final FlutterSecureStorage secure;
  late SharedPreferences prefs;
  late Directory directory;
  EndpointConfig imageApi = EndpointConfig(), chatApi = EndpointConfig();
  EndpointConfig visionApi = EndpointConfig();
  bool visionUsesChatKey = true;
  EndpointConfig get effectiveVisionApi {
    final config = visionApi.snapshot();
    if (visionUsesChatKey) {
      config.baseUrl = chatApi.baseUrl;
      config.key = chatApi.key;
    }
    return config;
  }

  final endpoints = {
    for (final role in EndpointRole.values) role: <SavedEndpoint>[],
  };
  final activeEndpoints = <EndpointRole, String>{};

  EndpointConfig endpoint(EndpointRole role) => switch (role) {
    EndpointRole.image => imageApi,
    EndpointRole.chat => chatApi,
    EndpointRole.vision => visionApi,
  };

  Future<void> applyEndpoint(
    EndpointRole role,
    SavedEndpoint? saved, {
    String? newLabel,
  }) async {
    final list = endpoints[role]!;
    final currentId = activeEndpoints[role];
    final current = endpoint(role).snapshot();
    final currentIndex = list.indexWhere((entry) => entry.id == currentId);
    if (currentIndex >= 0) {
      list[currentIndex] = SavedEndpoint(
        currentId!,
        list[currentIndex].label,
        current,
      );
    } else if (current.baseUrl.isNotEmpty || current.key.isNotEmpty) {
      list.add(
        SavedEndpoint(
          DateTime.now().microsecondsSinceEpoch.toString(),
          '当前配置',
          current,
        ),
      );
    }
    final target = saved == null
        ? SavedEndpoint(
            DateTime.now().microsecondsSinceEpoch.toString(),
            newLabel!,
            EndpointConfig(),
          )
        : list.firstWhere((entry) => entry.id == saved.id);
    if (saved == null) list.add(target);
    activeEndpoints[role] = target.id;
    switch (role) {
      case EndpointRole.image:
        imageApi = target.config.snapshot();
      case EndpointRole.chat:
        chatApi = target.config.snapshot();
      case EndpointRole.vision:
        visionApi = target.config.snapshot();
    }
    await saveSettings(keys: true);
  }

  Future<void> removeEndpoint(EndpointRole role, SavedEndpoint entry) async {
    if (entry.id == activeEndpoints[role]) return;
    endpoints[role]!.removeWhere((saved) => entry.id == saved.id);
    _settingsQueue = _settingsQueue
        .catchError((Object _) {})
        .then((_) => secure.delete(key: 'endpoint_${role.name}_${entry.id}'));
    await saveSettings(keys: true);
  }

  GenerationOptions defaults = GenerationOptions(
    width: 4096,
    height: 4096,
    count: 1,
  );
  List<Artwork> artworks = [];
  Iterable<Artwork> get visibleArtworks => artworks.where((art) => !art.hidden);
  List<UsageRecord> usage = [];
  List<ChatMessage> messages = [];
  String theme = 'system';
  String palette = 'aurora';
  String launcherIcon = 'default';
  int accent = 0xff2e68cd;
  bool advancedMaterials = false;
  StudioMaterial glassMaterial = StudioMaterial.liquid;
  StudioBackdrop backdrop = StudioBackdrop.aurora;
  StudioCorners corners = StudioCorners.rounded;
  double atmosphere = .65;
  bool useCustomAccent = false;

  double glassOpacity = .22, blur = 12, textScale = 1;
  bool haptics = true, reduceMotion = false, highContrast = false;
  String? storageWarning;
  Future<void> Function(bool kill)? memoryCheckpoint;
  Future<void> _saveQueue = Future.value();
  Future<void> _settingsQueue = Future.value();
  AppStore({
    FlutterSecureStorage? secure,
    Future<bool> Function(String)? readGifAvailability,
  }) : secure = secure ?? const FlutterSecureStorage(),
       _readGifAvailability = readGifAvailability ?? fetchGifAvailability;

  final Future<bool> Function(String) _readGifAvailability;
  bool _gifEnabled = false;
  bool get gifEnabled => _gifEnabled;
  String? _gifCheckSource, _lastGifSource;
  int _gifCheck = 0;

  Future<void> refreshGifAvailability() async {
    final source = prefs.getString('update_source') ?? 'gitee';
    if (_gifCheckSource == source) return;
    if (_lastGifSource != source && _gifEnabled) {
      _gifEnabled = false;
      notifyListeners();
    }
    _lastGifSource = _gifCheckSource = source;
    final check = ++_gifCheck;
    var enabled = false;
    try {
      enabled = await _readGifAvailability(source);
    } catch (_) {
      // A failed fetch leaves creation unavailable.
    }
    if (check != _gifCheck) return;
    _gifCheckSource = null;
    if (_gifEnabled != enabled) {
      _gifEnabled = enabled;
      notifyListeners();
    }
  }

  Future<void> init() async {
    prefs = await SharedPreferences.getInstance();
    Directory support;
    try {
      support = await getApplicationSupportDirectory();
    } catch (_) {
      // Some MIUI/Flutter combinations fail the JNI Context lookup in
      // path_provider_android during cold start. V1.0.7 stored the catalog
      // in the normal app-files directory, so prefer that legacy location
      // before falling back to a temporary directory.
      final legacy = Directory('/data/user/0/com.liuguang.liuguang/files');
      support = await legacy.exists()
          ? legacy
          : Directory(Directory.systemTemp.path);
    }
    directory = Directory('${support.path}/studio');
    await directory.create(recursive: true);
    final raw = prefs.getString('settings');
    if (raw != null) {
      try {
        final j = jsonDecode(raw) as Map<String, dynamic>;
        imageApi = EndpointConfig.fromJson(j['image'] ?? {});
        chatApi = EndpointConfig.fromJson(j['chat'] ?? {});
        visionApi = EndpointConfig.fromJson(j['vision'] ?? {});
        visionUsesChatKey = j['visionUsesChatKey'] ?? true;
        defaults = GenerationOptions.fromJson(
          j['defaults'] ?? defaults.toJson(),
        );
        theme = j['theme'] ?? 'system';
        palette = j['palette'] ?? 'aurora';
        launcherIcon = j['launcherIcon'] ?? 'default';
        accent = j['accent'] ?? accent;
        advancedMaterials = j['advancedMaterials'] == true;
        glassMaterial = j['glassMaterial'] == 'gaussian'
            ? StudioMaterial.gaussian
            : StudioMaterial.liquid;
        backdrop = StudioBackdrop.values.firstWhere(
          (v) => v.name == j['backdrop'],
          orElse: () => StudioBackdrop.aurora,
        );
        corners = StudioCorners.values.firstWhere(
          (v) => v.name == j['corners'],
          orElse: () => StudioCorners.rounded,
        );
        atmosphere = ((j['atmosphere'] as num?)?.toDouble() ?? .65).clamp(0, 1);
        useCustomAccent = j['useCustomAccent'] == true;
        glassOpacity = (j['glassOpacity'] as num?)?.toDouble() ?? glassOpacity;
        blur = (j['blur'] as num?)?.toDouble() ?? blur;
        textScale = (j['textScale'] as num?)?.toDouble() ?? textScale;
        haptics = j['haptics'] ?? true;
        reduceMotion = j['reduceMotion'] ?? false;
        highContrast = j['highContrast'] ?? false;
      } catch (_) {
        storageWarning = '设置读取失败，已使用默认外观。';
      }
    }
    try {
      imageApi.key = await secure.read(key: 'image_api_key') ?? '';
      chatApi.key = await secure.read(key: 'chat_api_key') ?? '';
      visionApi.key = await secure.read(key: 'vision_api_key') ?? '';
      for (final role in EndpointRole.values) {
        final raw = jsonDecode(
          prefs.getString('endpoints_${role.name}') ?? '{}',
        );
        if (raw is! Map) continue;
        final selected = raw['active'];
        if (selected is String) activeEndpoints[role] = selected;
        for (final row
            in (raw['items'] as List? ?? const []).whereType<Map>()) {
          final id = row['id'];
          if (id is! String || row['config'] is! Map) continue;
          final config = EndpointConfig.fromJson(
            Map<String, dynamic>.from(row['config'] as Map),
          );
          config.key =
              await secure.read(key: 'endpoint_${role.name}_$id') ?? '';
          endpoints[role]!.add(
            SavedEndpoint(id, row['label']?.toString() ?? '连接配置', config),
          );
        }
      }
    } catch (_) {
      storageWarning = '无法读取加密 Key，请在连接设置中重新填写。';
    }
    final file = File('${directory.path}/catalog.json');
    if (await file.exists()) {
      try {
        final j = jsonDecode(await file.readAsString());
        artworks = (j['artworks'] as List)
            .map((v) => Artwork.fromJson(v))
            .toList();
        usage = (j['usage'] as List)
            .map((v) => UsageRecord.fromJson(v))
            .toList();
        messages = (j['messages'] as List? ?? [])
            .map((v) => ChatMessage.fromJson(v))
            .toList();
      } catch (_) {
        storageWarning = '作品索引读取失败，原始文件仍保存在应用内。';
      }
    }
    if (prefs.getInt('visual_revision') != 3) {
      accent = 0xff2e68cd;
      glassOpacity = .22;
      blur = 12;
      textScale = 1;
      highContrast = false;
      await prefs.setInt('visual_revision', 3);
      await saveSettings();
    }
    defaults.count = 1;
    if (prefs.getInt('generation_defaults_revision') != 103) {
      final edge = defaults.width > defaults.height
          ? defaults.width
          : defaults.height;
      defaults.width = (defaults.width * 4096 / edge / 16).round() * 16;
      defaults.height = (defaults.height * 4096 / edge / 16).round() * 16;
      await prefs.setInt('generation_defaults_revision', 103);
      await saveSettings();
    }
  }

  Future<void> saveSettings({bool keys = false}) {
    if (keys) {
      for (final role in EndpointRole.values) {
        final list = endpoints[role]!;
        final index = list.indexWhere(
          (entry) => entry.id == activeEndpoints[role],
        );
        if (index >= 0) {
          final entry = list[index];
          list[index] = SavedEndpoint(
            entry.id,
            entry.label,
            endpoint(role).snapshot(),
          );
        }
      }
      final profiles = {
        for (final role in EndpointRole.values)
          role: List<SavedEndpoint>.of(endpoints[role]!),
      };
      final active = Map<EndpointRole, String>.of(activeEndpoints);
      final current = {
        for (final role in EndpointRole.values) role: endpoint(role).key,
      };
      _settingsQueue = _settingsQueue.catchError((Object _) {}).then((_) async {
        for (final role in EndpointRole.values) {
          await secure.write(
            key: '${role.name}_api_key',
            value: current[role]!,
          );
          final list = profiles[role]!;
          for (final entry in list) {
            await secure.write(
              key: 'endpoint_${role.name}_${entry.id}',
              value: entry.config.key,
            );
          }
          await prefs.setString(
            'endpoints_${role.name}',
            jsonEncode({
              'active': active[role],
              'items': [
                for (final entry in list)
                  {
                    'id': entry.id,
                    'label': entry.label,
                    'config': entry.config.toJson(),
                  },
              ],
            }),
          );
        }
      });
    }
    final settings = prefs.setString(
      'settings',
      jsonEncode({
        'image': imageApi.toJson(),
        'chat': chatApi.toJson(),
        'vision': visionApi.toJson(),
        'visionUsesChatKey': visionUsesChatKey,
        'defaults': defaults.toJson(),
        'theme': theme,
        'palette': palette,
        'launcherIcon': launcherIcon,
        'accent': accent,
        'advancedMaterials': advancedMaterials,
        'glassMaterial': glassMaterial.name,
        'backdrop': backdrop.name,
        'corners': corners.name,
        'atmosphere': atmosphere,
        'useCustomAccent': useCustomAccent,
        'glassOpacity': glassOpacity,
        'blur': blur,
        'textScale': textScale,
        'haptics': haptics,
        'reduceMotion': reduceMotion,
        'highContrast': highContrast,
      }),
    );
    notifyListeners();
    return Future.wait<void>([
      settings.then<void>((_) {}),
      if (keys) _settingsQueue,
    ]);
  }

  Future<void> saveCatalog() {
    final content = jsonEncode({
      'artworks': artworks.map((v) => v.toJson()).toList(),
      'usage': usage.map((v) => v.toJson()).toList(),
      'messages': messages.map((v) => v.toJson()).toList(),
    });
    _saveQueue = _saveQueue.catchError((_) {}).then((_) async {
      final tmp = File('${directory.path}/catalog.tmp');
      await tmp.writeAsString(content, flush: true);
      await tmp.rename('${directory.path}/catalog.json');
    });
    notifyListeners();
    return _saveQueue;
  }

  Future<String> writeImage(Uint8List bytes, String extension) async {
    final name = '${DateTime.now().microsecondsSinceEpoch}';
    final file = File('${directory.path}/$name.$extension');
    await file.writeAsBytes(bytes, flush: true);
    return file.path;
  }

  Future<String> demoImage() async {
    final data = await rootBundle.load('assets/mountain.jpg');
    return writeImage(data.buffer.asUint8List(), 'jpg');
  }

  Future<void> removeArtwork(Artwork art) async {
    artworks.removeWhere((a) => a.id == art.id);
    await saveCatalog();
    final file = File(art.path);
    if (await file.exists()) {
      await file.delete();
    }
  }

  Future<void> addUsage(UsageRecord record) async {
    if (!record.success && !record.cancelled) {
      await AppLog.record(
        record.diagnosticEvent ?? 'model_request_failure',
        status: record.diagnosticStatus,
        detail: record.diagnosticDetail,
        elapsedMs: record.milliseconds,
        inputTokens: record.inputTokens,
        outputTokens: record.outputTokens,
      );
    }
    usage.insert(0, record);
    await saveCatalog();
  }

  Future<void> setArtworkHidden(Iterable<String> ids, bool hidden) async {
    final target = ids.toSet();
    await AppLog.record(
      hidden ? 'artwork_hidden' : 'artwork_restored',
      images: target.length,
    );
    for (final art in artworks) {
      if (target.contains(art.id)) art.hidden = hidden;
    }
    await saveCatalog();
  }

  Future<void> restoreArtwork(Artwork art) async =>
      setArtworkHidden([art.id], false);

  void refresh() => notifyListeners();
}

const native = MethodChannel('liuguang/native');

Future<void> saveToGallery(String path) async {
  await native.invokeMethod('saveToGallery', {'path': path});
}

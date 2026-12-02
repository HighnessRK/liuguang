import 'dart:ui' as ui;
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_localizations/flutter_localizations.dart';

import 'package:flutter_miuix/miuix.dart' as mx;
import 'package:liquid_glass_renderer/liquid_glass_renderer.dart';

import 'package:flutter/foundation.dart';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter/scheduler.dart';

import 'core/api.dart';
import 'core/models.dart';
import 'core/store.dart';
import 'core/updates.dart';
import 'screens/updates.dart';
import 'screens/create.dart';
import 'screens/editor.dart';
import 'screens/gen.dart';
import 'screens/library.dart';
import 'screens/settings.dart';
import 'ui/glass.dart';
import 'ui/navigation.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  if (kProfileMode) {
    final frames = <FrameTiming>[];
    SchedulerBinding.instance.addTimingsCallback((batch) {
      frames.addAll(batch);
      if (frames.length >= 120) {
        final build = frames.map((f) => f.buildDuration.inMicroseconds).toList()
          ..sort();
        final raster =
            frames.map((f) => f.rasterDuration.inMicroseconds).toList()..sort();
        debugPrint(
          'LIUGUANG_FRAME_PROFILE samples=${frames.length} build_p90_ms=${build[(build.length * .9).floor()] / 1000} raster_p90_ms=${raster[(raster.length * .9).floor()] / 1000}',
        );
        frames.clear();
      }
    });
  }
  await LiquidGlass.precache();
  LicenseRegistry.addLicense(() async* {
    for (final library in ['miuix', 'liquidglass']) {
      yield LicenseEntryWithLineBreaks([
        library,
      ], await rootBundle.loadString('assets/licenses/$library.txt'));
    }
  });
  final store = AppStore();
  await store.init();
  await AppLog.init(store.directory);
  FlutterError.onError = (details) {
    FlutterError.presentError(details);
    unawaited(AppLog.record('flutter_framework_error'));
  };
  ui.PlatformDispatcher.instance.onError = (error, stack) {
    unawaited(AppLog.record('unhandled_app_error'));
    return false;
  };
  runApp(LiuguangApp(store: store, refreshGifAvailability: true));
}

class LiuguangApp extends StatelessWidget {
  final AppStore store;
  final StudioApi? api;
  static final _routeLog = _StudioRouteLog();
  final bool refreshGifAvailability;
  const LiuguangApp({
    super.key,
    required this.store,
    this.api,
    this.refreshGifAvailability = false,
  });
  @override
  Widget build(BuildContext context) => StudioScope(
    store: store,
    child: ListenableBuilder(
      listenable: store,
      builder: (context, _) => MaterialApp(
        title: '琉光',
        locale: const Locale('zh', 'CN'),
        supportedLocales: const [Locale('zh', 'CN'), Locale('en', 'US')],
        localizationsDelegates: GlobalMaterialLocalizations.delegates,
        debugShowCheckedModeBanner: false,
        scrollBehavior: const StudioScrollBehavior(),
        navigatorObservers: [_routeLog],
        themeMode: switch (store.theme) {
          'light' => ThemeMode.light,
          'dark' => ThemeMode.dark,
          _ => ThemeMode.system,
        },
        themeAnimationStyle: AnimationStyle.noAnimation,
        theme: _theme(Brightness.light),
        darkTheme: _theme(Brightness.dark),
        builder: (context, child) => mx.MiuixTheme(
          data: studioMiuixTheme(context, store),
          child: MediaQuery(
            data: MediaQuery.of(context).copyWith(
              textScaler: TextScaler.linear(
                MediaQuery.textScalerOf(context).scale(1) * store.textScale,
              ),
              disableAnimations:
                  store.reduceMotion ||
                  MediaQuery.of(context).disableAnimations,
            ),
            child: AnnotatedRegion<SystemUiOverlayStyle>(
              value: SystemUiOverlayStyle(
                statusBarColor: Colors.transparent,
                statusBarIconBrightness:
                    Theme.of(context).brightness == Brightness.dark
                    ? Brightness.light
                    : Brightness.dark,
                systemNavigationBarColor: Colors.transparent,
                systemNavigationBarIconBrightness:
                    Theme.of(context).brightness == Brightness.dark
                    ? Brightness.light
                    : Brightness.dark,
              ),
              child: child!,
            ),
          ),
        ),
        home: StudioHome(
          store: store,
          api: api,
          refreshGifAvailability: refreshGifAvailability,
        ),
      ),
    ),
  );
  ThemeData _theme(Brightness brightness) => ThemeData(
    useMaterial3: true,
    pageTransitionsTheme: const PageTransitionsTheme(
      builders: {TargetPlatform.android: StudioPageTransitions()},
    ),
    brightness: brightness,
    colorScheme: ColorScheme.fromSeed(
      seedColor: Color(store.accent),
      brightness: brightness,
    ),

    textSelectionTheme: TextSelectionThemeData(
      cursorColor: Color(store.accent),
      selectionColor: Color(store.accent).withValues(alpha: .2),
      selectionHandleColor: Color(store.accent),
    ),
    splashFactory: NoSplash.splashFactory,
    highlightColor: Colors.transparent,
    hoverColor: Colors.transparent,
    focusColor: Colors.transparent,
    scaffoldBackgroundColor: Colors.transparent,
    textTheme:
        (brightness == Brightness.dark ? ThemeData.dark() : ThemeData.light())
            .textTheme
            .apply(
              bodyColor: brightness == Brightness.dark
                  ? const Color(0xfff1f4fa)
                  : const Color(0xff19212f),
              displayColor: brightness == Brightness.dark
                  ? const Color(0xfff1f4fa)
                  : const Color(0xff19212f),
            ),
  );
}

mx.MiuixThemeData studioMiuixTheme(BuildContext context, AppStore store) {
  final dark = Theme.of(context).brightness == Brightness.dark;
  final base = dark ? mx.MiuixThemeData.dark() : mx.MiuixThemeData.light();
  final primary = dark
      ? Color.lerp(Color(store.accent), Colors.white, .42)!
      : Color(store.accent);
  return base.copyWith(
    colors: base.colors.copy(
      primary: primary,
      onPrimary: dark ? const Color(0xff15202c) : Colors.white,
      primaryVariant: primary.withValues(alpha: dark ? .22 : .12),
      onPrimaryVariant: primary,
      primaryContainer: primary.withValues(alpha: dark ? .22 : .12),
      onPrimaryContainer: primary,
      disabledPrimary: primary.withValues(alpha: .35),
      disabledPrimaryButton: primary.withValues(alpha: .18),
      disabledPrimarySlider: primary.withValues(alpha: .18),
    ),
  );
}

class _StudioRouteLog extends NavigatorObserver {
  @override
  void didPush(Route<dynamic> route, Route<dynamic>? previousRoute) {
    unawaited(
      AppLog.record(
        route.settings.name == 'artwork_detail'
            ? 'artwork_detail_open'
            : route is PopupRoute
            ? 'dialog_open'
            : 'page_open',
      ),
    );
  }

  @override
  void didPop(Route<dynamic> route, Route<dynamic>? previousRoute) {
    unawaited(
      AppLog.record(route is PopupRoute ? 'dialog_close' : 'page_close'),
    );
  }
}

class StudioHome extends StatefulWidget {
  final AppStore store;
  final StudioApi? api;
  final bool refreshGifAvailability;
  const StudioHome({
    super.key,
    required this.store,
    this.api,
    this.refreshGifAvailability = false,
  });
  @override
  State<StudioHome> createState() => _StudioHomeState();
}

class _StudioHomeState extends State<StudioHome> with WidgetsBindingObserver {
  bool checkingUpdates = false;
  Timer? gifAvailabilityPoll;

  void refreshGifStatus() {
    if (!widget.refreshGifAvailability) return;
    unawaited(widget.store.refreshGifAvailability());
    gifAvailabilityPoll ??= Timer.periodic(const Duration(minutes: 1), (_) {
      unawaited(widget.store.refreshGifAvailability());
    });
  }

  Future<void> checkUpdates() async {
    if (!mounted || checkingUpdates || AppLog.file == null) return;
    checkingUpdates = true;
    try {
      await checkForAppUpdates(context, widget.store);
    } finally {
      checkingUpdates = false;
    }
  }

  @override
  void didHaveMemoryPressure() {
    PaintingBinding.instance.imageCache.clear();
    PaintingBinding.instance.imageCache.clearLiveImages();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    unawaited(AppLog.record('app_${state.name}'));
    if (state == AppLifecycleState.resumed) {
      checkUpdates();
      refreshGifStatus();
    } else {
      gifAvailabilityPoll?.cancel();
      gifAvailabilityPoll = null;
    }
  }

  @override
  void dispose() {
    gifAvailabilityPoll?.cancel();
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  int index = 0, editorRevision = 0;
  String? editorPath, reusedPrompt;
  late final StudioApi api = widget.api ?? StudioApi(widget.store);
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    if (widget.store.prefs.getBool('restore_checkpoint') == true) {
      widget.store.prefs.remove('restore_checkpoint');
      final savedTab = widget.store.prefs.getInt('last_page') ?? 0;
      index = widget.store.prefs.getInt('nav_order') == 2
          ? savedTab.clamp(0, 4)
          : switch (savedTab) {
              3 => 4,
              4 => 3,
              _ => savedTab.clamp(0, 2),
            };
      try {
        final checkpoint = jsonDecode(
          widget.store.prefs.getString('editor_checkpoint') ?? '{}',
        );
        final value = checkpoint['path'];
        if (value is String && File(value).existsSync()) editorPath = value;
      } catch (_) {}
    }

    const MethodChannel('liuguang/memory').setMethodCallHandler((call) async {
      if (call.method != 'checkpoint') return null;
      PaintingBinding.instance.imageCache.clear();
      PaintingBinding.instance.imageCache.clearLiveImages();
      await widget.store.memoryCheckpoint?.call(call.arguments == true);
      await widget.store.prefs.setInt('nav_order', 2);
      await widget.store.prefs.setInt('last_page', index);
      await widget.store.prefs.setBool('restore_checkpoint', true);
      await widget.store.saveCatalog();
      return true;
    });
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && widget.store.storageWarning != null) {
        toast(context, widget.store.storageWarning!);
      }
      checkUpdates();
      if (mounted) refreshGifStatus();
    });
  }

  void edit(String path) => setState(() {
    editorPath = path;
    index = 1;
    editorRevision++;
  });
  @override
  Widget build(BuildContext context) {
    final dark = isDark(context);
    SystemChrome.setSystemUIOverlayStyle(
      SystemUiOverlayStyle(
        statusBarColor: Colors.transparent,
        statusBarIconBrightness: dark ? Brightness.light : Brightness.dark,
        systemNavigationBarColor: Colors.transparent,
        systemNavigationBarIconBrightness: dark
            ? Brightness.light
            : Brightness.dark,
      ),
    );
    return Scaffold(
      body: StudioBackground(
        child: SafeArea(
          bottom: false,
          child: Stack(
            children: [
              Positioned.fill(
                child: StudioTabInset(
                  bottom: MediaQuery.viewInsetsOf(context).bottom == 0
                      ? MediaQuery.paddingOf(context).bottom + 74
                      : 0,
                  child: IndexedStack(
                    index: index,
                    children:
                        [
                              CreateScreen(
                                store: widget.store,
                                api: api,
                                initialPrompt: reusedPrompt,
                                onSettings: () => setState(() => index = 4),
                                onEdit: edit,
                                onOpenLibrary: (art) {
                                  setState(() => index = 2);
                                  openArtwork(
                                    context,
                                    widget.store,
                                    art,
                                    edit,
                                    onReuse: (prompt) => setState(() {
                                      reusedPrompt = prompt;
                                      index = 0;
                                    }),
                                  );
                                },
                              ),
                              EditorScreen(
                                key: ValueKey(editorRevision),
                                store: widget.store,
                                api: api,
                                initialPath: editorPath,
                                onClose: () => setState(() {
                                  editorPath = null;
                                  editorRevision++;
                                }),
                                onSettings: () => setState(() => index = 4),
                              ),
                              LibraryScreen(
                                store: widget.store,
                                active: index == 2,
                                onGif: () {
                                  widget.store.defaults.format = 'gif';
                                  widget.store.imageApi.protocol =
                                      ApiProtocol.gptImage;
                                  widget.store.saveSettings();
                                  setState(() => index = 0);
                                },
                                onEdit: edit,
                                onReuse: (p) => setState(() {
                                  reusedPrompt = p;
                                  index = 0;
                                }),
                              ),
                              GenScreen(
                                store: widget.store,
                                api: api,
                                onSettings: () => setState(() => index = 4),
                                onArtwork: (art) {
                                  setState(() => index = 2);
                                  openArtwork(context, widget.store, art, edit);
                                },
                              ),
                              SettingsScreen(store: widget.store, api: api),
                            ]
                            .asMap()
                            .entries
                            .map(
                              (entry) => TickerMode(
                                enabled: entry.key == index,
                                child: RepaintBoundary(
                                  child: ClipRect(child: entry.value),
                                ),
                              ),
                            )
                            .toList(),
                  ),
                ),
              ),
              if (MediaQuery.viewInsetsOf(context).bottom == 0)
                Positioned(
                  left: 0,
                  right: 0,
                  bottom: MediaQuery.paddingOf(context).bottom + 10,
                  child: LiquidNavigation(
                    selected: index,
                    showGen: true,
                    onChanged: (i) {
                      if (index == i) return;
                      unawaited(
                        AppLog.record(
                          const [
                            'create_tab_open',
                            'editor_tab_open',
                            'library_tab_open',
                            'gen_tab_open',
                            'settings_tab_open',
                          ][i],
                        ),
                      );
                      setState(() => index = i);
                    },
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }
}

class StudioScrollBehavior extends MaterialScrollBehavior {
  const StudioScrollBehavior();
  @override
  Widget buildOverscrollIndicator(
    BuildContext context,
    Widget child,
    ScrollableDetails details,
  ) => child;
  @override
  ScrollPhysics getScrollPhysics(BuildContext context) =>
      const ClampingScrollPhysics();
}

class StudioPageTransitions extends PageTransitionsBuilder {
  const StudioPageTransitions();
  @override
  Duration get transitionDuration => const Duration(milliseconds: 180);
  @override
  Duration get reverseTransitionDuration => const Duration(milliseconds: 145);
  @override
  Widget buildTransitions<T>(
    PageRoute<T> route,
    BuildContext context,
    Animation<double> animation,
    Animation<double> secondaryAnimation,
    Widget child,
  ) {
    if (MediaQuery.disableAnimationsOf(context)) return child;
    return StudioRouteMotion(
      animation: animation,
      artwork: route.settings.name == 'artwork_detail',
      child: child,
    );
  }
}

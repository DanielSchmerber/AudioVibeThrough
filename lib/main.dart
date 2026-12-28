import 'dart:io';
import 'dart:ui' show AppExitResponse;

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import 'package:tray_manager/tray_manager.dart';
import 'package:window_manager/window_manager.dart';

import 'app_state.dart';
import 'settings.dart';
import 'ui/home.dart';
import 'ui/theme.dart';

final _isDesktop = Platform.isWindows || Platform.isMacOS;

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  final settings = await Settings.load();

  if (_isDesktop) {
    await windowManager.ensureInitialized();
    final profile = Platform.environment['AVT_PROFILE'];
    await windowManager.waitUntilReadyToShow(
      WindowOptions(
        size: const Size(520, 860),
        minimumSize: const Size(420, 560),
        center: true,
        title: profile == null || profile.isEmpty ? 'AudioVibeThrough' : 'AudioVibeThrough [$profile]',
      ),
      () async {
        if (!settings.startMinimized) {
          await windowManager.show();
          await windowManager.focus();
        }
      },
    );
  }

  final state = AppState(settings);
  await state.init();
  runApp(ChangeNotifierProvider.value(value: state, child: const AvtApp()));
}

class AvtApp extends StatefulWidget {
  const AvtApp({super.key});

  @override
  State<AvtApp> createState() => _AvtAppState();
}

class _AvtAppState extends State<AvtApp> with TrayListener, WindowListener {
  AppLifecycleListener? _lifecycle;

  @override
  void initState() {
    super.initState();
    if (_isDesktop) _initDesktop();
    if (Platform.isMacOS) {
      // Every way of quitting (Cmd+Q, Dock, menu bar icon) ends up here.
      _lifecycle = AppLifecycleListener(onExitRequested: () async {
        await context.read<AppState>().shutdown();
        return AppExitResponse.exit;
      });
    }
  }

  Future<void> _initDesktop() async {
    windowManager.addListener(this);
    trayManager.addListener(this);
    await windowManager.setPreventClose(true);
    await trayManager.setIcon('assets/tray_icon.ico');
    await trayManager.setToolTip('AudioVibeThrough');
    await trayManager.setContextMenu(Menu(items: [
      MenuItem(key: 'show', label: 'Show AudioVibeThrough'),
      MenuItem.separator(),
      MenuItem(key: 'quit', label: 'Quit'),
    ]));
  }

  @override
  void dispose() {
    _lifecycle?.dispose();
    if (_isDesktop) {
      windowManager.removeListener(this);
      trayManager.removeListener(this);
    }
    super.dispose();
  }

  Future<void> _show() async {
    await windowManager.show();
    await windowManager.focus();
  }

  Future<void> _quit() async {
    if (Platform.isMacOS) {
      await windowManager.destroy(); // terminates the app, see onExitRequested
      return;
    }
    await context.read<AppState>().shutdown();
    await trayManager.destroy();
    await windowManager.setPreventClose(false);
    await windowManager.destroy();
  }

  @override
  void onWindowClose() async {
    if (context.read<AppState>().settings.closeToTray) {
      await windowManager.hide();
    } else {
      await _quit();
    }
  }

  @override
  void onTrayIconMouseDown() => _show();

  @override
  void onTrayIconRightMouseDown() => trayManager.popUpContextMenu();

  @override
  void onTrayMenuItemClick(MenuItem item) {
    if (item.key == 'show') _show();
    if (item.key == 'quit') _quit();
  }

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'AudioVibeThrough',
      debugShowCheckedModeBanner: false,
      theme: buildTheme(Brightness.light),
      darkTheme: buildTheme(Brightness.dark),
      themeMode: ThemeMode.dark,
      home: const HomeScreen(),
    );
  }
}

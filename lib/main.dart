import 'dart:io';

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import 'package:tray_manager/tray_manager.dart';
import 'package:window_manager/window_manager.dart';

import 'app_state.dart';
import 'settings.dart';
import 'ui/home.dart';
import 'ui/theme.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  final settings = await Settings.load();

  if (Platform.isWindows) {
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
  @override
  void initState() {
    super.initState();
    if (Platform.isWindows) _initDesktop();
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
    if (Platform.isWindows) {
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

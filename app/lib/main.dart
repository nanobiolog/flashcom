import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'state/app_state.dart';
import 'ui/calibrate_screen.dart';
import 'ui/devices_screen.dart';
import 'ui/receive_screen.dart';
import 'ui/screen_flasher.dart';
import 'ui/send_screen.dart';
import 'ui/settings_sheet.dart';
import 'ui/theme.dart';

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  SystemChrome.setPreferredOrientations([DeviceOrientation.portraitUp]);
  final state = AppState();
  runApp(FlashComApp(state: state));
  state.init();
}

class FlashComApp extends StatelessWidget {
  const FlashComApp({super.key, required this.state});
  final AppState state;

  @override
  Widget build(BuildContext context) {
    return AppScope(
      state: state,
      child: Builder(builder: (context) {
        final s = AppScope.of(context);
        return MaterialApp(
          title: 'FlashCom',
          debugShowCheckedModeBanner: false,
          theme: buildTheme(),
          builder: (context, child) =>
              s.nightMode ? ColorFiltered(colorFilter: nightFilter, child: child!) : child!,
          home: const HomeShell(),
        );
      }),
    );
  }
}

class HomeShell extends StatefulWidget {
  const HomeShell({super.key});
  @override
  State<HomeShell> createState() => _HomeShellState();
}

class _HomeShellState extends State<HomeShell> {
  int _tab = 0;
  StreamSubscription<Int32List>? _screenSub;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final state = AppScope.read(context);
    _screenSub ??= state.screenTx.listen((runs) {
      if (!mounted) return;
      final s = state;
      Navigator.of(context)
          .push(MaterialPageRoute(fullscreenDialog: true, builder: (_) => ScreenFlasher(runs: runs, loop: s.repeat)))
          .then((_) => s.screenTxFinished());
    });
  }

  @override
  void dispose() {
    _screenSub?.cancel();
    super.dispose();
  }

  Future<void> _select(int i) async {
    final s = AppScope.read(context);
    if (_tab == 1 && i != 1) {
      s.receiveVisible = false;
      await s.stopCamera();
    }
    setState(() => _tab = i);
    if (i == 1) {
      s.receiveVisible = true;
      s.unread = 0;
      await s.startCamera();
    }
  }

  @override
  Widget build(BuildContext context) {
    final s = AppScope.of(context);
    const titles = ['Send', 'Receive', 'Calibrate', 'Devices'];
    return Scaffold(
      appBar: AppBar(
        title: Row(children: [
          Icon(Icons.flash_on_rounded, color: Theme.of(context).colorScheme.primary),
          const SizedBox(width: 8),
          Text(titles[_tab], style: const TextStyle(fontWeight: FontWeight.w600)),
        ]),
        actions: [
          if (s.key != null)
            Padding(
              padding: const EdgeInsets.only(right: 4),
              child: Chip(
                avatar: const Icon(Icons.lock_rounded, size: 16),
                label: Text('ch ${s.channelTag ?? '?'}'),
                visualDensity: VisualDensity.compact,
              ),
            ),
          IconButton(
            tooltip: 'Night mode',
            icon: Icon(s.nightMode ? Icons.nightlight_round : Icons.nightlight_outlined),
            onPressed: () => s.update((s) => s.nightMode = !s.nightMode),
          ),
          IconButton(
            tooltip: 'Settings',
            icon: const Icon(Icons.tune_rounded),
            onPressed: () => showSettingsSheet(context),
          ),
        ],
      ),
      body: !s.ready
          ? const Center(child: CircularProgressIndicator())
          : IndexedStack(index: _tab, children: const [
              SendScreen(),
              ReceiveScreen(),
              CalibrateScreen(),
              DevicesScreen(),
            ]),
      bottomNavigationBar: NavigationBar(
        selectedIndex: _tab,
        onDestinationSelected: _select,
        destinations: [
          const NavigationDestination(icon: Icon(Icons.flashlight_on_outlined), selectedIcon: Icon(Icons.flashlight_on), label: 'Send'),
          NavigationDestination(
            icon: Badge(isLabelVisible: s.unread > 0, label: Text('${s.unread}'), child: const Icon(Icons.visibility_outlined)),
            selectedIcon: const Icon(Icons.visibility),
            label: 'Receive',
          ),
          const NavigationDestination(icon: Icon(Icons.speed_outlined), selectedIcon: Icon(Icons.speed), label: 'Calibrate'),
          const NavigationDestination(icon: Icon(Icons.usb_outlined), selectedIcon: Icon(Icons.usb), label: 'Devices'),
        ],
      ),
    );
  }
}

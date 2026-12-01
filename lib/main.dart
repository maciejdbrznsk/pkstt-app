import 'dart:async';
import 'package:dynamic_color/dynamic_color.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'app_scope.dart';
import 'screens/home_screen.dart';
import 'services/api_client.dart';
import 'services/app_updater.dart';
import 'services/favorites_store.dart';
import 'services/map_tile_cache.dart';
import 'services/offline_cache.dart';
import 'theme/one_ui_theme.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  final prefs = await SharedPreferences.getInstance();
  final themeController = ThemeController(prefs);
  final favoritesStore = FavoritesStore(prefs);
  final appUpdater = AppUpdater(prefs);
  final cacheStore = await DiskOfflineCacheStore.createDefault();
  final bundleStore = await DiskOfflineBundleStore.createDefault();
  final apiClient = PksttApiClient(
    cacheStore: cacheStore,
    bundleStore: bundleStore,
  );
  await MapTileCache.init(isOffline: () => apiClient.isOffline.value);
  unawaited(apiClient.initOfflineBundle());

  runApp(
    PksttApp(
      apiClient: apiClient,
      favoritesStore: favoritesStore,
      themeController: themeController,
      appUpdater: appUpdater,
    ),
  );
}

class PksttApp extends StatefulWidget {
  const PksttApp({
    super.key,
    required this.apiClient,
    required this.favoritesStore,
    required this.themeController,
    this.appUpdater,
  });

  final PksttApiClient apiClient;
  final FavoritesStore favoritesStore;
  final ThemeController themeController;
  final AppUpdater? appUpdater;

  @override
  State<PksttApp> createState() => _PksttAppState();
}

class _PksttAppState extends State<PksttApp> with WidgetsBindingObserver {
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      widget.apiClient.onAppResumed();
    } else if (state == AppLifecycleState.paused || state == AppLifecycleState.hidden) {
      widget.apiClient.onAppPaused();
    }
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: widget.themeController,
      builder: (context, _) {
        return DynamicColorBuilder(
          builder: (lightDynamic, darkDynamic) {
            return AppScope(
              api: widget.apiClient,
              favorites: widget.favoritesStore,
              themeController: widget.themeController,
              updater: widget.appUpdater,
              child: MaterialApp(
                title: 'PKSTT Rzeszów',
                debugShowCheckedModeBanner: false,
                themeMode: widget.themeController.themeMode,
                theme: buildOneUiTheme(
                  brightness: Brightness.light,
                  dynamicScheme: lightDynamic,
                  useDynamicColor: widget.themeController.useDynamicColor,
                  customAccent: widget.themeController.customAccent,
                ),
                darkTheme: buildOneUiTheme(
                  brightness: Brightness.dark,
                  dynamicScheme: darkDynamic,
                  useDynamicColor: widget.themeController.useDynamicColor,
                  customAccent: widget.themeController.customAccent,
                ),
                home: const HomeScreen(),
              ),
            );
          },
        );
      },
    );
  }
}

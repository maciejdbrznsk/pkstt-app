import 'dart:async';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import '../app_scope.dart';
import '../models/transit_models.dart';
import '../services/api_client.dart';
import '../services/app_updater.dart';
import '../services/favorites_store.dart';
import '../services/map_tile_cache.dart';
import '../theme/one_ui_theme.dart';
import '../widgets/one_ui_widgets.dart';
import 'departures_screen.dart';
import 'live_map_screen.dart';
import 'route_direction_stop_screen.dart';
import 'routes_list_screen.dart';
import 'stop_bays_screen.dart';
import 'stops_browser_screen.dart';

/// Main One UI 9 home hub: compact action tiles (Stops, Lines, Map) and favorites below.
class HomeScreen extends StatefulWidget {
  const HomeScreen({super.key});

  @override
  State<HomeScreen> createState() => _HomeScreenState();
}

class _HomeScreenState extends State<HomeScreen> {
  List<RealtimeFeedStatus> _feeds = const [];
  int _alertCount = 0;
  bool _initialSyncTriggered = false;
  PksttApiClient? _api;

  @override
  void dispose() {
    _api?.resumeOnlineTick.removeListener(_onResumeOnline);
    super.dispose();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final api = AppScope.of(context).api;
    if (_api != api) {
      _api?.resumeOnlineTick.removeListener(_onResumeOnline);
      _api = api;
      _api!.resumeOnlineTick.addListener(_onResumeOnline);
    }
    if (!_initialSyncTriggered) {
      _initialSyncTriggered = true;
      _refreshMeta();
      WidgetsBinding.instance.addPostFrameCallback((_) {
        _checkAppUpdateOnStart();
      });
    }
  }

  Future<void> _checkAppUpdateOnStart() async {
    final updater = AppScope.of(context).updater;
    if (updater == null) return;
    final res = await updater.checkForUpdate();
    if (!mounted) return;
    if (res.status == AppUpdateCheckStatus.updateAvailable && res.release != null) {
      await _showUpdateDialog(res.release!, res.currentVersion, updater);
    }
  }

  Future<void> _showUpdateDialog(
    AppUpdateRelease release,
    AppVersionTag currentVersion,
    AppUpdater updater,
  ) async {
    final acted = await showDialog<bool>(
      context: context,
      builder: (ctx) => _AppUpdateDialog(
        release: release,
        currentVersion: currentVersion,
        updater: updater,
      ),
    );
    // Snooze if the user closed via X, back button, or barrier tap without choosing an action.
    if (acted != true) {
      await updater.remindLater();
    }
  }

  void _onResumeOnline() {
    if (mounted) {
      _refreshMeta();
    }
  }

  Future<void> _refreshMeta() async {
    final scope = AppScope.of(context);
    try {
      final results = await Future.wait([
        scope.api.syncStaticVersion(force: true),
        scope.api.fetchAlerts().catchError((_) => const <ServiceAlert>[]),
      ]);
      if (!mounted) return;
      final sync = results[0] as StaticSyncResult;
      final alerts = results[1] as List<ServiceAlert>;
      setState(() {
        _feeds = sync.online ? (sync.meta?.realtimeFeeds ?? const []) : const [];
        _alertCount = alerts.length;
      });
      if (sync.bundleDownloaded) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('Zaktualizowano pełny rozkład jazdy offline'),
            behavior: SnackBarBehavior.floating,
            duration: Duration(seconds: 3),
          ),
        );
      } else if (sync.updated) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('Zaktualizowano lokalny rozkład jazdy'),
            behavior: SnackBarBehavior.floating,
            duration: Duration(seconds: 3),
          ),
        );
      }
      if (sync.online && !scope.api.offlineScheduleStatus.value.ready) {
        unawaited(_warmFavoriteCaches(scope));
      }
    } catch (_) {
      if (!mounted) return;
    }
  }

  Future<void> _warmFavoriteCaches(AppScope scope) async {
    final groupIds = <String>{
      for (final fav in scope.favorites.items) fav.groupId,
    }.take(5);
    for (final gid in groupIds) {
      if (!mounted) return;
      try {
        await scope.api.fetchStopGroupDetail(gid);
      } catch (_) {}
    }
  }

  int get _totalVehicles => _feeds.fold<int>(0, (acc, f) => acc + f.vehicleCount);

  void _openThemeSettings(BuildContext context) {
    final scope = AppScope.of(context);
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      showDragHandle: true,
      builder: (ctx) => _ThemeSettingsSheet(
        controller: scope.themeController,
        api: scope.api,
        favorites: scope.favorites,
        updater: scope.updater,
        onSchedulesSynced: _refreshMeta,
        onUpdateAvailable: (release, current) {
          if (!mounted) return;
          _showUpdateDialog(release, current, scope.updater!);
        },
      ),
    );
  }

  Future<void> _openAlertsSheet(BuildContext context) async {
    final api = AppScope.of(context).api;
    final p = context.oneUi;
    showModalBottomSheet<void>(
      context: context,
      useSafeArea: true,
      showDragHandle: true,
      isScrollControlled: true,
      builder: (ctx) => ConstrainedBox(
        constraints: BoxConstraints(
          maxHeight: MediaQuery.sizeOf(ctx).height * 0.8,
        ),
        child: FutureBuilder<List<ServiceAlert>>(
          future: api.fetchAlerts(),
          builder: (ctx, snap) {
            return SafeArea(
              child: Padding(
                padding: const EdgeInsets.fromLTRB(20, 0, 20, 20),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Expanded(
                          child: Text(
                            'Komunikaty przewoźników',
                            style: TextStyle(fontSize: 20, fontWeight: FontWeight.w700, color: p.ink),
                          ),
                        ),
                        IconButton(
                          tooltip: 'Zamknij',
                          icon: Icon(Icons.close_rounded, color: p.ink),
                          onPressed: () => Navigator.of(ctx).pop(),
                        ),
                      ],
                    ),
                    const SizedBox(height: 8),
                  if (snap.connectionState == ConnectionState.waiting)
                    const Padding(
                      padding: EdgeInsets.symmetric(vertical: 28),
                      child: Center(child: CircularProgressIndicator()),
                    )
                  else if (snap.hasError)
                    OneUiStatusCard(
                      icon: Icons.cloud_off_rounded,
                      title: 'Nie udało się pobrać komunikatów',
                      message: snap.error.toString(),
                    )
                  else if ((snap.data ?? const []).isEmpty)
                    const OneUiStatusCard(
                      icon: Icons.check_circle_outline_rounded,
                      title: 'Brak aktywnych utrudnień',
                      message: 'Wszystkie linie MPK i PKS kursują bez zgłoszonych alertów.',
                    )
                  else
                    Flexible(
                      child: ListView.separated(
                        shrinkWrap: true,
                        itemCount: snap.data!.length,
                        separatorBuilder: (_, _) => const SizedBox(height: 10),
                        itemBuilder: (_, i) {
                          final al = snap.data![i];
                          return OneUiCard(
                            backgroundColor: p.cardAlt,
                            radius: 20,
                            padding: const EdgeInsets.all(14),
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                OperatorTag(operatorId: al.operatorId),
                                const SizedBox(height: 6),
                                Text(
                                  al.header,
                                  style: TextStyle(fontWeight: FontWeight.w700, color: p.ink),
                                ),
                                if (al.description.isNotEmpty) ...[
                                  const SizedBox(height: 4),
                                  Text(
                                    al.description,
                                    style: TextStyle(fontSize: 13, color: p.inkSecondary),
                                  ),
                                ],
                              ],
                            ),
                          );
                        },
                      ),
                    ),
                ],
              ),
            ),
            );
          },
        ),
      ),
    );
  }

  void _openFavorite(BuildContext context, FavoriteStop fav) {
    if (fav.isSpecificBay) {
      Navigator.of(context).push(
        MaterialPageRoute(
          builder: (_) => DeparturesScreen(
            groupId: fav.groupId,
            title: fav.title,
            bayId: fav.bayId,
            subtitle: fav.subtitle,
            stopIds: fav.stopIds,
            operators: fav.operators,
          ),
        ),
      );
      return;
    }
    Navigator.of(context).push(
      MaterialPageRoute(
        builder: (_) => StopBaysScreen(
          groupId: fav.groupId,
          initialName: fav.title,
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final p = context.oneUi;
    final scope = AppScope.of(context);
    final favorites = scope.favorites;
    final updater = scope.updater;

    return OneUiScaffold(
      title: 'PKSTT Rzeszów',
      showBackButton: false,
      expandedHeight: 136,
      onRefresh: _refreshMeta,
      actions: [
        IconButton(
          onPressed: () => _openAlertsSheet(context),
          tooltip: 'Komunikaty',
          icon: Badge(
            isLabelVisible: _alertCount > 0,
            label: Text('$_alertCount'),
            backgroundColor: p.dangerRed,
            child: Icon(Icons.notifications_none_rounded, color: p.ink),
          ),
        ),
        IconButton(
          onPressed: () => _openThemeSettings(context),
          tooltip: 'Ustawienia',
          icon: Icon(Icons.settings_outlined, color: p.ink),
        ),
      ],
      slivers: [
        if (updater != null)
          SliverToBoxAdapter(
            child: _UpdateDownloadBanner(updater: updater),
          ),
        SliverPadding(
          padding: const EdgeInsets.symmetric(horizontal: 16),
          sliver: SliverList(
            delegate: SliverChildListDelegate([
              _HomeHubTile(
                icon: Icons.departure_board_rounded,
                iconBg: p.accentSoft,
                iconColor: p.accent,
                title: 'Rozkład jazdy przystanku',
                onTap: () => Navigator.of(context).push(
                  MaterialPageRoute(builder: (_) => const StopsBrowserScreen()),
                ),
              ),
              const SizedBox(height: 12),
              _HomeHubTile(
                icon: Icons.route_rounded,
                iconBg: p.ztmSoft,
                iconColor: p.ztmOrange,
                title: 'Rozkład jazdy linii',
                onTap: () => Navigator.of(context).push(
                  MaterialPageRoute(builder: (_) => const RoutesListScreen()),
                ),
              ),
              const SizedBox(height: 12),
              _HomeHubTile(
                icon: Icons.map_rounded,
                iconBg: p.liveGreenSoft,
                iconColor: p.liveGreen,
                title: 'Mapa na żywo',
                trailingPill: _totalVehicles > 0 ? '$_totalVehicles na żywo' : null,
                trailingColor: p.liveGreen,
                onTap: () => Navigator.of(context).push(
                  MaterialPageRoute(builder: (_) => const LiveMapScreen()),
                ),
              ),
            ]),
          ),
        ),
        SliverToBoxAdapter(
          child: OneUiSectionLabel(
            'ULUBIONE PRZYSTANKI',
            trailing: TextButton.icon(
              onPressed: () => Navigator.of(context).push(
                MaterialPageRoute(builder: (_) => const StopsBrowserScreen()),
              ),
              icon: Icon(Icons.add_rounded, size: 18, color: p.accent),
              label: Text(
                'Dodaj',
                style: TextStyle(fontWeight: FontWeight.w700, color: p.accent),
              ),
            ),
          ),
        ),
        SliverPadding(
          padding: const EdgeInsets.symmetric(horizontal: 16),
          sliver: SliverToBoxAdapter(
            child: ListenableBuilder(
              listenable: favorites,
              builder: (context, _) {
                final items = favorites.items;
                if (items.isEmpty) {
                  return OneUiStatusCard(
                    icon: Icons.star_border_rounded,
                    title: 'Brak ulubionych przystanków',
                    message:
                        'Otwórz „Rozkład jazdy przystanku” i przypnij przystanek lub konkretny słupek gwiazdką.',
                    actionLabel: 'Przeglądaj przystanki',
                    onAction: () => Navigator.of(context).push(
                      MaterialPageRoute(builder: (_) => const StopsBrowserScreen()),
                    ),
                  );
                }

                return OneUiCard(
                  padding: EdgeInsets.zero,
                  child: Column(
                    children: [
                      for (var i = 0; i < items.length; i++) ...[
                        _FavoriteRow(
                          item: items[i],
                          onTap: () => _openFavorite(context, items[i]),
                          onRemove: () => favorites.removeByKey(items[i].key),
                        ),
                        if (i < items.length - 1)
                          Divider(
                            height: 1,
                            indent: 18,
                            endIndent: 18,
                            color: p.divider,
                          ),
                      ],
                    ],
                  ),
                );
              },
            ),
          ),
        ),
        SliverToBoxAdapter(
          child: OneUiSectionLabel(
            'ULUBIONE LINIE',
            trailing: TextButton.icon(
              onPressed: () => Navigator.of(context).push(
                MaterialPageRoute(builder: (_) => const RoutesListScreen()),
              ),
              icon: Icon(Icons.add_rounded, size: 18, color: p.accent),
              label: Text(
                'Dodaj',
                style: TextStyle(fontWeight: FontWeight.w700, color: p.accent),
              ),
            ),
          ),
        ),
        SliverPadding(
          padding: const EdgeInsets.symmetric(horizontal: 16),
          sliver: SliverToBoxAdapter(
            child: ListenableBuilder(
              listenable: favorites,
              builder: (context, _) {
                final favRoutes = favorites.routes;
                if (favRoutes.isEmpty) {
                  return OneUiCard(
                    onTap: () => Navigator.of(context).push(
                      MaterialPageRoute(builder: (_) => const RoutesListScreen()),
                    ),
                    padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 14),
                    child: Row(
                      children: [
                        Icon(Icons.star_border_rounded, size: 22, color: p.inkSecondary),
                        const SizedBox(width: 12),
                        Expanded(
                          child: Text(
                            'Brak ulubionych linii — otwórz linię i przypnij ją gwiazdką.',
                            style: TextStyle(fontSize: 13.5, color: p.inkSecondary),
                          ),
                        ),
                        Icon(Icons.chevron_right_rounded, color: p.inkSecondary),
                      ],
                    ),
                  );
                }

                return OneUiCard(
                  padding: EdgeInsets.zero,
                  child: Column(
                    children: [
                      for (var i = 0; i < favRoutes.length; i++) ...[
                        _FavoriteRouteRow(
                          item: favRoutes[i],
                          onTap: () => Navigator.of(context).push(
                            MaterialPageRoute(
                              builder: (_) => RouteDirectionStopScreen(
                                route: favRoutes[i].toRouteSummary(),
                              ),
                            ),
                          ),
                          onRemove: () => favorites.removeRouteById(favRoutes[i].routeId),
                        ),
                        if (i < favRoutes.length - 1)
                          Divider(
                            height: 1,
                            indent: 18,
                            endIndent: 18,
                            color: p.divider,
                          ),
                      ],
                    ],
                  ),
                );
              },
            ),
          ),
        ),
      ],
    );
  }
}

class _HomeHubTile extends StatelessWidget {
  const _HomeHubTile({
    required this.icon,
    required this.iconBg,
    required this.iconColor,
    required this.title,
    this.trailingPill,
    this.trailingColor,
    required this.onTap,
  });

  final IconData icon;
  final Color iconBg;
  final Color iconColor;
  final String title;
  final String? trailingPill;
  final Color? trailingColor;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final p = context.oneUi;
    return OneUiCard(
      onTap: onTap,
      padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 18),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.center,
        children: [
          Container(
            width: 52,
            height: 52,
            decoration: BoxDecoration(
              color: iconBg,
              borderRadius: BorderRadius.circular(18),
            ),
            child: Icon(icon, size: 28, color: iconColor),
          ),
          const SizedBox(width: 16),
          Expanded(
            child: Text(
              title,
              style: TextStyle(
                fontSize: 19.5,
                fontWeight: FontWeight.w700,
                letterSpacing: -0.3,
                color: p.ink,
              ),
            ),
          ),
          if (trailingPill != null && trailingColor != null) ...[
            const SizedBox(width: 8),
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
              decoration: BoxDecoration(
                color: trailingColor!.withValues(alpha: 0.14),
                borderRadius: BorderRadius.circular(12),
              ),
              child: Text(
                trailingPill!,
                style: TextStyle(
                  fontSize: 12,
                  fontWeight: FontWeight.w800,
                  color: trailingColor,
                ),
              ),
            ),
          ],
          const SizedBox(width: 6),
          Icon(Icons.chevron_right_rounded, color: p.inkSecondary),
        ],
      ),
    );
  }
}

class _FavoriteRow extends StatelessWidget {
  const _FavoriteRow({
    required this.item,
    required this.onTap,
    required this.onRemove,
  });

  final FavoriteStop item;
  final VoidCallback onTap;
  final VoidCallback onRemove;

  @override
  Widget build(BuildContext context) {
    final p = context.oneUi;
    return InkWell(
      onTap: onTap,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(18, 12, 8, 12),
        child: Row(
          children: [
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    item.title,
                    style: TextStyle(
                      fontSize: 16,
                      fontWeight: FontWeight.w700,
                      color: p.ink,
                    ),
                  ),
                  if (item.subtitle.isNotEmpty) ...[
                    const SizedBox(height: 2),
                    Text(
                      item.subtitle,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(fontSize: 12.5, color: p.inkSecondary),
                    ),
                  ],
                ],
              ),
            ),
            const SizedBox(width: 8),
            for (final op in item.operators) ...[
              OperatorTag(operatorId: op),
              const SizedBox(width: 5),
            ],
            IconButton(
              icon: Icon(Icons.star_rounded, color: p.warnAmber, size: 22),
              tooltip: 'Usuń z ulubionych',
              onPressed: onRemove,
            ),
          ],
        ),
      ),
    );
  }
}

class _FavoriteRouteRow extends StatelessWidget {
  const _FavoriteRouteRow({
    required this.item,
    required this.onTap,
    required this.onRemove,
  });

  final FavoriteRoute item;
  final VoidCallback onTap;
  final VoidCallback onRemove;

  @override
  Widget build(BuildContext context) {
    final p = context.oneUi;
    return InkWell(
      onTap: onTap,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(18, 11, 8, 11),
        child: Row(
          children: [
            LineBadge(
              shortName: item.shortName,
              operatorId: item.operatorId,
              compact: true,
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    'Linia ${item.shortName}',
                    style: TextStyle(
                      fontSize: 15.5,
                      fontWeight: FontWeight.w700,
                      color: p.ink,
                    ),
                  ),
                  if (item.longName.isNotEmpty) ...[
                    const SizedBox(height: 1),
                    Text(
                      item.longName,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(fontSize: 12.5, color: p.inkSecondary),
                    ),
                  ],
                ],
              ),
            ),
            const SizedBox(width: 8),
            OperatorTag(operatorId: item.operatorId, routeShortName: item.shortName),
            const SizedBox(width: 4),
            IconButton(
              icon: Icon(Icons.star_rounded, color: p.warnAmber, size: 22),
              tooltip: 'Usuń linię z ulubionych',
              onPressed: onRemove,
            ),
          ],
        ),
      ),
    );
  }
}

class _BusDetailSwitchRow extends StatelessWidget {
  const _BusDetailSwitchRow({
    required this.label,
    required this.value,
    required this.onChanged,
  });

  final String label;
  final bool value;
  final ValueChanged<bool> onChanged;

  @override
  Widget build(BuildContext context) {
    final p = context.oneUi;
    return SwitchListTile.adaptive(
      dense: true,
      visualDensity: VisualDensity.compact,
      contentPadding: const EdgeInsets.only(left: 8),
      activeTrackColor: p.accent,
      value: value,
      onChanged: onChanged,
      title: Text(
        label,
        style: TextStyle(fontSize: 14, fontWeight: FontWeight.w500, color: p.ink),
      ),
    );
  }
}

class _ThemeSettingsSheet extends StatefulWidget {
  const _ThemeSettingsSheet({
    required this.controller,
    required this.api,
    required this.favorites,
    required this.onSchedulesSynced,
    this.updater,
    this.onUpdateAvailable,
  });

  final ThemeController controller;
  final PksttApiClient api;
  final FavoritesStore favorites;
  final Future<void> Function() onSchedulesSynced;
  final AppUpdater? updater;
  final void Function(AppUpdateRelease release, AppVersionTag current)? onUpdateAvailable;

  @override
  State<_ThemeSettingsSheet> createState() => _ThemeSettingsSheetState();
}

class _ThemeSettingsSheetState extends State<_ThemeSettingsSheet> {
  int _scheduleBytes = 0;
  int _tileBytes = 0;
  bool _loadingSizes = true;
  bool _checkingUpdate = false;
  bool _clearingCache = false;
  String? _statusMessage;

  @override
  void initState() {
    super.initState();
    _loadCacheSizes();
  }

  Future<void> _loadCacheSizes() async {
    final results = await Future.wait([
      widget.api.getScheduleCacheBytes(),
      MapTileCache.totalBytes(),
    ]);
    if (!mounted) return;
    setState(() {
      _scheduleBytes = results[0];
      _tileBytes = results[1];
      _loadingSizes = false;
    });
  }

  Future<void> _checkScheduleUpdate() async {
    if (_checkingUpdate || _clearingCache) return;
    setState(() {
      _checkingUpdate = true;
      _statusMessage = null;
    });
    final res = await widget.api.syncStaticVersion(force: true);
    if (res.updated) {
      await Future.wait([
        widget.api.fetchAllStopGroups().catchError((_) => const <StopGroup>[]),
        widget.api.fetchRoutes().catchError((_) => const <RouteSummary>[]),
      ]);
      await widget.onSchedulesSynced();
    }
    await _loadCacheSizes();
    if (!mounted) return;
    setState(() {
      _checkingUpdate = false;
      _statusMessage = !res.online
          ? 'Brak połączenia z serwerem — używane są zapisane rozkłady.'
          : res.updated
              ? 'Pobrano zaktualizowany rozkład jazdy.'
              : 'Lokalny rozkład jazdy jest już aktualny.';
    });
  }

  Future<void> _clearAllCaches() async {
    if (_checkingUpdate || _clearingCache) return;
    setState(() {
      _clearingCache = true;
      _statusMessage = null;
    });
    await Future.wait([
      widget.api.clearScheduleCache(),
      MapTileCache.clearCache(),
    ]);
    await _loadCacheSizes();
    if (!mounted) return;
    setState(() {
      _clearingCache = false;
      _statusMessage = 'Wyczyszczono zapisane rozkłady oraz cache mapy.';
    });
  }

  Future<void> _clearMapCacheOnly() async {
    if (_checkingUpdate || _clearingCache) return;
    setState(() {
      _clearingCache = true;
      _statusMessage = null;
    });
    await MapTileCache.clearCache();
    await _loadCacheSizes();
    if (!mounted) return;
    setState(() {
      _clearingCache = false;
      _statusMessage = 'Wyczyszczono pamięć podręczną mapy OpenStreetMap.';
    });
  }

  @override
  Widget build(BuildContext context) {
    final controller = widget.controller;
    return ListenableBuilder(
      listenable: controller,
      builder: (ctx, _) {
        final p = ctx.oneUi;
        final maxSheetHeight = MediaQuery.sizeOf(ctx).height * 0.84;
        final selectedAccent = kOneUiAccentPresets.firstWhere(
          (preset) => preset.color.toARGB32() == controller.customAccent.toARGB32(),
          orElse: () => kOneUiAccentPresets.first,
        );

        return ConstrainedBox(
          constraints: BoxConstraints(maxHeight: maxSheetHeight),
          child: SafeArea(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Padding(
                  padding: const EdgeInsets.fromLTRB(20, 0, 12, 6),
                  child: Row(
                    children: [
                      Expanded(
                        child: Text(
                          'Ustawienia',
                          style: TextStyle(
                            fontSize: 20,
                            fontWeight: FontWeight.w700,
                            color: p.ink,
                          ),
                        ),
                      ),
                      IconButton(
                        tooltip: 'Zamknij ustawienia',
                        onPressed: () => Navigator.of(ctx).pop(),
                        icon: Icon(Icons.close_rounded, color: p.ink),
                      ),
                    ],
                  ),
                ),
                Flexible(
                  child: SingleChildScrollView(
                    padding: const EdgeInsets.fromLTRB(20, 4, 20, 20),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        OneUiSegmentedPills<ThemeMode>(
                          selected: controller.themeMode,
                          onSelected: controller.setThemeMode,
                          options: const [
                            (ThemeMode.system, 'System', null),
                            (ThemeMode.light, 'Jasny', null),
                            (ThemeMode.dark, 'AMOLED', null),
                          ],
                        ),
                        const SizedBox(height: 14),
                        OneUiCard(
                          backgroundColor: p.cardAlt,
                          padding: const EdgeInsets.fromLTRB(16, 8, 16, 12),
                          radius: 20,
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              SwitchListTile.adaptive(
                                value: controller.useDynamicColor,
                                onChanged: controller.setUseDynamicColor,
                                contentPadding: EdgeInsets.zero,
                                activeTrackColor: p.accent,
                                title: Text(
                                  'Kolorystyka dynamiczna',
                                  style: TextStyle(fontWeight: FontWeight.w600, color: p.ink),
                                ),
                                subtitle: Text(
                                  'Dopasuj akcent do tapety Androida 13+',
                                  style: TextStyle(fontSize: 12.5, color: p.inkSecondary),
                                ),
                              ),
                              if (!controller.useDynamicColor) ...[
                                Divider(height: 12, color: p.divider),
                                Row(
                                  children: [
                                    Expanded(
                                      child: Text(
                                        'Kolor wiodący',
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: TextStyle(
                                          fontSize: 13.5,
                                          fontWeight: FontWeight.w600,
                                          color: p.ink,
                                        ),
                                      ),
                                    ),
                                    const SizedBox(width: 8),
                                    Flexible(
                                      child: Text(
                                        selectedAccent.name,
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        textAlign: TextAlign.end,
                                        style: TextStyle(
                                          fontSize: 12.5,
                                          fontWeight: FontWeight.w600,
                                          color: p.accent,
                                        ),
                                      ),
                                    ),
                                  ],
                                ),
                                const SizedBox(height: 10),
                                Wrap(
                                  spacing: 10,
                                  runSpacing: 10,
                                  children: [
                                    for (final preset in kOneUiAccentPresets)
                                      _AccentColorSwatch(
                                        color: preset.color,
                                        label: preset.name,
                                        selected: preset.color.toARGB32() ==
                                            controller.customAccent.toARGB32(),
                                        onTap: () => controller.setCustomAccent(preset.color),
                                      ),
                                  ],
                                ),
                              ],
                            ],
                          ),
                        ),
                        const SizedBox(height: 12),
                        OneUiCard(
                          backgroundColor: p.cardAlt,
                          padding: const EdgeInsets.fromLTRB(16, 8, 16, 10),
                          radius: 20,
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              SwitchListTile.adaptive(
                                value: controller.showAdvancedBusInfo,
                                onChanged: controller.setShowAdvancedBusInfo,
                                contentPadding: EdgeInsets.zero,
                                activeTrackColor: p.accent,
                                title: Text(
                                  'Pokaż zaawansowane informacje o autobusie',
                                  style: TextStyle(fontWeight: FontWeight.w600, color: p.ink),
                                ),
                                subtitle: Text(
                                  'Domyślnie ukryte dla czystego widoku trasy',
                                  style: TextStyle(fontSize: 12.5, color: p.inkSecondary),
                                ),
                              ),
                              if (controller.showAdvancedBusInfo) ...[
                                Divider(height: 10, color: p.divider),
                                _BusDetailSwitchRow(
                                  label: 'Numer pojazdu',
                                  value: controller.showBusNumber,
                                  onChanged: controller.setShowBusNumber,
                                ),
                                _BusDetailSwitchRow(
                                  label: 'Rejestracja',
                                  value: controller.showBusPlate,
                                  onChanged: controller.setShowBusPlate,
                                ),
                                _BusDetailSwitchRow(
                                  label: 'Brygada',
                                  value: controller.showBusBrigade,
                                  onChanged: controller.setShowBusBrigade,
                                ),
                                _BusDetailSwitchRow(
                                  label: 'Niskopodłogowy',
                                  value: controller.showBusLowFloor,
                                  onChanged: controller.setShowBusLowFloor,
                                ),
                                Padding(
                                  padding: const EdgeInsets.only(top: 4, bottom: 2),
                                  child: Text(
                                    'Model pojazdu nie jest udostępniany w danych ZTM / PKS.',
                                    style: TextStyle(fontSize: 11.5, color: p.inkSecondary),
                                  ),
                                ),
                              ],
                            ],
                          ),
                        ),
                        const SizedBox(height: 12),
                        _OfflineSettingsCard(
                          api: widget.api,
                          scheduleBytes: _scheduleBytes,
                          tileBytes: _tileBytes,
                          loadingSizes: _loadingSizes,
                          checkingUpdate: _checkingUpdate,
                          clearingCache: _clearingCache,
                          statusMessage: _statusMessage,
                          onCheckUpdate: _checkScheduleUpdate,
                          onClearMapCache: _clearMapCacheOnly,
                          onClearAll: _clearAllCaches,
                        ),
                        const SizedBox(height: 12),
                        _FavoritesBackupCard(favorites: widget.favorites),
                        if (widget.updater != null) ...[
                          const SizedBox(height: 12),
                          _AppUpdatesSettingsCard(
                            updater: widget.updater!,
                            onUpdateAvailable: (release, current) {
                              Navigator.of(ctx).pop();
                              widget.onUpdateAvailable?.call(release, current);
                            },
                          ),
                        ],
                      ],
                    ),
                  ),
                ),
              ],
            ),
          ),
        );
      },
    );
  }
}

class _AccentColorSwatch extends StatelessWidget {
  const _AccentColorSwatch({
    required this.color,
    required this.label,
    required this.selected,
    required this.onTap,
  });

  final Color color;
  final String label;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final p = context.oneUi;
    final checkColor = ThemeData.estimateBrightnessForColor(color) == Brightness.dark
        ? Colors.white
        : Colors.black;

    return Tooltip(
      message: label,
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(999),
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 160),
          width: 36,
          height: 36,
          padding: const EdgeInsets.all(2.5),
          decoration: BoxDecoration(
            shape: BoxShape.circle,
            border: Border.all(
              color: selected ? p.ink : Colors.transparent,
              width: 2,
            ),
          ),
          child: DecoratedBox(
            decoration: BoxDecoration(
              color: color,
              shape: BoxShape.circle,
            ),
            child: selected
                ? Icon(Icons.check_rounded, size: 18, color: checkColor)
                : null,
          ),
        ),
      ),
    );
  }
}

class _OfflineSettingsCard extends StatelessWidget {
  const _OfflineSettingsCard({
    required this.api,
    required this.scheduleBytes,
    required this.tileBytes,
    required this.loadingSizes,
    required this.checkingUpdate,
    required this.clearingCache,
    required this.statusMessage,
    required this.onCheckUpdate,
    required this.onClearMapCache,
    required this.onClearAll,
  });

  final PksttApiClient api;
  final int scheduleBytes;
  final int tileBytes;
  final bool loadingSizes;
  final bool checkingUpdate;
  final bool clearingCache;
  final String? statusMessage;
  final VoidCallback onCheckUpdate;
  final VoidCallback onClearMapCache;
  final VoidCallback onClearAll;

  @override
  Widget build(BuildContext context) {
    final p = context.oneUi;

    return OneUiCard(
      backgroundColor: p.cardAlt,
      padding: const EdgeInsets.fromLTRB(16, 14, 16, 14),
      radius: 20,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  'Rozkład offline i cache mapy',
                  style: TextStyle(fontWeight: FontWeight.w600, fontSize: 15, color: p.ink),
                ),
              ),
              ValueListenableBuilder<bool>(
                valueListenable: api.isOffline,
                builder: (context, offline, _) {
                  final badgeColor = offline ? p.warnAmber : p.liveGreen;
                  return Container(
                    padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 3),
                    decoration: BoxDecoration(
                      color: badgeColor.withValues(alpha: 0.16),
                      borderRadius: BorderRadius.circular(999),
                    ),
                    child: Text(
                      offline ? 'Offline' : 'Online',
                      style: TextStyle(
                        fontSize: 11.5,
                        fontWeight: FontWeight.w700,
                        color: badgeColor,
                      ),
                    ),
                  );
                },
              ),
            ],
          ),
          const SizedBox(height: 6),
          ValueListenableBuilder<OfflineScheduleStatus>(
            valueListenable: api.offlineScheduleStatus,
            builder: (context, bundle, _) {
              final text = bundle.downloading
                  ? 'Pobieranie pełnego rozkładu jazdy offline…'
                  : bundle.ready
                      ? 'Pełny rozkład offline: ${bundle.stopGroupsCount} przystanków · ${bundle.routesCount} linii'
                      : bundle.unsupportedByBackend
                          ? 'Podstawowa pamięć podręczna rozkładów (zaktualizuj backend dla pełnego offline)'
                          : 'Baza offline zostanie pobrana po połączeniu z serwerem.';
              return Padding(
                padding: const EdgeInsets.only(bottom: 4),
                child: Text(
                  text,
                  style: TextStyle(
                    fontSize: 12.5,
                    fontWeight: FontWeight.w600,
                    color: bundle.ready ? p.liveGreen : p.inkSecondary,
                  ),
                ),
              );
            },
          ),
          ValueListenableBuilder<List<StaticFeedStatus>>(
            valueListenable: api.staticFeeds,
            builder: (context, feeds, _) {
              if (feeds.isEmpty) {
                return Text(
                  'Wersja rozkładu zostanie sprawdzona przy najbliższym połączeniu.',
                  style: TextStyle(fontSize: 12.5, color: p.inkSecondary),
                );
              }
              return Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  for (final f in feeds)
                    Padding(
                      padding: const EdgeInsets.only(bottom: 2),
                      child: Text(
                        _formatFeedLine(f),
                        style: TextStyle(fontSize: 12.5, color: p.inkSecondary),
                      ),
                    ),
                ],
              );
            },
          ),
          const SizedBox(height: 6),
          Text(
            loadingSizes
                ? 'Obliczanie rozmiaru pamięci…'
                : 'Rozkład offline: ${_formatCacheBytes(scheduleBytes)} · Cache mapy: ${_formatCacheBytes(tileBytes)}',
            style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600, color: p.ink),
          ),
          if (statusMessage != null) ...[
            const SizedBox(height: 6),
            Text(
              statusMessage!,
              style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600, color: p.accent),
            ),
          ],
          const SizedBox(height: 12),
          SizedBox(
            width: double.infinity,
            child: OutlinedButton.icon(
              onPressed: checkingUpdate || clearingCache ? null : onCheckUpdate,
              icon: checkingUpdate
                  ? SizedBox(
                      width: 16,
                      height: 16,
                      child: CircularProgressIndicator(strokeWidth: 2, color: p.accent),
                    )
                  : const Icon(Icons.sync_rounded, size: 18),
              label: const Text(
                'Sprawdź aktualizację rozkładu',
                style: TextStyle(fontWeight: FontWeight.w700, fontSize: 13.5),
              ),
              style: OutlinedButton.styleFrom(
                foregroundColor: p.accent,
                side: BorderSide(color: p.accent.withValues(alpha: 0.35)),
                shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
                padding: const EdgeInsets.symmetric(vertical: 10),
              ),
            ),
          ),
          const SizedBox(height: 6),
          SizedBox(
            width: double.infinity,
            child: TextButton.icon(
              onPressed: checkingUpdate || clearingCache ? null : onClearMapCache,
              icon: Icon(Icons.map_outlined, size: 17, color: p.inkSecondary),
              label: Text(
                'Wyczyść cache mapy',
                style: TextStyle(
                  fontWeight: FontWeight.w600,
                  fontSize: 13,
                  color: p.inkSecondary,
                ),
              ),
              style: TextButton.styleFrom(
                shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
                padding: const EdgeInsets.symmetric(vertical: 6),
              ),
            ),
          ),
          SizedBox(
            width: double.infinity,
            child: TextButton.icon(
              onPressed: checkingUpdate || clearingCache ? null : onClearAll,
              icon: clearingCache
                  ? SizedBox(
                      width: 16,
                      height: 16,
                      child: CircularProgressIndicator(strokeWidth: 2, color: p.dangerRed),
                    )
                  : Icon(Icons.delete_outline_rounded, size: 18, color: p.dangerRed),
              label: Text(
                'Wyczyść mapę i bazę rozkładów',
                style: TextStyle(
                  fontWeight: FontWeight.w600,
                  fontSize: 13,
                  color: p.dangerRed,
                ),
              ),
              style: TextButton.styleFrom(
                shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
                padding: const EdgeInsets.symmetric(vertical: 6),
              ),
            ),
          ),
        ],
      ),
    );
  }

  String _formatFeedLine(StaticFeedStatus feed) {
    final name = feed.feed.toUpperCase();
    final ver = feed.feedVersion.isNotEmpty ? 'wersja ${feed.feedVersion}' : 'brak wersji';
    final range = (feed.startDate != null &&
            feed.endDate != null &&
            feed.startDate!.isNotEmpty &&
            feed.endDate!.isNotEmpty)
        ? ' (${feed.startDate}–${feed.endDate})'
        : '';
    return '$name: $ver$range';
  }
}

String _formatCacheBytes(int bytes) {
  if (bytes <= 0) return '0 B';
  if (bytes < 1024) return '$bytes B';
  final kb = bytes / 1024.0;
  if (kb < 1024) return '${kb.toStringAsFixed(1)} KB';
  final mb = kb / 1024.0;
  return '${mb.toStringAsFixed(1)} MB';
}

class _UpdateDownloadBanner extends StatelessWidget {
  const _UpdateDownloadBanner({required this.updater});

  final AppUpdater updater;

  @override
  Widget build(BuildContext context) {
    final p = context.oneUi;
    return ValueListenableBuilder<AppUpdateDownloadState>(
      valueListenable: updater.downloadState,
      builder: (context, st, _) {
        if (st.phase == UpdateDownloadPhase.idle ||
            st.phase == UpdateDownloadPhase.launchedInstaller) {
          return const SizedBox.shrink();
        }
        final isError = st.phase == UpdateDownloadPhase.error;
        final needsPerm = st.phase == UpdateDownloadPhase.needsPermission;
        final bg = isError
            ? p.dangerSoft
            : (needsPerm ? p.warnAmber.withValues(alpha: 0.16) : p.accentSoft);
        final fg = isError ? p.dangerRed : (needsPerm ? p.warnAmber : p.accent);
        final pct = (st.progress * 100).round();

        return Padding(
          padding: const EdgeInsets.fromLTRB(16, 4, 16, 10),
          child: OneUiCard(
            backgroundColor: bg,
            borderColor: fg.withValues(alpha: 0.35),
            padding: const EdgeInsets.fromLTRB(14, 12, 14, 12),
            radius: 20,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Icon(
                      isError
                          ? Icons.error_outline_rounded
                          : (needsPerm ? Icons.security_update_warning_rounded : Icons.downloading_rounded),
                      size: 18,
                      color: fg,
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        isError
                            ? (st.errorMessage ?? 'Błąd aktualizacji')
                            : needsPerm
                                ? 'Zezwól na instalację z tego źródła w ustawieniach, a następnie zainstaluj aktualizację.'
                                : st.totalBytes > 0
                                    ? 'Pobieranie aktualizacji… $pct% (${_formatCacheBytes(st.receivedBytes)} / ${_formatCacheBytes(st.totalBytes)})'
                                    : 'Pobieranie aktualizacji w tle…',
                        style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600, color: p.ink),
                      ),
                    ),
                    if (needsPerm)
                      TextButton(
                        onPressed: updater.retryInstallDownloadedApk,
                        child: Text(
                          'Zainstaluj',
                          style: TextStyle(fontWeight: FontWeight.w800, color: p.accent),
                        ),
                      ),
                  ],
                ),
                if (st.phase == UpdateDownloadPhase.downloading) ...[
                  const SizedBox(height: 8),
                  ClipRRect(
                    borderRadius: BorderRadius.circular(999),
                    child: LinearProgressIndicator(
                      value: st.totalBytes > 0 ? st.progress : null,
                      minHeight: 5,
                      color: p.accent,
                      backgroundColor: p.card,
                    ),
                  ),
                ],
              ],
            ),
          ),
        );
      },
    );
  }
}

class _AppUpdateDialog extends StatelessWidget {
  const _AppUpdateDialog({
    required this.release,
    required this.currentVersion,
    required this.updater,
  });

  final AppUpdateRelease release;
  final AppVersionTag currentVersion;
  final AppUpdater updater;

  @override
  Widget build(BuildContext context) {
    final p = context.oneUi;
    final hasApk = release.apkDownloadUrl != null && release.apkDownloadUrl!.isNotEmpty;

    return Dialog(
      backgroundColor: p.card,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(26)),
      child: ConstrainedBox(
        constraints: BoxConstraints(
          maxWidth: 400,
          maxHeight: MediaQuery.sizeOf(context).height * 0.78,
        ),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(20, 20, 20, 16),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Container(
                    padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                    decoration: BoxDecoration(
                      color: p.accentSoft,
                      borderRadius: BorderRadius.circular(10),
                    ),
                    child: Text(
                      'NOWA WERSJA',
                      style: TextStyle(
                        fontSize: 11,
                        fontWeight: FontWeight.w800,
                        color: p.accent,
                      ),
                    ),
                  ),
                  const Spacer(),
                  IconButton(
                    tooltip: 'Zamknij',
                    visualDensity: VisualDensity.compact,
                    onPressed: () => Navigator.of(context).pop(),
                    icon: Icon(Icons.close_rounded, color: p.inkSecondary),
                  ),
                ],
              ),
              const SizedBox(height: 6),
              Text(
                'Aktualizacja ${release.displayVersion}',
                style: TextStyle(fontSize: 20, fontWeight: FontWeight.w800, color: p.ink),
              ),
              const SizedBox(height: 3),
              Text(
                'Zainstalowana wersja: ${currentVersion.displayVersion} · Twoje ulubione przystanki i linie zostaną zachowane.',
                style: TextStyle(fontSize: 12.5, color: p.inkSecondary),
              ),
              if (release.notes.isNotEmpty) ...[
                const SizedBox(height: 12),
                Flexible(
                  child: Container(
                    width: double.infinity,
                    padding: const EdgeInsets.all(12),
                    decoration: BoxDecoration(
                      color: p.cardAlt,
                      borderRadius: BorderRadius.circular(16),
                      border: Border.all(color: p.divider),
                    ),
                    child: SingleChildScrollView(
                      child: Text(
                        release.notes,
                        style: TextStyle(fontSize: 13, color: p.ink, height: 1.35),
                      ),
                    ),
                  ),
                ),
              ],
              const SizedBox(height: 14),
              if (updater.isIos) ...[
                Text(
                  'Na iPhone aktualizację zainstalujesz przez SideStore lub AltStore:',
                  style: TextStyle(fontSize: 12.5, color: p.inkSecondary),
                ),
                const SizedBox(height: 8),
                SizedBox(
                  width: double.infinity,
                  child: FilledButton.icon(
                    onPressed: () async {
                      final nav = Navigator.of(context);
                      final launched = await updater.openSideStoreSource();
                      if (!launched) {
                        await updater.openUrl(release.htmlUrl);
                      }
                      nav.pop(true);
                    },
                    icon: const Icon(Icons.system_update_rounded, size: 18),
                    label: const Text(
                      'Aktualizuj w SideStore',
                      style: TextStyle(fontWeight: FontWeight.w700),
                    ),
                    style: FilledButton.styleFrom(
                      backgroundColor: p.accent,
                      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
                      padding: const EdgeInsets.symmetric(vertical: 12),
                    ),
                  ),
                ),
                const SizedBox(height: 6),
                Row(
                  children: [
                    Expanded(
                      child: OutlinedButton(
                        onPressed: () async {
                          final nav = Navigator.of(context);
                          final launched = await updater.openAltStoreSource();
                          if (!launched) {
                            await updater.openUrl(release.htmlUrl);
                          }
                          nav.pop(true);
                        },
                        style: OutlinedButton.styleFrom(
                          foregroundColor: p.accent,
                          side: BorderSide(color: p.accent.withValues(alpha: 0.35)),
                          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
                        ),
                        child: const Text('AltStore', style: TextStyle(fontWeight: FontWeight.w700)),
                      ),
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: OutlinedButton(
                        onPressed: () async {
                          final nav = Navigator.of(context);
                          await updater.openUrl(release.ipaDownloadUrl ?? release.htmlUrl);
                          nav.pop(true);
                        },
                        style: OutlinedButton.styleFrom(
                          foregroundColor: p.ink,
                          side: BorderSide(color: p.divider),
                          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
                        ),
                        child: const Text('Pobierz IPA', style: TextStyle(fontWeight: FontWeight.w600)),
                      ),
                    ),
                  ],
                ),
              ] else ...[
                SizedBox(
                  width: double.infinity,
                  child: FilledButton.icon(
                    onPressed: () {
                      Navigator.of(context).pop(true);
                      if (hasApk && updater.isAndroid) {
                        unawaited(updater.downloadAndInstallApk(release));
                      } else {
                        unawaited(updater.openUrl(release.apkDownloadUrl ?? release.htmlUrl));
                      }
                    },
                    icon: const Icon(Icons.download_rounded, size: 19),
                    label: Text(
                      hasApk ? 'Pobierz i zainstaluj' : 'Otwórz stronę wydania',
                      style: const TextStyle(fontWeight: FontWeight.w700),
                    ),
                    style: FilledButton.styleFrom(
                      backgroundColor: p.accent,
                      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
                      padding: const EdgeInsets.symmetric(vertical: 12),
                    ),
                  ),
                ),
              ],
              const SizedBox(height: 8),
              Row(
                children: [
                  Expanded(
                    child: TextButton(
                      onPressed: () async {
                        final nav = Navigator.of(context);
                        await updater.skipVersion(release.displayVersion);
                        nav.pop(true);
                      },
                      child: Text(
                        'Pomiń tę wersję',
                        style: TextStyle(
                          fontSize: 12.5,
                          fontWeight: FontWeight.w600,
                          color: p.inkSecondary,
                        ),
                      ),
                    ),
                  ),
                  Expanded(
                    child: TextButton(
                      onPressed: () async {
                        final nav = Navigator.of(context);
                        await updater.remindLater();
                        nav.pop(true);
                      },
                      child: Text(
                        'Przypomnij później',
                        style: TextStyle(
                          fontSize: 12.5,
                          fontWeight: FontWeight.w700,
                          color: p.accent,
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _FavoritesBackupCard extends StatelessWidget {
  const _FavoritesBackupCard({required this.favorites});

  final FavoritesStore favorites;

  Future<void> _export(BuildContext context) async {
    final json = favorites.exportBackupJson();
    await Clipboard.setData(ClipboardData(text: json));
    if (!context.mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(
        content: Text('Skopiowano kopię ulubionych przystanków i linii do schowka'),
        behavior: SnackBarBehavior.floating,
      ),
    );
  }

  Future<void> _import(BuildContext context) async {
    final clip = await Clipboard.getData(Clipboard.kTextPlain);
    final raw = clip?.text?.trim() ?? '';
    if (raw.isEmpty) {
      if (!context.mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('Schowek jest pusty — najpierw skopiuj zapisaną kopię JSON.'),
          behavior: SnackBarBehavior.floating,
        ),
      );
      return;
    }
    try {
      final res = await favorites.importBackupJson(raw);
      if (!context.mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            'Przywrócono: ${res.addedStops} przystanków i ${res.addedRoutes} linii.',
          ),
          behavior: SnackBarBehavior.floating,
        ),
      );
    } catch (_) {
      if (!context.mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('Schowek nie zawiera poprawnej kopii zapasowej PKSTT.'),
          behavior: SnackBarBehavior.floating,
        ),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final p = context.oneUi;
    return OneUiCard(
      backgroundColor: p.cardAlt,
      padding: const EdgeInsets.fromLTRB(16, 14, 16, 14),
      radius: 20,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            'Kopia ulubionych',
            style: TextStyle(fontWeight: FontWeight.w600, fontSize: 15, color: p.ink),
          ),
          const SizedBox(height: 4),
          Text(
            'Ulubione zostają po aktualizacji tym samym podpisem aplikacji. Dodatkowo możesz je wyeksportować przed reinstalacją.',
            style: TextStyle(fontSize: 12.5, color: p.inkSecondary),
          ),
          const SizedBox(height: 10),
          Row(
            children: [
              Expanded(
                child: OutlinedButton.icon(
                  onPressed: () => _export(context),
                  icon: const Icon(Icons.copy_rounded, size: 16),
                  label: const Text('Kopiuj JSON', style: TextStyle(fontWeight: FontWeight.w700, fontSize: 12.5)),
                  style: OutlinedButton.styleFrom(
                    foregroundColor: p.accent,
                    side: BorderSide(color: p.accent.withValues(alpha: 0.35)),
                    shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
                    padding: const EdgeInsets.symmetric(vertical: 8),
                  ),
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: OutlinedButton.icon(
                  onPressed: () => _import(context),
                  icon: const Icon(Icons.paste_rounded, size: 16),
                  label: const Text('Przywróć', style: TextStyle(fontWeight: FontWeight.w700, fontSize: 12.5)),
                  style: OutlinedButton.styleFrom(
                    foregroundColor: p.ink,
                    side: BorderSide(color: p.divider),
                    shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
                    padding: const EdgeInsets.symmetric(vertical: 8),
                  ),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }
}

class _AppUpdatesSettingsCard extends StatefulWidget {
  const _AppUpdatesSettingsCard({
    required this.updater,
    required this.onUpdateAvailable,
  });

  final AppUpdater updater;
  final void Function(AppUpdateRelease release, AppVersionTag current) onUpdateAvailable;

  @override
  State<_AppUpdatesSettingsCard> createState() => _AppUpdatesSettingsCardState();
}

class _AppUpdatesSettingsCardState extends State<_AppUpdatesSettingsCard> {
  String _versionLabel = '…';
  bool _checking = false;
  String? _statusMsg;

  @override
  void initState() {
    super.initState();
    widget.updater.getCurrentVersion().then((v) {
      if (mounted) setState(() => _versionLabel = v.displayVersion);
    });
  }

  Future<void> _checkNow() async {
    if (_checking) return;
    setState(() {
      _checking = true;
      _statusMsg = null;
    });
    final res = await widget.updater.checkForUpdate(manual: true);
    if (!mounted) return;
    if (res.status == AppUpdateCheckStatus.updateAvailable && res.release != null) {
      setState(() => _checking = false);
      widget.onUpdateAvailable(res.release!, res.currentVersion);
      return;
    }
    setState(() {
      _checking = false;
      _statusMsg = res.message ?? 'Masz aktualną wersję aplikacji.';
    });
  }

  Future<void> _copyAltSourceUrl() async {
    await Clipboard.setData(const ClipboardData(text: AppUpdater.kAltStoreSourceUrl));
    if (!mounted) return;
    setState(() {
      _statusMsg = 'Skopiowano URL źródła SideStore / AltStore do schowka.';
    });
  }

  @override
  Widget build(BuildContext context) {
    final p = context.oneUi;
    return OneUiCard(
      backgroundColor: p.cardAlt,
      padding: const EdgeInsets.fromLTRB(16, 14, 16, 14),
      radius: 20,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  'Aktualizacje aplikacji',
                  style: TextStyle(fontWeight: FontWeight.w600, fontSize: 15, color: p.ink),
                ),
              ),
              Text(
                'v$_versionLabel',
                style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w700, color: p.inkSecondary),
              ),
            ],
          ),
          if (_statusMsg != null) ...[
            const SizedBox(height: 6),
            Text(
              _statusMsg!,
              style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600, color: p.accent),
            ),
          ],
          const SizedBox(height: 10),
          SizedBox(
            width: double.infinity,
            child: OutlinedButton.icon(
              onPressed: _checking ? null : _checkNow,
              icon: _checking
                  ? SizedBox(
                      width: 16,
                      height: 16,
                      child: CircularProgressIndicator(strokeWidth: 2, color: p.accent),
                    )
                  : const Icon(Icons.system_update_outlined, size: 18),
              label: const Text(
                'Sprawdź aktualizację aplikacji',
                style: TextStyle(fontWeight: FontWeight.w700, fontSize: 13.5),
              ),
              style: OutlinedButton.styleFrom(
                foregroundColor: p.accent,
                side: BorderSide(color: p.accent.withValues(alpha: 0.35)),
                shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
                padding: const EdgeInsets.symmetric(vertical: 10),
              ),
            ),
          ),
          const SizedBox(height: 6),
          Row(
            children: [
              Expanded(
                child: TextButton.icon(
                  onPressed: () async {
                    final opened = await widget.updater.openSideStoreSource();
                    if (!opened && mounted) {
                      await _copyAltSourceUrl();
                    }
                  },
                  icon: Icon(Icons.ios_share_rounded, size: 16, color: p.inkSecondary),
                  label: Text(
                    'Źródło SideStore / AltStore',
                    style: TextStyle(
                      fontSize: 12.5,
                      fontWeight: FontWeight.w600,
                      color: p.inkSecondary,
                    ),
                  ),
                ),
              ),
              IconButton(
                tooltip: 'Kopiuj adres source.json',
                onPressed: _copyAltSourceUrl,
                icon: Icon(Icons.copy_rounded, size: 17, color: p.inkSecondary),
              ),
            ],
          ),
        ],
      ),
    );
  }
}

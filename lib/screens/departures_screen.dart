import 'dart:async';
import 'package:material_ui/material_ui.dart';
import '../app_scope.dart';
import '../models/transit_models.dart';
import '../services/api_client.dart';
import '../services/favorites_store.dart';
import '../theme/one_ui_theme.dart';
import '../utils/transit_format.dart';
import '../widgets/one_ui_widgets.dart';
import 'trip_tracker_screen.dart';

/// Live + 24h scheduled departure board for a stop group or specific platform bay,
/// supporting `-5 min` history lookback and custom date/time trip planning.
class DeparturesScreen extends StatefulWidget {
  const DeparturesScreen({
    super.key,
    required this.groupId,
    required this.title,
    this.stopIds,
    this.bay,
    this.bayId,
    this.subtitle,
    this.operators,
  });

  final String groupId;
  final String title;
  final List<String>? stopIds;
  final StopBay? bay;
  final String? bayId;
  final String? subtitle;
  final List<String>? operators;

  @override
  State<DeparturesScreen> createState() => _DeparturesScreenState();
}

class _DeparturesScreenState extends State<DeparturesScreen> {
  List<DepartureItem> _departures = const [];
  String _operatorFilter = '';
  DateTime? _customAt;
  bool _loading = true;
  bool _fromCache = false;
  String? _error;
  DateTime _now = DateTime.now();
  Timer? _refreshTimer;
  Timer? _clockTimer;
  PksttApiClient? _api;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _load();
      _refreshTimer = Timer.periodic(const Duration(seconds: 15), (_) {
        if (_customAt == null) {
          _load(silent: true);
        }
      });
      _clockTimer = Timer.periodic(const Duration(seconds: 15), (_) {
        if (mounted) setState(() => _now = DateTime.now());
      });
    });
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
  }

  void _onResumeOnline() {
    if (mounted) {
      _load(silent: true);
    }
  }

  @override
  void dispose() {
    _api?.resumeOnlineTick.removeListener(_onResumeOnline);
    _refreshTimer?.cancel();
    _clockTimer?.cancel();
    super.dispose();
  }

  Future<void> _load({bool silent = false}) async {
    if (!silent) {
      setState(() {
        _loading = true;
        _error = null;
      });
    }
    try {
      final api = AppScope.of(context).api;
      final list = await api.fetchStopGroupDepartures(
        widget.groupId,
        stopIds: widget.stopIds,
        operatorFilter: _operatorFilter,
        limit: 50,
        windowMinutes: 1440,
        at: _customAt,
      );
      if (!mounted) return;
      setState(() {
        _departures = list;
        _fromCache = api.lastDeparturesFromCache;
        _error = null;
        _now = DateTime.now();
        _loading = false;
      });
    } catch (e) {
      if (!mounted) return;
      if (!silent) {
        setState(() {
          _error = e.toString();
          _loading = false;
        });
      }
    }
  }

  void _stepBackFiveMinutes() {
    final base = _customAt ?? DateTime.now();
    setState(() {
      _customAt = base.subtract(const Duration(minutes: 5));
    });
    _load();
  }

  void _resetToNow() {
    setState(() => _customAt = null);
    _load();
  }

  Future<void> _pickDateTime() async {
    final current = _customAt ?? DateTime.now();
    final today = DateTime.now();
    final baseDay = DateTime(today.year, today.month, today.day);

    final pickedDate = await showDatePicker(
      context: context,
      initialDate: DateTime(current.year, current.month, current.day),
      firstDate: baseDay.subtract(const Duration(days: 7)),
      lastDate: baseDay.add(const Duration(days: 60)),
      helpText: 'Wybierz datę podróży',
      cancelText: 'Anuluj',
      confirmText: 'Dalej',
    );
    if (pickedDate == null || !mounted) return;

    final pickedTime = await showTimePicker(
      context: context,
      initialTime: TimeOfDay.fromDateTime(current),
      helpText: 'Wybierz godzinę odjazdu',
      cancelText: 'Anuluj',
      confirmText: 'Pokaż',
    );
    if (pickedTime == null || !mounted) return;

    setState(() {
      _customAt = DateTime(
        pickedDate.year,
        pickedDate.month,
        pickedDate.day,
        pickedTime.hour,
        pickedTime.minute,
      );
    });
    _load();
  }

  String _formatCustomAtChip(DateTime at) {
    final now = DateTime.now();
    final today = DateTime(now.year, now.month, now.day);
    final targetDay = DateTime(at.year, at.month, at.day);
    final diffDays = targetDay.difference(today).inDays;
    final clock = formatClock(at);
    if (diffDays == 0) return 'Dziś · $clock';
    if (diffDays == 1) return 'Jutro · $clock';
    if (diffDays == -1) return 'Wczoraj · $clock';
    final dd = at.day.toString().padLeft(2, '0');
    final mm = at.month.toString().padLeft(2, '0');
    return '$dd.$mm · $clock';
  }

  bool get _shouldShowOperatorFilter {
    if (_operatorFilter.isNotEmpty) return true;
    final known = widget.operators;
    if (known != null) {
      return known.length > 1;
    }
    final opsInData = _departures.map((d) => d.operatorId).toSet();
    return opsInData.length > 1;
  }

  @override
  Widget build(BuildContext context) {
    final p = context.oneUi;
    final favorites = AppScope.of(context).favorites;
    final bay = widget.bay;
    final resolvedBayId = bay?.bayId ?? widget.bayId;
    final fallbackFavKey = (resolvedBayId != null && resolvedBayId.isNotEmpty)
        ? FavoritesStore.bayKey(widget.groupId, resolvedBayId)
        : ((widget.stopIds != null && widget.stopIds!.isNotEmpty)
            ? FavoritesStore.bayKey(widget.groupId, widget.stopIds!.join(','))
            : FavoritesStore.groupKey(widget.groupId));
    final opsForFav = widget.operators ??
        bay?.operators ??
        _departures.map((d) => d.operatorId).toSet().toList();
    final baySubtitle = bay != null
        ? formatBaySummarySubtitle(bay)
        : (widget.subtitle ?? '');

    return OneUiScaffold(
      title: widget.title,
      expandedHeight: 124,
      onRefresh: () => _load(),
      actions: [
        IconButton(
          icon: Icon(Icons.refresh_rounded, color: p.ink),
          tooltip: 'Odśwież teraz',
          onPressed: _load,
        ),
        ListenableBuilder(
          listenable: favorites,
          builder: (ctx, _) {
            final match = favorites.findMatchingStop(
              key: fallbackFavKey,
              groupId: widget.groupId,
              bayId: resolvedBayId,
              stopIds: widget.stopIds,
            );
            final isFav = match != null;
            return IconButton(
              icon: Icon(
                isFav ? Icons.star_rounded : Icons.star_border_rounded,
                color: isFav ? p.warnAmber : p.ink,
              ),
              tooltip: isFav ? 'Usuń z ulubionych' : 'Ulubiony przystanek',
              onPressed: () => favorites.toggle(
                FavoriteStop(
                  key: match?.key ?? fallbackFavKey,
                  groupId: widget.groupId,
                  title: match?.title ?? widget.title,
                  subtitle: match?.subtitle.isNotEmpty == true
                      ? match!.subtitle
                      : baySubtitle,
                  operators: opsForFav,
                  bayId: resolvedBayId,
                  stopIds: widget.stopIds ?? const [],
                ),
              ),
            );
          },
        ),
      ],
      pinnedTopWidget: _shouldShowOperatorFilter
          ? OneUiSegmentedPills<String>(
              selected: _operatorFilter,
              onSelected: (v) {
                setState(() => _operatorFilter = v);
                _load();
              },
              options: [
                ('', 'Wszystkie', null),
                ('ztm', 'MPK', p.ztmOrange),
                ('pks', 'PKS / MKS', p.pksBlue),
              ],
            )
          : null,
      slivers: [
        SliverPadding(
          padding: const EdgeInsets.fromLTRB(16, 4, 16, 10),
          sliver: SliverToBoxAdapter(
            child: SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              child: Row(
                children: [
                  _TimeActionChip(
                    icon: Icons.replay_5_rounded,
                    label: '-5 min',
                    tooltip: 'Cofnij czas o 5 minut',
                    onTap: _stepBackFiveMinutes,
                  ),
                  const SizedBox(width: 8),
                  _TimeActionChip(
                    icon: Icons.calendar_today_rounded,
                    label: _customAt != null
                        ? _formatCustomAtChip(_customAt!)
                        : 'Zaplanuj datę',
                    selected: _customAt != null,
                    tooltip: 'Wybierz datę i godzinę podróży',
                    onTap: _pickDateTime,
                  ),
                  if (_customAt != null) ...[
                    const SizedBox(width: 8),
                    _TimeActionChip(
                      icon: Icons.schedule_rounded,
                      label: 'Teraz',
                      tooltip: 'Wróć do aktualnego czasu',
                      accentColor: p.liveGreen,
                      onTap: _resetToNow,
                    ),
                  ],
                ],
              ),
            ),
          ),
        ),
        if (_loading)
          const SliverFillRemaining(
            hasScrollBody: false,
            child: Center(child: CircularProgressIndicator()),
          )
        else if (_error != null)
          SliverPadding(
            padding: const EdgeInsets.all(16),
            sliver: SliverToBoxAdapter(
              child: OneUiStatusCard(
                icon: Icons.cloud_off_rounded,
                title: 'Błąd pobierania odjazdów',
                message: _error,
                actionLabel: 'Spróbuj ponownie',
                onAction: _load,
              ),
            ),
          )
        else if (_departures.isEmpty)
          const SliverPadding(
            padding: EdgeInsets.all(16),
            sliver: SliverToBoxAdapter(
              child: OneUiStatusCard(
                icon: Icons.schedule_rounded,
                title: 'Brak nadchodzących odjazdów',
                message: 'W ciągu najbliższych 24 godzin nie zaplanowano kursów z tego miejsca.',
              ),
            ),
          )
        else ...[
          if (_fromCache)
            SliverPadding(
              padding: const EdgeInsets.fromLTRB(16, 0, 16, 10),
              sliver: SliverToBoxAdapter(
                child: Container(
                  padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 9),
                  decoration: BoxDecoration(
                    color: p.cardAlt,
                    borderRadius: BorderRadius.circular(16),
                    border: Border.all(color: p.divider),
                  ),
                  child: Row(
                    children: [
                      Icon(Icons.schedule_rounded, size: 16, color: p.inkSecondary),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          'Dane offline · zapisany plan odjazdów (24h)',
                          style: TextStyle(
                            fontSize: 12.5,
                            fontWeight: FontWeight.w600,
                            color: p.inkSecondary,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          SliverPadding(
            padding: const EdgeInsets.symmetric(horizontal: 16),
            sliver: SliverList.separated(
              itemCount: _departures.length,
              separatorBuilder: (_, _) => const SizedBox(height: 10),
              itemBuilder: (context, index) {
                final d = _departures[index];
                return _DepartureCard(
                  dep: d,
                  now: _now,
                  onTap: () => Navigator.of(context).push(
                    MaterialPageRoute(
                      builder: (_) => TripTrackerScreen(
                        tripId: d.tripId,
                        serviceDate: d.serviceDate,
                        highlightStopId: d.stopId,
                        initialLine: d.routeShortName,
                        initialHeadsign: d.headsign,
                        initialOperator: d.operatorId,
                      ),
                    ),
                  ),
                );
              },
            ),
          ),
        ],
      ],
    );
  }
}

class _TimeActionChip extends StatelessWidget {
  const _TimeActionChip({
    required this.icon,
    required this.label,
    required this.onTap,
    this.tooltip,
    this.selected = false,
    this.accentColor,
  });

  final IconData icon;
  final String label;
  final VoidCallback onTap;
  final String? tooltip;
  final bool selected;
  final Color? accentColor;

  @override
  Widget build(BuildContext context) {
    final p = context.oneUi;
    final tint = accentColor ?? p.accent;
    final bg = selected
        ? tint.withValues(alpha: 0.16)
        : (accentColor != null ? accentColor!.withValues(alpha: 0.14) : p.card);
    final borderColor =
        selected ? tint : (accentColor != null ? tint.withValues(alpha: 0.45) : p.divider);
    final fg = selected || accentColor != null ? tint : p.ink;

    final chip = Material(
      color: bg,
      borderRadius: BorderRadius.circular(18),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(18),
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(18),
            border: Border.all(color: borderColor),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(icon, size: 16, color: fg),
              const SizedBox(width: 6),
              Text(
                label,
                style: TextStyle(
                  fontSize: 13,
                  fontWeight: FontWeight.w700,
                  color: fg,
                ),
              ),
            ],
          ),
        ),
      ),
    );
    return tooltip != null ? Tooltip(message: tooltip!, child: chip) : chip;
  }
}

class _DepartureCard extends StatelessWidget {
  const _DepartureCard({
    required this.dep,
    required this.now,
    required this.onTap,
  });

  final DepartureItem dep;
  final DateTime now;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final p = context.oneUi;
    final countdown = formatCountdown(dep.estimatedTime, now);
    final estClock = formatClock(dep.estimatedTime);
    final schedClock = formatClock(dep.scheduledTime);
    final hasDelayDiff = dep.isRealtime && estClock != schedClock;
    final otherDay = isDifferentCalendarDay(dep.estimatedTime, now);
    final recentlyDeparted = dep.estimatedTime.difference(now).inSeconds < -45 &&
        dep.estimatedTime.difference(now).inHours > -2;

    final dayTag = _dayLabel(dep.estimatedTime, now);

    return OneUiCard(
      onTap: onTap,
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 13),
      radius: 24,
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.center,
        children: [
          SizedBox(
            width: 64,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.center,
              children: [
                LineBadge(shortName: dep.routeShortName, operatorId: dep.operatorId),
                const SizedBox(height: 5),
                OperatorTag(
                  operatorId: dep.operatorId,
                  routeShortName: dep.routeShortName,
                ),
              ],
            ),
          ),
          const SizedBox(width: 14),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  dep.headsign.isNotEmpty ? dep.headsign : 'Kurs wg rozkładu',
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 16,
                    fontWeight: FontWeight.w700,
                    letterSpacing: -0.2,
                    color: recentlyDeparted ? p.inkSecondary : p.ink,
                  ),
                ),
                const SizedBox(height: 5),
                Wrap(
                  spacing: 6,
                  runSpacing: 4,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    LiveLocationPill(
                      hasLiveLocation: dep.hasLiveLocation,
                      isRealtime: dep.isRealtime,
                    ),
                    DelayPill(
                      delaySeconds: dep.delaySeconds,
                      isRealtime: dep.isRealtime,
                    ),
                    if (dep.wheelchairAccessible)
                      Icon(Icons.accessible_rounded, size: 14, color: p.inkSecondary),
                  ],
                ),
              ],
            ),
          ),
          const SizedBox(width: 10),
          Column(
            crossAxisAlignment: CrossAxisAlignment.end,
            children: [
              Text(
                countdown,
                style: TextStyle(
                  fontSize: 17.5,
                  fontWeight: FontWeight.w800,
                  color: recentlyDeparted
                      ? p.inkSecondary
                      : dep.hasLiveLocation
                          ? p.liveGreen
                          : (dep.isRealtime ? p.accent : p.ink),
                ),
              ),
              const SizedBox(height: 3),
              Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  if (hasDelayDiff) ...[
                    Text(
                      schedClock,
                      style: TextStyle(
                        fontSize: 12,
                        color: p.inkSecondary,
                        decoration: TextDecoration.lineThrough,
                      ),
                    ),
                    const SizedBox(width: 4),
                  ],
                  Text(
                    otherDay ? '$dayTag · $estClock' : estClock,
                    style: TextStyle(
                      fontSize: 12.5,
                      fontWeight: FontWeight.w600,
                      color: p.inkSecondary,
                    ),
                  ),
                ],
              ),
            ],
          ),
        ],
      ),
    );
  }

  String _dayLabel(DateTime target, DateTime now) {
    final today = DateTime(now.year, now.month, now.day);
    final tDay = DateTime(target.year, target.month, target.day);
    final diff = tDay.difference(today).inDays;
    if (diff == 1) return 'Jutro';
    if (diff == -1) return 'Wczoraj';
    return '${target.day.toString().padLeft(2, '0')}.${target.month.toString().padLeft(2, '0')}';
  }
}

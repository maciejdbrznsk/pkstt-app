import 'dart:convert';
import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';
import '../models/transit_models.dart';

/// Persists favorite stop groups, specific platform bays, and favorite lines (routes).
class FavoritesStore extends ChangeNotifier {
  FavoritesStore(this._prefs) {
    _load();
  }

  static const _storageKey = 'pkstt_favorite_stops_v1';
  static const _routesStorageKey = 'pkstt_favorite_routes_v1';

  final SharedPreferences _prefs;
  final List<FavoriteStop> _items = [];
  final List<FavoriteRoute> _routes = [];

  List<FavoriteStop> get items => List.unmodifiable(_items);
  List<FavoriteRoute> get routes => List.unmodifiable(_routes);

  static String groupKey(String groupId) => 'group:$groupId';

  static String bayKey(String groupId, String bayId) => 'bay:$groupId:$bayId';

  static bool _sameStopSet(List<String> a, List<String> b) {
    if (a.isEmpty || b.isEmpty) return a.isEmpty && b.isEmpty;
    final sa = a.toSet();
    final sb = b.toSet();
    return sa.length == sb.length && sa.containsAll(sb);
  }

  static bool _sameFavoriteStop(FavoriteStop a, FavoriteStop b) {
    if (a.key == b.key) return true;
    if (a.groupId != b.groupId) return false;
    if (!a.isSpecificBay && !b.isSpecificBay) return true;
    if (a.isSpecificBay != b.isSpecificBay) return false;
    if (_sameStopSet(a.stopIds, b.stopIds)) return true;
    final bayA = a.bayId?.trim() ?? '';
    final bayB = b.bayId?.trim() ?? '';
    return bayA.isNotEmpty && bayA == bayB;
  }

  bool isFavorite(String key) => _items.any((e) => e.key == key);

  /// Finds an already-favorited entry matching either [key], [bayId], or exact [stopIds] set.
  FavoriteStop? findMatchingStop({
    required String key,
    required String groupId,
    String? bayId,
    List<String>? stopIds,
  }) {
    final probe = FavoriteStop(
      key: key,
      groupId: groupId,
      title: '',
      subtitle: '',
      operators: const [],
      bayId: bayId,
      stopIds: stopIds ?? const [],
    );
    for (final item in _items) {
      if (_sameFavoriteStop(item, probe)) return item;
    }
    return null;
  }

  bool isFavoriteStopMatch({
    required String key,
    required String groupId,
    String? bayId,
    List<String>? stopIds,
  }) =>
      findMatchingStop(key: key, groupId: groupId, bayId: bayId, stopIds: stopIds) !=
      null;

  Future<void> toggle(FavoriteStop fav) async {
    final idx = _items.indexWhere((e) => _sameFavoriteStop(e, fav));
    if (idx >= 0) {
      _items.removeAt(idx);
    } else {
      _items.insert(0, fav);
    }
    await _save();
    notifyListeners();
  }

  Future<void> removeByKey(String key) async {
    _items.removeWhere((e) => e.key == key);
    await _save();
    notifyListeners();
  }

  bool isRouteFavorite(String routeId) => _routes.any((r) => r.routeId == routeId);

  Future<void> toggleRoute(RouteSummary route) async {
    final idx = _routes.indexWhere((r) => r.routeId == route.id);
    if (idx >= 0) {
      _routes.removeAt(idx);
    } else {
      _routes.insert(
        0,
        FavoriteRoute(
          routeId: route.id,
          operatorId: route.operatorId,
          shortName: route.shortName,
          longName: route.longName,
        ),
      );
    }
    await _saveRoutes();
    notifyListeners();
  }

  Future<void> removeRouteById(String routeId) async {
    _routes.removeWhere((r) => r.routeId == routeId);
    await _saveRoutes();
    notifyListeners();
  }

  void _load() {
    final raw = _prefs.getString(_storageKey);
    if (raw != null && raw.isNotEmpty) {
      try {
        final list = jsonDecode(raw) as List<dynamic>;
        _items.clear();
        var deduped = false;
        for (final entry in list) {
          final parsed = FavoriteStop.fromJson(entry as Map<String, dynamic>);
          final existingIdx = _items.indexWhere((e) => _sameFavoriteStop(e, parsed));
          if (existingIdx >= 0) {
            deduped = true;
            // Keep the richer entry (e.g. one that still has bay directions subtitle).
            if (_items[existingIdx].subtitle.isEmpty && parsed.subtitle.isNotEmpty) {
              _items[existingIdx] = parsed;
            }
          } else {
            _items.add(parsed);
          }
        }
        if (deduped) {
          _save();
        }
      } catch (_) {
        // Ignore corrupt local state safely and start fresh.
      }
    }

    final rawRoutes = _prefs.getString(_routesStorageKey);
    if (rawRoutes != null && rawRoutes.isNotEmpty) {
      try {
        final list = jsonDecode(rawRoutes) as List<dynamic>;
        _routes.clear();
        final seen = <String>{};
        for (final entry in list) {
          final r = FavoriteRoute.fromJson(entry as Map<String, dynamic>);
          if (r.routeId.isNotEmpty && seen.add(r.routeId)) {
            _routes.add(r);
          }
        }
      } catch (_) {}
    }
  }

  Future<void> _save() async {
    final encoded = jsonEncode(_items.map((e) => e.toJson()).toList());
    await _prefs.setString(_storageKey, encoded);
  }

  Future<void> _saveRoutes() async {
    final encoded = jsonEncode(_routes.map((r) => r.toJson()).toList());
    await _prefs.setString(_routesStorageKey, encoded);
  }

  /// Exports all favorite stops and favorite lines as a portable JSON backup string.
  String exportBackupJson() {
    return jsonEncode({
      'format': 'pkstt-favorites-v1',
      'exported_at': DateTime.now().toUtc().toIso8601String(),
      'stops': _items.map((e) => e.toJson()).toList(),
      'routes': _routes.map((r) => r.toJson()).toList(),
    });
  }

  /// Imports favorites from a JSON backup string, merging without creating duplicates.
  /// Returns counts of newly added stops and routes.
  Future<({int addedStops, int addedRoutes})> importBackupJson(String raw) async {
    final decoded = jsonDecode(raw.trim());
    if (decoded is! Map<String, dynamic>) {
      throw const FormatException('Nieprawidłowy format kopii zapasowej');
    }
    final rawStops = (decoded['stops'] as List<dynamic>?) ?? const [];
    final rawRoutes = (decoded['routes'] as List<dynamic>?) ?? const [];

    var addedStops = 0;
    for (final entry in rawStops) {
      if (entry is! Map<String, dynamic>) continue;
      final parsed = FavoriteStop.fromJson(entry);
      if (parsed.groupId.isEmpty || parsed.title.isEmpty) continue;
      final exists = _items.any((e) => _sameFavoriteStop(e, parsed));
      if (!exists) {
        _items.add(parsed);
        addedStops++;
      }
    }

    var addedRoutes = 0;
    for (final entry in rawRoutes) {
      if (entry is! Map<String, dynamic>) continue;
      final parsed = FavoriteRoute.fromJson(entry);
      if (parsed.routeId.isEmpty || parsed.shortName.isEmpty) continue;
      if (!_routes.any((r) => r.routeId == parsed.routeId)) {
        _routes.add(parsed);
        addedRoutes++;
      }
    }

    if (addedStops > 0) await _save();
    if (addedRoutes > 0) await _saveRoutes();
    if (addedStops > 0 || addedRoutes > 0) {
      notifyListeners();
    }
    return (addedStops: addedStops, addedRoutes: addedRoutes);
  }
}

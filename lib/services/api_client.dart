import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:latlong2/latlong.dart';
import '../models/transit_models.dart';
import 'offline_cache.dart';
import 'offline_schedule_db.dart';

class ApiException implements Exception {
  ApiException(this.message, {this.statusCode, this.isNetworkError = false});

  final String message;
  final int? statusCode;
  final bool isNetworkError;

  @override
  String toString() =>
      statusCode != null ? 'Błąd API ($statusCode): $message' : 'Błąd sieci: $message';
}

class StaticSyncResult {
  const StaticSyncResult({
    required this.online,
    required this.updated,
    required this.meta,
    this.bundleDownloaded = false,
  });

  final bool online;
  final bool updated;
  final MetaResponse? meta;
  final bool bundleDownloaded;
}

class OfflineScheduleStatus {
  const OfflineScheduleStatus({
    this.ready = false,
    this.downloading = false,
    this.version = '',
    this.sizeBytes = 0,
    this.routesCount = 0,
    this.stopGroupsCount = 0,
    this.unsupportedByBackend = false,
    this.error,
  });

  final bool ready;
  final bool downloading;
  final String version;
  final int sizeBytes;
  final int routesCount;
  final int stopGroupsCount;
  final bool unsupportedByBackend;
  final String? error;

  OfflineScheduleStatus copyWith({
    bool? ready,
    bool? downloading,
    String? version,
    int? sizeBytes,
    int? routesCount,
    int? stopGroupsCount,
    bool? unsupportedByBackend,
    String? error,
    bool clearError = false,
  }) {
    return OfflineScheduleStatus(
      ready: ready ?? this.ready,
      downloading: downloading ?? this.downloading,
      version: version ?? this.version,
      sizeBytes: sizeBytes ?? this.sizeBytes,
      routesCount: routesCount ?? this.routesCount,
      stopGroupsCount: stopGroupsCount ?? this.stopGroupsCount,
      unsupportedByBackend: unsupportedByBackend ?? this.unsupportedByBackend,
      error: clearError ? null : (error ?? this.error),
    );
  }
}

/// Client for the unified Rzeszów ZTM + PKS backend (`https://pkstt.maciejdobrzanski.ovh`)
/// with full versioned offline schedule database, persistent response cache, and automatic
/// wake-up online recovery.
class PksttApiClient {
  PksttApiClient({
    this.baseUrl = 'https://pkstt.maciejdobrzanski.ovh',
    http.Client? httpClient,
    OfflineCacheStore? cacheStore,
    OfflineBundleStore? bundleStore,
  })  : _injectedClient = httpClient,
        _ownedClient = httpClient == null ? http.Client() : null,
        _cache = cacheStore ?? InMemoryOfflineCacheStore(),
        _bundleStore = bundleStore ?? InMemoryOfflineBundleStore();

  final String baseUrl;
  final http.Client? _injectedClient;
  http.Client? _ownedClient;
  final OfflineCacheStore _cache;
  final OfflineBundleStore _bundleStore;

  static const Duration _versionCheckInterval = Duration(minutes: 5);
  static const Distance _geoDistance = Distance();

  final ValueNotifier<bool> isOffline = ValueNotifier<bool>(false);
  final ValueNotifier<List<StaticFeedStatus>> staticFeeds =
      ValueNotifier<List<StaticFeedStatus>>(const []);
  final ValueNotifier<DateTime?> lastSyncAt = ValueNotifier<DateTime?>(null);
  final ValueNotifier<OfflineScheduleStatus> offlineScheduleStatus =
      ValueNotifier<OfflineScheduleStatus>(const OfflineScheduleStatus());

  /// Incremented when connectivity recovers from offline -> online or after app resume succeeds.
  final ValueNotifier<int> resumeOnlineTick = ValueNotifier<int>(0);

  bool lastDeparturesFromCache = false;
  bool lastTripFromCache = false;

  OfflineScheduleDb? _bundleDb;
  Future<void>? _initBundleFuture;
  Future<bool>? _inflightBundleDownload;

  List<StopGroup>? _cachedAllGroups;
  List<RouteSummary>? _cachedRoutes;
  MetaResponse? _lastMeta;
  DateTime? _lastMetaCheckedAt;
  Future<StaticSyncResult>? _inflightSync;

  bool _appForeground = true;
  final List<Timer> _reconnectTimers = [];
  Timer? _offlineProbeTimer;

  http.Client get _client => _injectedClient ?? (_ownedClient ??= http.Client());

  void _resetOwnedHttpClient() {
    if (_injectedClient != null) return;
    _ownedClient?.close();
    _ownedClient = http.Client();
  }

  /// Loads any already-downloaded offline schedule bundle from disk in a background isolate.
  Future<void> initOfflineBundle() {
    return _initBundleFuture ??= _loadLocalBundle();
  }

  Future<void> _loadLocalBundle() async {
    try {
      final bytes = await _bundleStore.readBundleBytes();
      if (bytes == null || bytes.isEmpty) {
        offlineScheduleStatus.value = const OfflineScheduleStatus();
        return;
      }
      final db = await OfflineScheduleDb.decodeGzipped(bytes);
      _bundleDb = db;
      offlineScheduleStatus.value = OfflineScheduleStatus(
        ready: true,
        version: db.version,
        sizeBytes: bytes.length,
        routesCount: db.routes.length,
        stopGroupsCount: db.stopGroups.length,
      );
    } catch (_) {
      offlineScheduleStatus.value = const OfflineScheduleStatus();
    }
  }

  void clearCaches() {
    _cachedAllGroups = null;
    _cachedRoutes = null;
    _lastMetaCheckedAt = null;
  }

  Future<int> getScheduleCacheBytes() async {
    final results = await Future.wait([
      _cache.totalBytes(),
      _bundleStore.totalBytes(),
    ]);
    return results[0] + results[1];
  }

  Future<int> getOfflineBundleBytes() => _bundleStore.totalBytes();

  Future<void> clearScheduleCache() async {
    clearCaches();
    _lastMeta = null;
    _bundleDb = null;
    _initBundleFuture = null;
    staticFeeds.value = const [];
    lastSyncAt.value = null;
    offlineScheduleStatus.value = const OfflineScheduleStatus();
    await Future.wait([
      _cache.clearAll(),
      _bundleStore.clear(),
    ]);
  }

  /// Called by root app lifecycle observer when returning from screen lock / background.
  void onAppResumed() {
    _appForeground = true;
    _cancelReconnectTimers();
    if (isOffline.value) {
      // Drop any half-open TCP keep-alive sockets left over from before device sleep.
      _resetOwnedHttpClient();
    }
    unawaited(_probeAndRecover(fromResume: true));
  }

  void onAppPaused() {
    _appForeground = false;
    _cancelReconnectTimers();
    _stopOfflineProbeTimer();
  }

  void dispose() {
    _cancelReconnectTimers();
    _stopOfflineProbeTimer();
    _ownedClient?.close();
    isOffline.dispose();
    staticFeeds.dispose();
    lastSyncAt.dispose();
    offlineScheduleStatus.dispose();
    resumeOnlineTick.dispose();
  }

  void _cancelReconnectTimers() {
    for (final t in _reconnectTimers) {
      t.cancel();
    }
    _reconnectTimers.clear();
  }

  void _ensureOfflineProbeTimer() {
    if (!_appForeground || _offlineProbeTimer != null) return;
    _offlineProbeTimer = Timer.periodic(const Duration(seconds: 12), (_) {
      if (_appForeground && isOffline.value) {
        unawaited(syncStaticVersion(force: true));
      } else {
        _stopOfflineProbeTimer();
      }
    });
  }

  void _stopOfflineProbeTimer() {
    _offlineProbeTimer?.cancel();
    _offlineProbeTimer = null;
  }

  Future<void> _probeAndRecover({required bool fromResume}) async {
    final res = await syncStaticVersion(force: true);
    if (res.online) {
      _stopOfflineProbeTimer();
      if (fromResume) {
        resumeOnlineTick.value++;
      }
      return;
    }

    // Mobile radios (especially iOS/Android after screen lock) can take 1–3s to rebind sockets.
    if (_appForeground) {
      _reconnectTimers.add(
        Timer(const Duration(milliseconds: 1500), () async {
          if (!_appForeground || !isOffline.value) return;
          _resetOwnedHttpClient();
          final retry1 = await syncStaticVersion(force: true);
          if (retry1.online) {
            resumeOnlineTick.value++;
          }
        }),
      );
      _reconnectTimers.add(
        Timer(const Duration(seconds: 4), () async {
          if (!_appForeground || !isOffline.value) return;
          _resetOwnedHttpClient();
          final retry2 = await syncStaticVersion(force: true);
          if (retry2.online) {
            resumeOnlineTick.value++;
          }
        }),
      );
      _ensureOfflineProbeTimer();
    }
  }

  void _markOnline() {
    final wasOffline = isOffline.value;
    isOffline.value = false;
    _stopOfflineProbeTimer();
    if (wasOffline) {
      resumeOnlineTick.value++;
    }
  }

  void _markOffline() {
    isOffline.value = true;
    if (_appForeground) {
      _ensureOfflineProbeTimer();
    }
  }

  bool _isConnectivityFailure(ApiException e) =>
      e.isNetworkError || (e.statusCode != null && e.statusCode! >= 500);

  Uri _buildUri(String path, [Map<String, String>? query]) {
    return Uri.parse('$baseUrl$path').replace(
      queryParameters: query != null && query.isNotEmpty ? query : null,
    );
  }

  Future<http.Response> _sendGet(
    Uri uri, {
    required Duration timeout,
    Map<String, String>? headers,
  }) async {
    try {
      return await _client.get(uri, headers: headers).timeout(timeout);
    } on SocketException catch (e) {
      if (_injectedClient == null) {
        _resetOwnedHttpClient();
        return await _client.get(uri, headers: headers).timeout(timeout);
      }
      throw ApiException('Brak połączenia z serwerem (${e.message})', isNetworkError: true);
    } on http.ClientException catch (e) {
      if (_injectedClient == null) {
        _resetOwnedHttpClient();
        return await _client.get(uri, headers: headers).timeout(timeout);
      }
      throw ApiException(e.message, isNetworkError: true);
    }
  }

  Future<Map<String, dynamic>> _getJson(
    String path, {
    Map<String, String>? query,
    Duration timeout = const Duration(seconds: 9),
  }) async {
    final uri = _buildUri(path, query);
    try {
      final res = await _sendGet(uri, timeout: timeout);
      if (res.statusCode < 200 || res.statusCode >= 300) {
        String msg = res.reasonPhrase ?? 'Nieznany błąd';
        try {
          final body = jsonDecode(res.body);
          if (body is Map<String, dynamic> && body['error'] is String) {
            msg = body['error'] as String;
          }
        } catch (_) {}
        if (res.statusCode < 500) {
          _markOnline();
        } else {
          _markOffline();
        }
        throw ApiException(msg, statusCode: res.statusCode);
      }
      _markOnline();
      return jsonDecode(utf8.decode(res.bodyBytes)) as Map<String, dynamic>;
    } on ApiException catch (e) {
      if (_isConnectivityFailure(e)) {
        _markOffline();
      }
      rethrow;
    } on SocketException catch (e) {
      _markOffline();
      throw ApiException('Brak połączenia z serwerem (${e.message})', isNetworkError: true);
    } on TimeoutException {
      _markOffline();
      throw ApiException('Przekroczono czas oczekiwania na serwer', isNetworkError: true);
    } on http.ClientException catch (e) {
      _markOffline();
      throw ApiException(e.message, isNetworkError: true);
    } catch (e) {
      _markOffline();
      throw ApiException(e.toString(), isNetworkError: true);
    }
  }

  /// Checks `/v1/meta` BEFORE downloading static data to see if anything changed.
  /// If a newer version exists (or no full offline schedule bundle is stored yet),
  /// automatically triggers downloading `/v1/offline-bundle?format=gz`.
  Future<StaticSyncResult> syncStaticVersion({
    bool force = false,
    bool downloadBundleIfNeeded = true,
  }) {
    if (!force &&
        !isOffline.value &&
        _lastMetaCheckedAt != null &&
        DateTime.now().difference(_lastMetaCheckedAt!) < _versionCheckInterval) {
      return Future.value(
        StaticSyncResult(
          online: true,
          updated: false,
          meta: _lastMeta,
        ),
      );
    }
    return _inflightSync ??= _runStaticVersionSync(
      downloadBundleIfNeeded: downloadBundleIfNeeded,
    ).whenComplete(() {
      _inflightSync = null;
    });
  }

  Future<StaticSyncResult> _runStaticVersionSync({
    bool downloadBundleIfNeeded = true,
  }) async {
    await initOfflineBundle();
    try {
      final json = await _getJson('/v1/meta', timeout: const Duration(seconds: 7));
      final meta = MetaResponse.fromJson(json);
      final serverVersion = meta.staticVersionKey;
      final savedVersion = await _cache.readActiveStaticVersion();
      final updated =
          serverVersion.isNotEmpty && savedVersion != null && savedVersion != serverVersion;

      if (serverVersion.isNotEmpty && savedVersion != serverVersion) {
        await _cache.writeActiveStaticVersion(serverVersion);
        if (savedVersion != null) {
          _cachedAllGroups = null;
          _cachedRoutes = null;
        }
      }
      await _cache.writeJson('meta', 'latest', json, version: serverVersion);
      _lastMeta = meta;
      _lastMetaCheckedAt = DateTime.now();
      staticFeeds.value = meta.staticFeeds;
      lastSyncAt.value = _lastMetaCheckedAt;

      var bundleDownloaded = false;
      if (downloadBundleIfNeeded && serverVersion.isNotEmpty) {
        final localBundleVer = _bundleDb?.version ?? await _bundleStore.readVersion() ?? '';
        final needsBundle = _bundleDb == null || localBundleVer != serverVersion;
        if (needsBundle) {
          bundleDownloaded = await downloadOfflineScheduleBundle(
            expectedVersion: serverVersion,
          );
        }
      }

      return StaticSyncResult(
        online: true,
        updated: updated || bundleDownloaded,
        meta: meta,
        bundleDownloaded: bundleDownloaded,
      );
    } on ApiException {
      final cached = await _cache.readJson('meta', 'latest');
      if (cached != null) {
        final meta = MetaResponse.fromJson(cached.data);
        _lastMeta = meta;
        staticFeeds.value = meta.staticFeeds;
        lastSyncAt.value ??= cached.savedAt;
        return StaticSyncResult(online: false, updated: false, meta: meta);
      }
      return const StaticSyncResult(online: false, updated: false, meta: null);
    }
  }

  /// Downloads `/v1/offline-bundle?format=gz` and indexes the full basic schedule locally.
  Future<bool> downloadOfflineScheduleBundle({String? expectedVersion}) {
    return _inflightBundleDownload ??= _performOfflineBundleDownload(expectedVersion)
        .whenComplete(() {
      _inflightBundleDownload = null;
    });
  }

  Future<bool> _performOfflineBundleDownload(String? expectedVersion) async {
    offlineScheduleStatus.value = offlineScheduleStatus.value.copyWith(
      downloading: true,
      clearError: true,
    );

    try {
      final uri = _buildUri('/v1/offline-bundle', const {'format': 'gz'});
      final res = await _sendGet(uri, timeout: const Duration(seconds: 35));
      if (res.statusCode == 404) {
        offlineScheduleStatus.value = offlineScheduleStatus.value.copyWith(
          downloading: false,
          unsupportedByBackend: true,
        );
        return false;
      }
      if (res.statusCode < 200 || res.statusCode >= 300) {
        offlineScheduleStatus.value = offlineScheduleStatus.value.copyWith(
          downloading: false,
          error: 'Błąd pobierania paczki offline (HTTP ${res.statusCode})',
        );
        return false;
      }

      final bytes = res.bodyBytes;
      final db = await OfflineScheduleDb.decodeGzipped(bytes);
      final ver = db.version.isNotEmpty ? db.version : (expectedVersion ?? '');
      await _bundleStore.writeBundle(ver, bytes);
      _bundleDb = db;
      _cachedAllGroups = db.stopGroups;
      _cachedRoutes = db.routes;
      if (ver.isNotEmpty) {
        await _cache.writeActiveStaticVersion(ver);
      }
      _markOnline();
      offlineScheduleStatus.value = OfflineScheduleStatus(
        ready: true,
        downloading: false,
        version: ver,
        sizeBytes: bytes.length,
        routesCount: db.routes.length,
        stopGroupsCount: db.stopGroups.length,
      );
      return true;
    } catch (e) {
      offlineScheduleStatus.value = offlineScheduleStatus.value.copyWith(
        downloading: false,
        error: e.toString(),
      );
      return false;
    }
  }

  Future<List<RealtimeFeedStatus>> fetchMeta() async {
    final sync = await syncStaticVersion(force: true);
    if (!sync.online) {
      return const [];
    }
    return sync.meta?.realtimeFeeds ?? const [];
  }

  Future<Map<String, dynamic>> _fetchStaticJson({
    required String namespace,
    required String key,
    required String path,
    Map<String, String>? query,
    bool forceRefresh = false,
  }) async {
    final cached = await _cache.readJson(namespace, key);
    var activeVersion = await _cache.readActiveStaticVersion() ?? '';

    if (cached != null && !forceRefresh) {
      if (isOffline.value ||
          _lastMetaCheckedAt == null ||
          DateTime.now().difference(_lastMetaCheckedAt!) >= _versionCheckInterval) {
        final sync = await syncStaticVersion();
        activeVersion = sync.meta?.staticVersionKey ?? activeVersion;
      }
      if (isOffline.value || activeVersion.isEmpty || cached.version == activeVersion) {
        return cached.data;
      }
    } else if (forceRefresh) {
      final sync = await syncStaticVersion(force: true);
      activeVersion = sync.meta?.staticVersionKey ?? activeVersion;
    }

    try {
      final fresh = await _getJson(
        path,
        query: query,
        timeout: const Duration(seconds: 12),
      );
      await _cache.writeJson(namespace, key, fresh, version: activeVersion);
      return fresh;
    } on ApiException catch (e) {
      if (_isConnectivityFailure(e) && cached != null) {
        return cached.data;
      }
      rethrow;
    }
  }

  Future<void> _ensureBundleLoadedForRead({bool forceRefresh = false}) async {
    await initOfflineBundle();
    if (forceRefresh) {
      await syncStaticVersion(force: true);
      return;
    }
    if (_bundleDb != null &&
        (_lastMetaCheckedAt == null ||
            DateTime.now().difference(_lastMetaCheckedAt!) >= _versionCheckInterval ||
            isOffline.value)) {
      await syncStaticVersion();
    }
  }

  Future<List<StopGroup>> fetchAllStopGroups({bool forceRefresh = false}) async {
    await _ensureBundleLoadedForRead(forceRefresh: forceRefresh);
    if (_bundleDb != null && (_bundleDb!.stopGroups.isNotEmpty)) {
      return _bundleDb!.stopGroups;
    }
    if (!forceRefresh && _cachedAllGroups != null) {
      return _cachedAllGroups!;
    }
    final json = await _fetchStaticJson(
      namespace: 'catalog',
      key: 'stop_groups_all',
      path: '/v1/stop-groups',
      query: const {'limit': '2000'},
      forceRefresh: forceRefresh,
    );
    final list = (json['stop_groups'] as List<dynamic>?) ?? const [];
    final parsed = list
        .map((e) => StopGroup.fromJson(e as Map<String, dynamic>))
        .toList();
    _cachedAllGroups = parsed;
    return parsed;
  }

  Future<List<StopGroup>> fetchNearbyStopGroups(
    double lat,
    double lon, {
    int radiusMeters = 1500,
    int limit = 40,
  }) async {
    try {
      final json = await _getJson(
        '/v1/stop-groups',
        query: {
          'lat': lat.toStringAsFixed(6),
          'lon': lon.toStringAsFixed(6),
          'radius': radiusMeters.toString(),
          'limit': limit.toString(),
        },
        timeout: const Duration(seconds: 7),
      );
      final list = (json['stop_groups'] as List<dynamic>?) ?? const [];
      return list
          .map((e) => StopGroup.fromJson(e as Map<String, dynamic>))
          .toList();
    } on ApiException catch (e) {
      if (!_isConnectivityFailure(e)) rethrow;
      // Offline fallback: calculate nearby stops from full offline DB or cached stop groups.
      final all = _bundleDb?.stopGroups ?? _cachedAllGroups ?? await fetchAllStopGroups();
      final origin = LatLng(lat, lon);
      final nearby = <StopGroup>[];
      for (final g in all) {
        final d = _geoDistance.as(LengthUnit.Meter, origin, LatLng(g.lat, g.lon));
        if (d <= radiusMeters) {
          nearby.add(
            StopGroup(
              groupId: g.groupId,
              name: g.name,
              operators: g.operators,
              lat: g.lat,
              lon: g.lon,
              stopCount: g.stopCount,
              platforms: g.platforms,
              distanceMeters: d,
            ),
          );
        }
      }
      nearby.sort((a, b) => (a.distanceMeters ?? 0).compareTo(b.distanceMeters ?? 0));
      return nearby.take(limit).toList();
    }
  }

  String _encodeCanonicalSegment(String value) {
    final idx = value.indexOf(':');
    if (idx > 0) {
      final feed = Uri.encodeComponent(value.substring(0, idx));
      final raw = Uri.encodeComponent(value.substring(idx + 1));
      return '$feed:$raw';
    }
    return Uri.encodeComponent(value);
  }

  Future<StopGroupDetail> fetchStopGroupDetail(
    String groupId, {
    bool forceRefresh = false,
  }) async {
    await _ensureBundleLoadedForRead(forceRefresh: forceRefresh);
    final localDetail = _bundleDb?.getStopGroupDetail(groupId);
    if (localDetail != null && (!forceRefresh || isOffline.value)) {
      return localDetail;
    }

    try {
      final json = await _fetchStaticJson(
        namespace: 'stop_detail',
        key: groupId,
        path: '/v1/stop-groups/${_encodeCanonicalSegment(groupId)}',
        forceRefresh: forceRefresh,
      );
      return StopGroupDetail.fromJson(json);
    } on ApiException catch (e) {
      if (_isConnectivityFailure(e) && localDetail != null) {
        return localDetail;
      }
      rethrow;
    }
  }

  Future<List<DepartureItem>> fetchStopGroupDepartures(
    String groupId, {
    List<String>? stopIds,
    String operatorFilter = '',
    int limit = 50,
    int windowMinutes = 1440,
    DateTime? at,
  }) async {
    await initOfflineBundle();
    final queryAt = at ?? DateTime.now();
    final sortedIds = [...?stopIds]..sort();
    final cacheKey = '$groupId|stops=${sortedIds.join(",")}|op=$operatorFilter';
    final query = <String, String>{
      'limit': limit.toString(),
      'window': windowMinutes.toString(),
      'at': queryAt.toUtc().toIso8601String(),
    };
    if (stopIds != null && stopIds.isNotEmpty) {
      query['stop_ids'] = stopIds.join(',');
    }
    if (operatorFilter.isNotEmpty) {
      query['operator'] = operatorFilter;
    }

    try {
      final json = await _getJson(
        '/v1/stop-groups/${_encodeCanonicalSegment(groupId)}/departures',
        query: query,
        timeout: const Duration(seconds: 7),
      );
      lastDeparturesFromCache = false;
      if (at == null) {
        unawaited(_cache.writeJson('departures', cacheKey, json));
      }
      final list = (json['departures'] as List<dynamic>?) ?? const [];
      return list
          .map((e) => DepartureItem.fromJson(e as Map<String, dynamic>))
          .toList();
    } on ApiException catch (e) {
      if (!_isConnectivityFailure(e)) rethrow;

      // Prefer computing directly from full local offline schedule DB so ANY stop works 24h offline.
      final offlineList = _bundleDb?.getStopGroupDepartures(
        groupId,
        stopIds: stopIds,
        operatorFilter: operatorFilter,
        limit: limit,
        windowMinutes: windowMinutes,
        at: queryAt,
      );
      if (offlineList != null) {
        lastDeparturesFromCache = true;
        return offlineList;
      }

      var cached = await _cache.readJson('departures', cacheKey);
      cached ??= await _cache.readJson('departures', '$groupId|stops=|op=');
      if (cached == null) rethrow;

      final cutoff = queryAt.subtract(const Duration(minutes: 2));
      final list = (cached.data['departures'] as List<dynamic>?) ?? const [];
      final items = <DepartureItem>[];
      for (final raw in list) {
        final dep = DepartureItem.fromJson(raw as Map<String, dynamic>);
        if (stopIds != null && stopIds.isNotEmpty && !stopIds.contains(dep.stopId)) {
          continue;
        }
        if (operatorFilter.isNotEmpty && dep.operatorId != operatorFilter) {
          continue;
        }
        if (dep.scheduledTime.isAfter(cutoff)) {
          items.add(dep.asOfflineScheduled());
        }
      }
      items.sort((a, b) => a.scheduledTime.compareTo(b.scheduledTime));
      lastDeparturesFromCache = true;
      return items.take(limit).toList();
    }
  }

  Future<List<RouteSummary>> fetchRoutes({bool forceRefresh = false}) async {
    await _ensureBundleLoadedForRead(forceRefresh: forceRefresh);
    if (_bundleDb != null && _bundleDb!.routes.isNotEmpty) {
      return _bundleDb!.routes;
    }
    if (!forceRefresh && _cachedRoutes != null) {
      return _cachedRoutes!;
    }
    final json = await _fetchStaticJson(
      namespace: 'catalog',
      key: 'routes_all',
      path: '/v1/routes',
      forceRefresh: forceRefresh,
    );
    final list = (json['routes'] as List<dynamic>?) ?? const [];
    final parsed = list
        .map((e) => RouteSummary.fromJson(e as Map<String, dynamic>))
        .toList();
    _cachedRoutes = parsed;
    return parsed;
  }

  Future<RouteTimetableResponse> fetchRouteTimetable(
    String routeId, {
    int? directionId,
    String? stopId,
    bool forceRefresh = false,
  }) async {
    await _ensureBundleLoadedForRead(forceRefresh: forceRefresh);
    final localTimetable = _bundleDb?.getRouteTimetable(
      routeId,
      directionId: directionId,
      stopId: stopId,
    );
    if (localTimetable != null && (!forceRefresh || isOffline.value)) {
      return localTimetable;
    }

    final query = <String, String>{};
    if (directionId != null) {
      query['direction_id'] = directionId.toString();
    }
    if (stopId != null && stopId.isNotEmpty) {
      query['stop_id'] = stopId;
    }
    final key = '$routeId|dir=${directionId ?? "default"}|stop=${stopId ?? ""}';
    try {
      final json = await _fetchStaticJson(
        namespace: 'timetable',
        key: key,
        path: '/v1/routes/${_encodeCanonicalSegment(routeId)}/timetable',
        query: query,
        forceRefresh: forceRefresh,
      );
      return RouteTimetableResponse.fromJson(json);
    } on ApiException catch (e) {
      if (_isConnectivityFailure(e) && localTimetable != null) {
        return localTimetable;
      }
      rethrow;
    }
  }

  Future<TripResponse> fetchTrip(
    String tripId, {
    String? serviceDate,
    bool includeShape = true,
  }) async {
    await initOfflineBundle();
    final query = <String, String>{
      'include_shape': includeShape.toString(),
    };
    if (serviceDate != null && serviceDate.isNotEmpty) {
      query['service_date'] = serviceDate;
    }
    final cacheKey = '$tripId|${serviceDate ?? "today"}';
    try {
      final json = await _getJson(
        '/v1/trips/${_encodeCanonicalSegment(tripId)}',
        query: query,
        timeout: const Duration(seconds: 7),
      );
      lastTripFromCache = false;
      unawaited(_cache.writeJson('trips', cacheKey, json));
      return TripResponse.fromJson(json);
    } on ApiException catch (e) {
      if (!_isConnectivityFailure(e)) rethrow;
      final cached = await _cache.readJson('trips', cacheKey);
      if (cached != null) {
        final sanitized = Map<String, dynamic>.from(cached.data);
        sanitized['vehicle'] = null;
        if (sanitized['trip'] is Map<String, dynamic>) {
          final t = Map<String, dynamic>.from(sanitized['trip'] as Map<String, dynamic>);
          t['has_live_location'] = false;
          sanitized['trip'] = t;
        }
        lastTripFromCache = true;
        return TripResponse.fromJson(sanitized);
      }

      final offlineTrip = _bundleDb?.getTrip(tripId, serviceDate: serviceDate);
      if (offlineTrip != null) {
        lastTripFromCache = true;
        return offlineTrip;
      }
      rethrow;
    }
  }

  Future<List<LiveVehicle>> fetchVehicles({String operatorFilter = ''}) async {
    final query = <String, String>{};
    if (operatorFilter.isNotEmpty) {
      query['operator'] = operatorFilter;
    }
    final json = await _getJson(
      '/v1/vehicles',
      query: query,
      timeout: const Duration(seconds: 7),
    );
    final list = (json['vehicles'] as List<dynamic>?) ?? const [];
    return list
        .map((e) => LiveVehicle.fromJson(e as Map<String, dynamic>))
        .toList();
  }

  Future<List<ServiceAlert>> fetchAlerts() async {
    try {
      final json = await _getJson(
        '/v1/alerts',
        timeout: const Duration(seconds: 7),
      );
      unawaited(_cache.writeJson('alerts', 'latest', json));
      final list = (json['alerts'] as List<dynamic>?) ?? const [];
      return list
          .map((e) => ServiceAlert.fromJson(e as Map<String, dynamic>))
          .toList();
    } on ApiException catch (e) {
      if (!_isConnectivityFailure(e)) rethrow;
      final cached = await _cache.readJson('alerts', 'latest');
      if (cached == null) rethrow;
      final list = (cached.data['alerts'] as List<dynamic>?) ?? const [];
      return list
          .map((e) => ServiceAlert.fromJson(e as Map<String, dynamic>))
          .toList();
    }
  }
}

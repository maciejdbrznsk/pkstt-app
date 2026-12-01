import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';
import '../models/transit_models.dart';
import '../utils/transit_format.dart';

/// Fully offline in-memory relational transit database decoded from `/v1/offline-bundle?format=gz`.
/// Evaluates stop groups, bay variants, 24h departures, route timetables, and trip stop sequences
/// directly on-device using compact typed arrays and CSR reverse indexes.
class OfflineScheduleDb {
  OfflineScheduleDb._internal(
    this.version,
    this.timezone,
    this.feeds,
    this.stopGroups,
    this._groupIdxById,
    this._groupStopIndices,
    this._stopFeedIdx,
    this._stopRawId,
    this._stopCanonicalId,
    this._stopGroupIdx,
    this._stopName,
    this._stopCode,
    this._stopPlatformCode,
    this._stopIsOnDemand,
    this._stopLat,
    this._stopLon,
    this._stopIdxByCanonicalId,
    this.routes,
    this._routeIdxById,
    this._serviceFeedIdx,
    this._serviceId,
    this._calendarDates,
    this._tripFeedIdx,
    this._tripCanonicalId,
    this._tripRouteIdx,
    this._tripSvcIdx,
    this._tripHeadsign,
    this._tripDirId,
    this._tripBrigade,
    this._tripWheelchair,
    this._tripShapeId,
    this._tripIdxByCanonicalId,
    this._tripStStart,
    this._stStopIdx,
    this._stSeq,
    this._stArrSecs,
    this._stDepSecs,
    this._stFlags,
    this._routeTripIndices,
    this._stopCallStart,
    this._stopCallTripIdx,
    this._stopCallStPos,
  );

  final String version;
  final String timezone;
  final List<String> feeds;
  final List<StopGroup> stopGroups;
  final List<RouteSummary> routes;

  final Map<String, int> _groupIdxById;
  final List<List<int>> _groupStopIndices;

  final Uint8List _stopFeedIdx;
  final List<String> _stopRawId;
  final List<String> _stopCanonicalId;
  final Int32List _stopGroupIdx;
  final List<String> _stopName;
  final List<String> _stopCode;
  final List<String> _stopPlatformCode;
  final Uint8List _stopIsOnDemand;
  final Float64List _stopLat;
  final Float64List _stopLon;
  final Map<String, int> _stopIdxByCanonicalId;

  final Map<String, int> _routeIdxById;
  final Uint8List _serviceFeedIdx;
  final List<String> _serviceId;
  final Map<String, List<int>> _calendarDates;

  final Uint8List _tripFeedIdx;
  final List<String> _tripCanonicalId;
  final Int32List _tripRouteIdx;
  final Int32List _tripSvcIdx;
  final List<String> _tripHeadsign;
  final Int32List _tripDirId;
  final List<String> _tripBrigade;
  final Uint8List _tripWheelchair;
  final List<String> _tripShapeId;
  final Map<String, int> _tripIdxByCanonicalId;

  final Uint32List _tripStStart;
  final Int32List _stStopIdx;
  final Int32List _stSeq;
  final Int32List _stArrSecs;
  final Int32List _stDepSecs;
  final Uint8List _stFlags;

  final List<List<int>> _routeTripIndices;
  final Uint32List _stopCallStart;
  final Int32List _stopCallTripIdx;
  final Int32List _stopCallStPos;

  /// Parses gzipped offline bundle off the UI thread via `Isolate.run`.
  static Future<OfflineScheduleDb> decodeGzipped(Uint8List gzBytes) {
    return Isolate.run(() => _parseBundleSync(gzBytes));
  }

  static OfflineScheduleDb _parseBundleSync(Uint8List gzBytes) {
    final decoded = utf8.decode(gzip.decode(gzBytes));
    final raw = jsonDecode(decoded) as Map<String, dynamic>;

    final version = (raw['v'] as String?) ?? '';
    final timezone = (raw['tz'] as String?) ?? 'Europe/Warsaw';
    final feeds = ((raw['feeds'] as List<dynamic>?) ?? const ['ztm', 'pks']).cast<String>();

    // 1. Stop groups
    final rawGroups = (raw['stop_groups'] as List<dynamic>?) ?? const [];
    final groupCount = rawGroups.length;
    final stopGroups = List<StopGroup>.filled(
      groupCount,
      const StopGroup(
        groupId: '',
        name: '',
        operators: [],
        lat: 0,
        lon: 0,
        stopCount: 0,
        platforms: [],
      ),
      growable: false,
    );
    final groupIdxById = <String, int>{};
    final groupStopIndices = List<List<int>>.generate(groupCount, (_) => <int>[]);

    for (var i = 0; i < groupCount; i++) {
      final row = rawGroups[i] as List<dynamic>;
      final gid = row[0] as String;
      final name = row[1] as String;
      final lat = (row[2] as num).toDouble();
      final lon = (row[3] as num).toDouble();
      final opsMask = (row[4] as num).toInt();
      final ops = <String>[];
      for (var bit = 0; bit < feeds.length; bit++) {
        if ((opsMask & (1 << bit)) != 0) {
          ops.add(feeds[bit]);
        }
      }
      groupIdxById[gid] = i;
      stopGroups[i] = StopGroup(
        groupId: gid,
        name: name,
        operators: ops,
        lat: lat,
        lon: lon,
        stopCount: 0,
        platforms: const [],
      );
    }

    // 2. Stops
    final rawStops = (raw['stops'] as List<dynamic>?) ?? const [];
    final stopCount = rawStops.length;
    final stopFeedIdx = Uint8List(stopCount);
    final stopRawId = List<String>.filled(stopCount, '');
    final stopCanonicalId = List<String>.filled(stopCount, '');
    final stopGroupIdx = Int32List(stopCount);
    final stopName = List<String>.filled(stopCount, '');
    final stopCode = List<String>.filled(stopCount, '');
    final stopPlatformCode = List<String>.filled(stopCount, '');
    final stopIsOnDemand = Uint8List(stopCount);
    final stopLat = Float64List(stopCount);
    final stopLon = Float64List(stopCount);
    final stopIdxByCanonicalId = <String, int>{};

    for (var i = 0; i < stopCount; i++) {
      final row = rawStops[i] as List<dynamic>;
      final fIdx = (row[0] as num).toInt();
      final rawId = row[1] as String;
      final gIdx = (row[2] as num).toInt();
      final canonical = '${feeds[fIdx]}:$rawId';
      stopFeedIdx[i] = fIdx;
      stopRawId[i] = rawId;
      stopCanonicalId[i] = canonical;
      stopGroupIdx[i] = gIdx;
      stopName[i] = row[3] as String;
      stopCode[i] = row[4] as String;
      stopPlatformCode[i] = row[5] as String;
      stopIsOnDemand[i] = (row[6] as num).toInt();
      stopLat[i] = (row[7] as num).toDouble();
      stopLon[i] = (row[8] as num).toDouble();
      stopIdxByCanonicalId[canonical] = i;
      if (gIdx >= 0 && gIdx < groupCount) {
        groupStopIndices[gIdx].add(i);
      }
    }

    // Finalize group stopCount from assigned stops.
    for (var i = 0; i < groupCount; i++) {
      final prev = stopGroups[i];
      stopGroups[i] = StopGroup(
        groupId: prev.groupId,
        name: prev.name,
        operators: prev.operators,
        lat: prev.lat,
        lon: prev.lon,
        stopCount: groupStopIndices[i].length,
        platforms: const [],
      );
    }

    // 3. Routes
    final rawRoutes = (raw['routes'] as List<dynamic>?) ?? const [];
    final routeCount = rawRoutes.length;
    final routes = List<RouteSummary>.filled(
      routeCount,
      const RouteSummary(
        id: '',
        operatorId: '',
        shortName: '',
        longName: '',
        routeType: 3,
        color: '',
        textColor: '',
      ),
      growable: false,
    );
    final routeIdxById = <String, int>{};
    final routeTripIndices = List<List<int>>.generate(routeCount, (_) => <int>[]);

    for (var i = 0; i < routeCount; i++) {
      final row = rawRoutes[i] as List<dynamic>;
      final op = feeds[(row[0] as num).toInt()];
      final rawId = row[1] as String;
      final fullId = '$op:$rawId';
      routeIdxById[fullId] = i;
      routes[i] = RouteSummary(
        id: fullId,
        operatorId: op,
        shortName: row[2] as String,
        longName: row[3] as String,
        routeType: (row[4] as num).toInt(),
        color: row[5] as String,
        textColor: row[6] as String,
      );
    }

    // 4. Services & calendar dates
    final rawServices = (raw['services'] as List<dynamic>?) ?? const [];
    final serviceFeedIdx = Uint8List.fromList([
      for (final item in rawServices) ((item as List<dynamic>)[0] as num).toInt(),
    ]);
    final serviceId = List<String>.generate(
      rawServices.length,
      (i) => (rawServices[i] as List<dynamic>)[1] as String,
      growable: false,
    );
    final rawCal = (raw['calendar_dates'] as Map<String, dynamic>?) ?? const {};
    final calendarDates = <String, List<int>>{};
    rawCal.forEach((dateStr, val) {
      calendarDates[dateStr] = (val as List<dynamic>).cast<int>();
    });

    // 5. Trips & count total stop_times first for exact typed-array allocation
    final rawTrips = (raw['trips'] as List<dynamic>?) ?? const [];
    final tripCount = rawTrips.length;
    var totalStopTimes = 0;
    for (var i = 0; i < tripCount; i++) {
      final flat = (rawTrips[i] as List<dynamic>)[9] as List<dynamic>;
      totalStopTimes += flat.length ~/ 5;
    }

    final tripFeedIdx = Uint8List(tripCount);
    final tripCanonicalId = List<String>.filled(tripCount, '');
    final tripRouteIdx = Int32List(tripCount);
    final tripSvcIdx = Int32List(tripCount);
    final tripHeadsign = List<String>.filled(tripCount, '');
    final tripDirId = Int32List(tripCount);
    final tripBrigade = List<String>.filled(tripCount, '');
    final tripWheelchair = Uint8List(tripCount);
    final tripShapeId = List<String>.filled(tripCount, '');
    final tripIdxByCanonicalId = <String, int>{};

    final tripStStart = Uint32List(tripCount + 1);
    final stStopIdx = Int32List(totalStopTimes);
    final stSeq = Int32List(totalStopTimes);
    final stArrSecs = Int32List(totalStopTimes);
    final stDepSecs = Int32List(totalStopTimes);
    final stFlags = Uint8List(totalStopTimes);
    final stopCallCounts = Int32List(stopCount);

    var stCursor = 0;
    for (var tIdx = 0; tIdx < tripCount; tIdx++) {
      final row = rawTrips[tIdx] as List<dynamic>;
      final fIdx = (row[0] as num).toInt();
      final feed = feeds[fIdx];
      final canonicalTid = '$feed:${row[1] as String}';
      final rIdx = (row[2] as num).toInt();
      final rawShape = row[8] as String;

      tripFeedIdx[tIdx] = fIdx;
      tripCanonicalId[tIdx] = canonicalTid;
      tripRouteIdx[tIdx] = rIdx;
      tripSvcIdx[tIdx] = (row[3] as num).toInt();
      tripHeadsign[tIdx] = row[4] as String;
      tripDirId[tIdx] = (row[5] as num).toInt();
      tripBrigade[tIdx] = row[6] as String;
      tripWheelchair[tIdx] = (row[7] as num).toInt();
      tripShapeId[tIdx] = rawShape.isEmpty ? '' : '$feed:$rawShape';
      tripIdxByCanonicalId[canonicalTid] = tIdx;

      if (rIdx >= 0 && rIdx < routeCount) {
        routeTripIndices[rIdx].add(tIdx);
      }

      tripStStart[tIdx] = stCursor;
      final flat = row[9] as List<dynamic>;
      final callLen = flat.length ~/ 5;
      for (var k = 0; k < callLen; k++) {
        final base = k * 5;
        final sIdx = (flat[base] as num).toInt();
        stStopIdx[stCursor] = sIdx;
        stSeq[stCursor] = (flat[base + 1] as num).toInt();
        stArrSecs[stCursor] = (flat[base + 2] as num).toInt();
        stDepSecs[stCursor] = (flat[base + 3] as num).toInt();
        stFlags[stCursor] = (flat[base + 4] as num).toInt();
        if (sIdx >= 0 && sIdx < stopCount) {
          stopCallCounts[sIdx]++;
        }
        stCursor++;
      }
    }
    tripStStart[tripCount] = stCursor;

    // 6. Build Compressed Sparse Row (CSR) reverse index: stopIdx -> (tripIdx, stPos)
    final stopCallStart = Uint32List(stopCount + 1);
    var running = 0;
    for (var s = 0; s < stopCount; s++) {
      stopCallStart[s] = running;
      running += stopCallCounts[s];
    }
    stopCallStart[stopCount] = running;

    final stopCallTripIdx = Int32List(running);
    final stopCallStPos = Int32List(running);
    final stopWritePos = Int32List.fromList(stopCallStart.sublist(0, stopCount));

    for (var tIdx = 0; tIdx < tripCount; tIdx++) {
      final start = tripStStart[tIdx];
      final end = tripStStart[tIdx + 1];
      for (var pos = start; pos < end; pos++) {
        final sIdx = stStopIdx[pos];
        if (sIdx >= 0 && sIdx < stopCount) {
          final dst = stopWritePos[sIdx]++;
          stopCallTripIdx[dst] = tIdx;
          stopCallStPos[dst] = pos;
        }
      }
    }

    return OfflineScheduleDb._internal(
      version,
      timezone,
      feeds,
      stopGroups,
      groupIdxById,
      groupStopIndices,
      stopFeedIdx,
      stopRawId,
      stopCanonicalId,
      stopGroupIdx,
      stopName,
      stopCode,
      stopPlatformCode,
      stopIsOnDemand,
      stopLat,
      stopLon,
      stopIdxByCanonicalId,
      routes,
      routeIdxById,
      serviceFeedIdx,
      serviceId,
      calendarDates,
      tripFeedIdx,
      tripCanonicalId,
      tripRouteIdx,
      tripSvcIdx,
      tripHeadsign,
      tripDirId,
      tripBrigade,
      tripWheelchair,
      tripShapeId,
      tripIdxByCanonicalId,
      tripStStart,
      stStopIdx,
      stSeq,
      stArrSecs,
      stDepSecs,
      stFlags,
      routeTripIndices,
      stopCallStart,
      stopCallTripIdx,
      stopCallStPos,
    );
  }

  StopGroupDetail? getStopGroupDetail(String groupId) {
    final gIdx = _groupIdxById[groupId];
    if (gIdx == null) return null;
    final group = stopGroups[gIdx];
    final stopIndices = _groupStopIndices[gIdx];

    final platforms = <StopPlatform>[];
    for (final sIdx in stopIndices) {
      final dirMap = <String, _DirAcc>{};
      final cStart = _stopCallStart[sIdx];
      final cEnd = _stopCallStart[sIdx + 1];
      for (var c = cStart; c < cEnd; c++) {
        final tIdx = _stopCallTripIdx[c];
        final pos = _stopCallStPos[c];
        final pickupType = _stFlags[pos] & 3;
        if (pickupType == 1 || pos + 1 >= _tripStStart[tIdx + 1]) {
          continue;
        }
        final rIdx = _tripRouteIdx[tIdx];
        final rt = routes[rIdx];
        final hs = _tripHeadsign[tIdx].isNotEmpty ? _tripHeadsign[tIdx] : rt.longName;
        final key = '${rt.id}|$hs';
        final existing = dirMap[key];
        if (existing != null) {
          existing.count++;
        } else {
          dirMap[key] = _DirAcc(
            operatorId: rt.operatorId,
            routeId: rt.id,
            routeShortName: rt.shortName,
            routeColor: rt.color,
            headsign: hs,
            count: 1,
          );
        }
      }
      final sampleDirs = dirMap.values.toList()
        ..sort((a, b) {
          final cntCmp = b.count.compareTo(a.count);
          if (cntCmp != 0) return cntCmp;
          return compareLineNumbers(a.routeShortName, b.routeShortName);
        });

      platforms.add(
        StopPlatform(
          id: _stopCanonicalId[sIdx],
          operatorId: feeds[_stopFeedIdx[sIdx]],
          name: _stopName[sIdx],
          code: _stopCode[sIdx],
          platformCode: _stopPlatformCode[sIdx],
          isOnDemand: _stopIsOnDemand[sIdx] == 1,
          lat: _stopLat[sIdx],
          lon: _stopLon[sIdx],
          sampleDirections: [
            for (final d in sampleDirs)
              SampleDirection(
                operatorId: d.operatorId,
                routeId: d.routeId,
                routeShortName: d.routeShortName,
                routeColor: d.routeColor,
                headsign: d.headsign,
                tripCount: d.count,
              ),
          ],
        ),
      );
    }

    final bays = _buildBays(group.name, platforms);
    return StopGroupDetail(
      group: StopGroup(
        groupId: group.groupId,
        name: group.name,
        operators: group.operators,
        lat: group.lat,
        lon: group.lon,
        stopCount: group.stopCount,
        platforms: platforms,
      ),
      bays: bays,
    );
  }

  List<StopBay> _buildBays(String groupName, List<StopPlatform> platforms) {
    final accs = <_BayAcc>[];
    for (final p in platforms) {
      _BayAcc? target;
      for (final a in accs) {
        final sameCode = p.platformCode.isNotEmpty && a.platformCode == p.platformCode;
        final dist = haversineMeters(a.lat, a.lon, p.lat, p.lon);
        if ((sameCode && dist <= 45.0) ||
            (p.platformCode.isEmpty && a.platformCode.isEmpty && dist <= 20.0)) {
          target = a;
          break;
        }
      }
      if (target == null) {
        final bayId = p.platformCode.isNotEmpty ? p.platformCode : p.id;
        final label = p.platformCode.isNotEmpty ? '$groupName ${p.platformCode}' : p.name;
        target = _BayAcc(
          bayId: bayId,
          label: label,
          platformCode: p.platformCode,
          lat: p.lat,
          lon: p.lon,
        );
        accs.add(target);
      } else {
        final n = target.stopIds.length.toDouble();
        target.lat = (target.lat * n + p.lat) / (n + 1);
        target.lon = (target.lon * n + p.lon) / (n + 1);
      }

      target.stopIds.add(p.id);
      if (p.isOnDemand) target.isOnDemand = true;
      target.operators.add(p.operatorId);
      for (final d in p.sampleDirections) {
        final k = '${d.operatorId}|${d.routeShortName}|${d.headsign}';
        final existing = target.dirMap[k];
        if (existing != null) {
          existing.count += d.tripCount;
        } else {
          target.dirMap[k] = _DirAcc(
            operatorId: d.operatorId,
            routeId: d.routeId,
            routeShortName: d.routeShortName,
            routeColor: d.routeColor,
            headsign: d.headsign,
            count: d.tripCount,
          );
        }
      }
    }

    accs.sort((a, b) {
      final aHas = a.platformCode.isNotEmpty;
      final bHas = b.platformCode.isNotEmpty;
      if (aHas != bHas) return aHas ? -1 : 1;
      final c = a.platformCode.compareTo(b.platformCode);
      return c != 0 ? c : a.label.compareTo(b.label);
    });

    return [
      for (final a in accs)
        StopBay(
          bayId: a.bayId,
          label: a.label,
          platformCode: a.platformCode,
          operators: [
            if (a.operators.contains('ztm')) 'ztm',
            if (a.operators.contains('pks')) 'pks',
          ],
          stopIds: a.stopIds,
          isOnDemand: a.isOnDemand,
          lat: a.lat,
          lon: a.lon,
          sampleDirections: (a.dirMap.values.toList()
                ..sort((x, y) {
                  final cntCmp = y.count.compareTo(x.count);
                  if (cntCmp != 0) return cntCmp;
                  return compareLineNumbers(x.routeShortName, y.routeShortName);
                }))
              .take(8)
              .map(
                (d) => SampleDirection(
                  operatorId: d.operatorId,
                  routeId: d.routeId,
                  routeShortName: d.routeShortName,
                  routeColor: d.routeColor,
                  headsign: d.headsign,
                  tripCount: d.count,
                ),
              )
              .toList(),
        ),
    ];
  }

  List<DepartureItem>? getStopGroupDepartures(
    String groupId, {
    List<String>? stopIds,
    String operatorFilter = '',
    int limit = 50,
    int windowMinutes = 1440,
    DateTime? at,
  }) {
    final gIdx = _groupIdxById[groupId];
    if (gIdx == null) return null;

    final targetStops = <int>[];
    if (stopIds != null && stopIds.isNotEmpty) {
      for (final id in stopIds) {
        final sIdx = _stopIdxByCanonicalId[id];
        if (sIdx != null) targetStops.add(sIdx);
      }
    } else {
      targetStops.addAll(_groupStopIndices[gIdx]);
    }
    if (targetStops.isEmpty) return const [];

    final now = (at ?? DateTime.now()).toLocal();
    final windowEnd = now.add(Duration(minutes: windowMinutes));
    final cutoffPast = now.subtract(const Duration(minutes: 1));
    final baseDate = DateTime(now.year, now.month, now.day);

    final out = <DepartureItem>[];
    for (var offset = -1; offset <= 1; offset++) {
      final sd = DateTime(baseDate.year, baseDate.month, baseDate.day + offset);
      final svcDateStr = _formatYmd(sd);
      final activeSvcsList = _calendarDates[svcDateStr];
      if (activeSvcsList == null || activeSvcsList.isEmpty) continue;
      final activeSvcs = activeSvcsList.toSet();

      // GTFS noon - 12h handles DST transitions accurately.
      final noon = DateTime(sd.year, sd.month, sd.day, 12, 0);
      final origin = noon.subtract(const Duration(hours: 12));
      var minSec = now.difference(origin).inSeconds - 60;
      if (minSec < 0) minSec = 0;
      final maxSec = windowEnd.difference(origin).inSeconds + 60;
      if (maxSec < 0) continue;

      for (final sIdx in targetStops) {
        final op = feeds[_stopFeedIdx[sIdx]];
        if (operatorFilter.isNotEmpty && op != operatorFilter) continue;

        final cStart = _stopCallStart[sIdx];
        final cEnd = _stopCallStart[sIdx + 1];
        for (var c = cStart; c < cEnd; c++) {
          final pos = _stopCallStPos[c];
          final depSecs = _stDepSecs[pos];
          if (depSecs < minSec || depSecs > maxSec) continue;
          if ((_stFlags[pos] & 3) == 1) continue; // pickup_type == 1

          final tIdx = _stopCallTripIdx[c];
          if (pos + 1 >= _tripStStart[tIdx + 1]) continue; // terminus drop-off only
          if (!activeSvcs.contains(_tripSvcIdx[tIdx])) continue;

          final scheduled = origin.add(Duration(seconds: depSecs));
          if (scheduled.isBefore(cutoffPast) || scheduled.isAfter(windowEnd)) {
            continue;
          }

          final rt = routes[_tripRouteIdx[tIdx]];
          out.add(
            DepartureItem(
              operatorId: op,
              stopId: _stopCanonicalId[sIdx],
              stopName: _stopName[sIdx],
              platformCode: _stopPlatformCode[sIdx],
              routeId: rt.id,
              routeShortName: rt.shortName,
              routeColor: rt.color,
              routeTextColor: rt.textColor,
              tripId: _tripCanonicalId[tIdx],
              serviceDate: svcDateStr,
              headsign: _tripHeadsign[tIdx],
              brigade: _tripBrigade[tIdx],
              wheelchairAccessible: _tripWheelchair[tIdx] == 1,
              scheduledDeparture: _formatGtfsClock(depSecs),
              scheduledTime: scheduled,
              estimatedTime: scheduled,
              delaySeconds: null,
              isRealtime: false,
              hasLiveLocation: false,
              canceled: false,
              skipped: false,
              vehicleId: '',
            ),
          );
        }
      }
    }

    out.sort((a, b) {
      final tCmp = a.scheduledTime.compareTo(b.scheduledTime);
      if (tCmp != 0) return tCmp;
      return compareLineNumbers(a.routeShortName, b.routeShortName);
    });
    return out.length > limit ? out.sublist(0, limit) : out;
  }

  RouteTimetableResponse? getRouteTimetable(
    String routeId, {
    int? directionId,
    String? stopId,
  }) {
    final rIdx = _routeIdxById[routeId];
    if (rIdx == null) return null;
    final route = routes[rIdx];
    final tripIndices = _routeTripIndices[rIdx];

    if (tripIndices.isEmpty) {
      return RouteTimetableResponse(
        route: route,
        directions: const [],
        selectedDirectionId: 0,
        stops: const [],
        selectedStop: null,
        activeServiceIds: const [],
        dayTypes: const [],
        legend: const [],
      );
    }

    // Group directions
    final dirHeadsignCounts = <int, Map<String, int>>{};
    for (final tIdx in tripIndices) {
      final dId = _tripDirId[tIdx];
      final hs = _tripHeadsign[tIdx];
      final m = dirHeadsignCounts.putIfAbsent(dId, () => <String, int>{});
      m[hs] = (m[hs] ?? 0) + 1;
    }

    final sortedDirIds = dirHeadsignCounts.keys.toList()..sort();
    final directions = <RouteDirection>[];
    for (final dId in sortedDirIds) {
      final hsEntries = dirHeadsignCounts[dId]!.entries.toList()
        ..sort((a, b) {
          final cntCmp = b.value.compareTo(a.value);
          return cntCmp != 0 ? cntCmp : a.key.compareTo(b.key);
        });
      final primaryHeadsign = hsEntries.first.key;
      final totalTrips = hsEntries.fold<int>(0, (acc, e) => acc + e.value);
      final variants = [
        for (final e in hsEntries)
          if (e.key.isNotEmpty && e.key != primaryHeadsign) e.key,
      ];
      directions.add(
        RouteDirection(
          directionId: dId,
          headsign: primaryHeadsign,
          variantHeadsigns: variants,
          tripCount: totalTrips,
        ),
      );
    }

    final selectedDir = (directionId != null && dirHeadsignCounts.containsKey(directionId))
        ? directionId
        : directions.first.directionId;

    // Collect trips in selectedDir, find longest backbone trip and union of all stops
    final dirTrips = <int>[];
    var longestTripIdx = -1;
    var maxStops = -1;
    for (final tIdx in tripIndices) {
      if (_tripDirId[tIdx] != selectedDir) continue;
      dirTrips.add(tIdx);
      final len = _tripStStart[tIdx + 1] - _tripStStart[tIdx];
      if (len > maxStops ||
          (len == maxStops &&
              longestTripIdx >= 0 &&
              _tripCanonicalId[tIdx].compareTo(_tripCanonicalId[longestTripIdx]) < 0)) {
        maxStops = len;
        longestTripIdx = tIdx;
      }
    }

    final backboneSeqByStop = <int, int>{};
    if (longestTripIdx >= 0) {
      final start = _tripStStart[longestTripIdx];
      final end = _tripStStart[longestTripIdx + 1];
      for (var pos = start; pos < end; pos++) {
        backboneSeqByStop.putIfAbsent(_stStopIdx[pos], () => _stSeq[pos]);
      }
    }

    final minSeqByStop = <int, int>{};
    final hasNonTerminus = <int, bool>{};
    for (final tIdx in dirTrips) {
      final start = _tripStStart[tIdx];
      final end = _tripStStart[tIdx + 1];
      for (var pos = start; pos < end; pos++) {
        final sIdx = _stStopIdx[pos];
        final seq = _stSeq[pos];
        final prevMin = minSeqByStop[sIdx];
        if (prevMin == null || seq < prevMin) {
          minSeqByStop[sIdx] = seq;
        }
        final canPickUp = (_stFlags[pos] & 3) != 1;
        if (canPickUp && pos + 1 < end) {
          hasNonTerminus[sIdx] = true;
        }
      }
    }

    final sortedStopIndices = minSeqByStop.keys.toList()
      ..sort((a, b) {
        final aBack = backboneSeqByStop[a];
        final bBack = backboneSeqByStop[b];
        if ((aBack == null) != (bBack == null)) {
          return aBack != null ? -1 : 1;
        }
        final sortA = aBack ?? (100000 + minSeqByStop[a]!);
        final sortB = bBack ?? (100000 + minSeqByStop[b]!);
        if (sortA != sortB) return sortA.compareTo(sortB);
        return _stopRawId[a].compareTo(_stopRawId[b]);
      });

    final stops = <TimetableRouteStop>[];
    final stopByIdx = <int, TimetableRouteStop>{};
    for (var i = 0; i < sortedStopIndices.length; i++) {
      final sIdx = sortedStopIndices[i];
      final gIdx = _stopGroupIdx[sIdx];
      final trs = TimetableRouteStop(
        stopSequence: i + 1,
        stopId: _stopCanonicalId[sIdx],
        groupId: gIdx >= 0 ? stopGroups[gIdx].groupId : '',
        name: _stopName[sIdx],
        platformCode: _stopPlatformCode[sIdx],
        isOnDemand: _stopIsOnDemand[sIdx] == 1,
        isTerminus: hasNonTerminus[sIdx] != true,
        lat: _stopLat[sIdx],
        lon: _stopLon[sIdx],
      );
      stops.add(trs);
      stopByIdx[sIdx] = trs;
    }

    TimetableRouteStop? selectedStop;
    int? selectedStopIdx;
    if (stopId != null && stopId.isNotEmpty) {
      final sIdx = _stopIdxByCanonicalId[stopId];
      if (sIdx != null && stopByIdx.containsKey(sIdx)) {
        selectedStop = stopByIdx[sIdx];
        selectedStopIdx = sIdx;
      }
    }
    if (selectedStop == null && sortedStopIndices.isNotEmpty) {
      var pickIdx = sortedStopIndices.first;
      for (final sIdx in sortedStopIndices) {
        if (stopByIdx[sIdx]!.isTerminus == false) {
          pickIdx = sIdx;
          break;
        }
      }
      selectedStopIdx = pickIdx;
      selectedStop = stopByIdx[pickIdx];
    }

    final today = DateTime.now().toLocal();
    final activeSvcIdxSet = (_calendarDates[_formatYmd(today)] ?? const []).toSet();
    final activeSvcNames = <String>{
      for (final svcIdx in activeSvcIdxSet)
        if (svcIdx >= 0 &&
            svcIdx < _serviceFeedIdx.length &&
            feeds[_serviceFeedIdx[svcIdx]] == route.operatorId)
          _serviceId[svcIdx],
    }.toList();

    final rawDeps = <_RawTimetableDep>[];
    if (selectedStopIdx != null) {
      for (final tIdx in dirTrips) {
        final start = _tripStStart[tIdx];
        final end = _tripStStart[tIdx + 1];
        if (end <= start) continue;
        final destStopIdx = _stStopIdx[end - 1];
        final destStopName = _stopName[destStopIdx];
        final svcName = _serviceId[_tripSvcIdx[tIdx]];
        final activeToday = activeSvcIdxSet.contains(_tripSvcIdx[tIdx]);

        for (var pos = start; pos < end - 1; pos++) {
          if (_stStopIdx[pos] != selectedStopIdx) continue;
          if ((_stFlags[pos] & 3) == 1) continue;
          rawDeps.add(
            _RawTimetableDep(
              tripId: _tripCanonicalId[tIdx],
              serviceId: svcName,
              activeToday: activeToday,
              headsign: _tripHeadsign[tIdx],
              destStopName: destStopName,
              departureSecs: _stDepSecs[pos],
              wheelchairAccessible: _tripWheelchair[tIdx] == 1,
            ),
          );
        }
      }
    }

    final (dayTypes, legend) = _buildTimetableDays(rawDeps);

    return RouteTimetableResponse(
      route: route,
      directions: directions,
      selectedDirectionId: selectedDir,
      stops: stops,
      selectedStop: selectedStop,
      activeServiceIds: activeSvcNames,
      dayTypes: dayTypes,
      legend: legend,
    );
  }

  (List<TimetableDay>, List<TimetableLegendItem>) _buildTimetableDays(
    List<_RawTimetableDep> deps,
  ) {
    if (deps.isEmpty) {
      return (const <TimetableDay>[], const <TimetableLegendItem>[]);
    }

    final variantCounts = <String, int>{};
    final variantMeta = <String, (String headsign, String dest)>{};
    final activeBySvc = <String, bool>{};
    var hasPW = false;

    for (final d in deps) {
      final k = '${d.headsign}\x00${d.destStopName}';
      variantCounts[k] = (variantCounts[k] ?? 0) + 1;
      variantMeta.putIfAbsent(k, () => (d.headsign, d.destStopName));
      activeBySvc[d.serviceId] = (activeBySvc[d.serviceId] ?? false) || d.activeToday;
      if (d.serviceId == 'PW') hasPW = true;
    }

    String primaryKey = '';
    var maxCnt = -1;
    variantCounts.forEach((k, cnt) {
      final m = variantMeta[k]!;
      final pm = primaryKey.isEmpty ? ('', '') : variantMeta[primaryKey]!;
      if (cnt > maxCnt ||
          (cnt == maxCnt &&
              (m.$1.compareTo(pm.$1) < 0 ||
                  (m.$1 == pm.$1 && m.$2.compareTo(pm.$2) < 0)))) {
        maxCnt = cnt;
        primaryKey = k;
      }
    });

    final nonPrimary = [
      for (final k in variantCounts.keys)
        if (k != primaryKey) k,
    ]..sort((a, b) {
        final cntCmp = variantCounts[b]!.compareTo(variantCounts[a]!);
        if (cntCmp != 0) return cntCmp;
        final ma = variantMeta[a]!;
        final mb = variantMeta[b]!;
        final hCmp = ma.$1.compareTo(mb.$1);
        return hCmp != 0 ? hCmp : ma.$2.compareTo(mb.$2);
      });

    final codeByKey = <String, String>{};
    final legend = <TimetableLegendItem>[];
    for (var i = 0; i < nonPrimary.length; i++) {
      final k = nonPrimary[i];
      final code = i < 26 ? String.fromCharCode(65 + i) : 'V${i + 1}';
      codeByKey[k] = code;
      final meta = variantMeta[k]!;
      var desc = meta.$1.isNotEmpty ? meta.$1 : meta.$2;
      if (meta.$2.isNotEmpty && desc.toLowerCase() != meta.$2.toLowerCase()) {
        desc = 'Kurs do: $desc (przystanek końcowy: ${meta.$2})';
      } else if (desc.isNotEmpty) {
        desc = 'Kurs do: $desc';
      } else {
        desc = 'Wariant trasy';
      }
      legend.add(TimetableLegendItem(code: code, description: desc));
    }

    final bySvcHour = <String, Map<int, List<TimetableEntry>>>{};
    for (final d in deps) {
      final hr = d.departureSecs ~/ 3600;
      final min = (d.departureSecs % 3600) ~/ 60;
      final dispHr = hr % 24;
      final k = '${d.headsign}\x00${d.destStopName}';
      final code = codeByKey[k] ?? '';
      bySvcHour
          .putIfAbsent(d.serviceId, () => <int, List<TimetableEntry>>{})
          .putIfAbsent(hr, () => <TimetableEntry>[])
          .add(
            TimetableEntry(
              tripId: d.tripId,
              hour: hr,
              displayHour: dispHr,
              minute: min,
              time: '${dispHr.toString().padLeft(2, '0')}:${min.toString().padLeft(2, '0')}',
              variantCode: code,
              headsign: d.headsign,
              wheelchairAccessible: d.wheelchairAccessible,
            ),
          );
    }

    final serviceIds = activeBySvc.keys.toList()
      ..sort((a, b) {
        final da = _describeServiceId(a, hasPW);
        final db = _describeServiceId(b, hasPW);
        if (da.$3 != db.$3) return da.$3.compareTo(db.$3);
        return a.compareTo(b);
      });

    final dayTypes = <TimetableDay>[];
    for (final sid in serviceIds) {
      final desc = _describeServiceId(sid, hasPW);
      final hrMap = bySvcHour[sid] ?? const {};
      final hrs = hrMap.keys.toList()..sort();
      final hourRows = <TimetableHourRow>[];
      for (final hr in hrs) {
        final entries = [...hrMap[hr]!]..sort((a, b) {
            final mCmp = a.minute.compareTo(b.minute);
            return mCmp != 0 ? mCmp : a.tripId.compareTo(b.tripId);
          });
        hourRows.add(
          TimetableHourRow(
            hour: hr,
            displayHour: hr % 24,
            departures: entries,
          ),
        );
      }
      dayTypes.add(
        TimetableDay(
          serviceId: sid,
          label: desc.$1,
          shortLabel: desc.$2,
          activeToday: activeBySvc[sid] ?? false,
          hours: hourRows,
        ),
      );
    }

    return (dayTypes, legend);
  }

  (String label, String shortLabel, int order) _describeServiceId(String sid, bool hasPW) {
    switch (sid.trim().toUpperCase()) {
      case 'PS':
        if (hasPW) {
          return ('Dni robocze (nauka szkolna)', 'Rob. szkolne', 1);
        }
        return ('Dni robocze', 'Robocze', 1);
      case 'PW':
        return ('Dni robocze (ferie / wakacje)', 'Rob. wolne', 2);
      case 'SS':
        return ('Soboty', 'Sobota', 3);
      case 'NS':
        return ('Niedziele i święta', 'Niedz. / Św.', 4);
      default:
        return (sid, sid, 9);
    }
  }

  TripResponse? getTrip(String tripId, {String? serviceDate}) {
    final tIdx = _tripIdxByCanonicalId[tripId];
    if (tIdx == null) return null;

    final start = _tripStStart[tIdx];
    final end = _tripStStart[tIdx + 1];
    var maxDepSecs = 0;
    for (var pos = start; pos < end; pos++) {
      if (_stDepSecs[pos] > maxDepSecs) {
        maxDepSecs = _stDepSecs[pos];
      }
    }

    final now = DateTime.now().toLocal();
    DateTime svcDate;
    final parsedExplicit =
        serviceDate != null && serviceDate.isNotEmpty ? DateTime.tryParse(serviceDate) : null;
    if (parsedExplicit != null) {
      svcDate = DateTime(parsedExplicit.year, parsedExplicit.month, parsedExplicit.day);
    } else if (now.hour < 6 && maxDepSecs >= 24 * 3600) {
      svcDate = DateTime(now.year, now.month, now.day - 1);
    } else {
      svcDate = DateTime(now.year, now.month, now.day);
    }

    final noon = DateTime(svcDate.year, svcDate.month, svcDate.day, 12, 0);
    final origin = noon.subtract(const Duration(hours: 12));

    final stops = <TripStopCall>[];
    for (var pos = start; pos < end; pos++) {
      final sIdx = _stStopIdx[pos];
      final gIdx = _stopGroupIdx[sIdx];
      final arrSecs = _stArrSecs[pos];
      final depSecs = _stDepSecs[pos];
      final flags = _stFlags[pos];
      final schedArr = origin.add(Duration(seconds: arrSecs));
      final schedDep = origin.add(Duration(seconds: depSecs));
      stops.add(
        TripStopCall(
          stopSequence: _stSeq[pos],
          stopId: _stopCanonicalId[sIdx],
          groupId: gIdx >= 0 ? stopGroups[gIdx].groupId : '',
          stopName: _stopName[sIdx],
          platformCode: _stopPlatformCode[sIdx],
          isOnDemand: _stopIsOnDemand[sIdx] == 1,
          lat: _stopLat[sIdx],
          lon: _stopLon[sIdx],
          pickupType: flags & 3,
          dropOffType: (flags >> 2) & 3,
          shapeDistTraveled: null,
          scheduledArrival: _formatGtfsClock(arrSecs),
          scheduledDeparture: _formatGtfsClock(depSecs),
          scheduledArrivalTime: schedArr,
          scheduledDepartureTime: schedDep,
          estimatedArrival: schedArr,
          estimatedDeparture: schedDep,
          delaySeconds: null,
          isRealtime: false,
          skipped: false,
        ),
      );
    }

    final rt = routes[_tripRouteIdx[tIdx]];
    return TripResponse(
      trip: TripDetail(
        id: _tripCanonicalId[tIdx],
        operatorId: feeds[_tripFeedIdx[tIdx]],
        routeId: rt.id,
        routeShortName: rt.shortName,
        routeColor: rt.color,
        headsign: _tripHeadsign[tIdx],
        directionId: _tripDirId[tIdx],
        brigade: _tripBrigade[tIdx],
        wheelchairAccessible: _tripWheelchair[tIdx] == 1,
        shapeId: _tripShapeId[tIdx],
        serviceDate: _formatYmd(svcDate),
        hasLiveLocation: false,
      ),
      vehicle: null,
      stops: stops,
      shape: const [],
    );
  }

  static String _formatYmd(DateTime d) =>
      '${d.year.toString().padLeft(4, '0')}-${d.month.toString().padLeft(2, '0')}-${d.day.toString().padLeft(2, '0')}';

  static String _formatGtfsClock(int totalSecs) {
    final h = totalSecs ~/ 3600;
    final m = (totalSecs % 3600) ~/ 60;
    final s = totalSecs % 60;
    return '${h.toString().padLeft(2, '0')}:${m.toString().padLeft(2, '0')}:${s.toString().padLeft(2, '0')}';
  }
}

class _DirAcc {
  _DirAcc({
    required this.operatorId,
    required this.routeId,
    required this.routeShortName,
    required this.routeColor,
    required this.headsign,
    required this.count,
  });

  final String operatorId;
  final String routeId;
  final String routeShortName;
  final String routeColor;
  final String headsign;
  int count;
}

class _BayAcc {
  _BayAcc({
    required this.bayId,
    required this.label,
    required this.platformCode,
    required this.lat,
    required this.lon,
  });

  final String bayId;
  final String label;
  final String platformCode;
  double lat;
  double lon;
  bool isOnDemand = false;
  final List<String> stopIds = [];
  final Set<String> operators = {};
  final Map<String, _DirAcc> dirMap = {};
}

class _RawTimetableDep {
  const _RawTimetableDep({
    required this.tripId,
    required this.serviceId,
    required this.activeToday,
    required this.headsign,
    required this.destStopName,
    required this.departureSecs,
    required this.wheelchairAccessible,
  });

  final String tripId;
  final String serviceId;
  final bool activeToday;
  final String headsign;
  final String destStopName;
  final int departureSecs;
  final bool wheelchairAccessible;
}

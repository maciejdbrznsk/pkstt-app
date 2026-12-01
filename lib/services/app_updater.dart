import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;
import 'package:package_info_plus/package_info_plus.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:url_launcher/url_launcher.dart';

class AppVersionTag {
  const AppVersionTag({
    required this.major,
    required this.minor,
    required this.patch,
    required this.build,
    required this.raw,
  });

  final int major;
  final int minor;
  final int patch;
  final int build;
  final String raw;

  String get displayVersion => build > 0 ? '$major.$minor.$patch+$build' : '$major.$minor.$patch';

  static AppVersionTag? tryParse(String input) {
    final cleaned = input.trim().replaceFirst(RegExp(r'^[vV]'), '');
    final m = RegExp(r'^(\d+)\.(\d+)(?:\.(\d+))?(?:\+(\d+))?').firstMatch(cleaned);
    if (m == null) return null;
    return AppVersionTag(
      major: int.parse(m.group(1)!),
      minor: int.parse(m.group(2)!),
      patch: m.group(3) != null ? int.parse(m.group(3)!) : 0,
      build: m.group(4) != null ? int.parse(m.group(4)!) : 0,
      raw: cleaned,
    );
  }

  bool isNewerThan(AppVersionTag other) {
    if (major != other.major) return major > other.major;
    if (minor != other.minor) return minor > other.minor;
    if (patch != other.patch) return patch > other.patch;
    if (build > 0 && other.build > 0) {
      return build > other.build;
    }
    return false;
  }
}

class AppUpdateRelease {
  const AppUpdateRelease({
    required this.tagName,
    required this.versionTag,
    required this.notes,
    required this.htmlUrl,
    this.apkDownloadUrl,
    this.apkSizeBytes,
    this.ipaDownloadUrl,
  });

  final String tagName;
  final AppVersionTag versionTag;
  final String notes;
  final String htmlUrl;
  final String? apkDownloadUrl;
  final int? apkSizeBytes;
  final String? ipaDownloadUrl;

  String get displayVersion => versionTag.displayVersion;
}

enum AppUpdateCheckStatus {
  upToDate,
  updateAvailable,
  snoozedOrSkipped,
  unavailable,
}

class AppUpdateCheckResult {
  const AppUpdateCheckResult({
    required this.status,
    required this.currentVersion,
    this.release,
    this.message,
  });

  final AppUpdateCheckStatus status;
  final AppVersionTag currentVersion;
  final AppUpdateRelease? release;
  final String? message;
}

enum UpdateDownloadPhase {
  idle,
  downloading,
  needsPermission,
  launchedInstaller,
  error,
}

class AppUpdateDownloadState {
  const AppUpdateDownloadState({
    this.phase = UpdateDownloadPhase.idle,
    this.progress = 0,
    this.receivedBytes = 0,
    this.totalBytes = 0,
    this.downloadedFilePath,
    this.errorMessage,
  });

  final UpdateDownloadPhase phase;
  final double progress;
  final int receivedBytes;
  final int totalBytes;
  final String? downloadedFilePath;
  final String? errorMessage;
}

/// Checks GitHub Releases for app updates, handles `Pomiń` / `Przypomnij później`,
/// performs in-app background APK download + install on Android, and integrates with
/// SideStore / AltStore on iOS.
class AppUpdater {
  AppUpdater(
    this._prefs, {
    http.Client? httpClient,
    this.currentVersionProvider,
    this.platformOverride,
    MethodChannel? installerChannel,
  })  : _client = httpClient ?? http.Client(),
        _channel = installerChannel ?? const MethodChannel('pl.maciejdbrznsk.pkstt/updater');

  static const String kGithubOwner = 'maciejdbrznsk';
  static const String kGithubRepo = 'pkstt-app';
  static const String kLatestReleaseApiUrl =
      'https://api.github.com/repos/$kGithubOwner/$kGithubRepo/releases/latest';
  static const String kReleasesPageUrl =
      'https://github.com/$kGithubOwner/$kGithubRepo/releases';
  static const String kAltStoreSourceUrl =
      'https://raw.githubusercontent.com/$kGithubOwner/$kGithubRepo/main/altstore/source.json';

  static const _skippedVersionKey = 'pkstt_skipped_app_version';
  static const _snoozedUntilKey = 'pkstt_update_snoozed_until_ms';
  static const _lastCheckMsKey = 'pkstt_update_last_check_ms';
  static const Duration _autoCheckInterval = Duration(hours: 6);

  final SharedPreferences _prefs;
  final http.Client _client;
  final Future<AppVersionTag> Function()? currentVersionProvider;
  final TargetPlatform? platformOverride;
  final MethodChannel _channel;

  final ValueNotifier<AppUpdateDownloadState> downloadState =
      ValueNotifier<AppUpdateDownloadState>(const AppUpdateDownloadState());

  Future<AppUpdateCheckResult>? _inflightCheck;

  TargetPlatform get effectivePlatform => platformOverride ?? defaultTargetPlatform;
  bool get isAndroid => !kIsWeb && effectivePlatform == TargetPlatform.android;
  bool get isIos => !kIsWeb && effectivePlatform == TargetPlatform.iOS;

  Uri get sideStoreSourceUri =>
      Uri.parse('sidestore://source?url=${Uri.encodeComponent(kAltStoreSourceUrl)}');
  Uri get altStoreSourceUri =>
      Uri.parse('altstore://source?url=${Uri.encodeComponent(kAltStoreSourceUrl)}');

  Future<AppVersionTag> getCurrentVersion() async {
    if (currentVersionProvider != null) {
      return currentVersionProvider!();
    }
    try {
      final info = await PackageInfo.fromPlatform();
      final combined = info.buildNumber.isNotEmpty
          ? '${info.version}+${info.buildNumber}'
          : info.version;
      return AppVersionTag.tryParse(combined) ??
          const AppVersionTag(major: 1, minor: 0, patch: 0, build: 1, raw: '1.0.0+1');
    } catch (_) {
      return const AppVersionTag(major: 1, minor: 0, patch: 0, build: 1, raw: '1.0.0+1');
    }
  }

  Future<AppUpdateCheckResult> checkForUpdate({bool manual = false}) {
    if (!manual) {
      final nowMs = DateTime.now().millisecondsSinceEpoch;
      final snoozeUntil = _prefs.getInt(_snoozedUntilKey) ?? 0;
      if (nowMs < snoozeUntil) {
        return getCurrentVersion().then(
          (v) => AppUpdateCheckResult(
            status: AppUpdateCheckStatus.snoozedOrSkipped,
            currentVersion: v,
          ),
        );
      }
      final lastCheck = _prefs.getInt(_lastCheckMsKey) ?? 0;
      if (lastCheck > 0 && nowMs - lastCheck < _autoCheckInterval.inMilliseconds) {
        return getCurrentVersion().then(
          (v) => AppUpdateCheckResult(
            status: AppUpdateCheckStatus.upToDate,
            currentVersion: v,
          ),
        );
      }
    }

    return _inflightCheck ??= _performCheck(manual: manual).whenComplete(() {
      _inflightCheck = null;
    });
  }

  Future<AppUpdateCheckResult> _performCheck({required bool manual}) async {
    final current = await getCurrentVersion();
    try {
      final res = await _client
          .get(
            Uri.parse(kLatestReleaseApiUrl),
            headers: const {
              'Accept': 'application/vnd.github+json',
              'User-Agent': 'pkstt-app/1.0',
            },
          )
          .timeout(const Duration(seconds: 8));

      await _prefs.setInt(_lastCheckMsKey, DateTime.now().millisecondsSinceEpoch);

      if (res.statusCode == 404) {
        return AppUpdateCheckResult(
          status: AppUpdateCheckStatus.upToDate,
          currentVersion: current,
          message: 'Brak nowszych wydań na GitHubie.',
        );
      }
      if (res.statusCode < 200 || res.statusCode >= 300) {
        return AppUpdateCheckResult(
          status: AppUpdateCheckStatus.unavailable,
          currentVersion: current,
          message: 'Nie udało się sprawdzić aktualizacji (HTTP ${res.statusCode}).',
        );
      }

      final json = jsonDecode(utf8.decode(res.bodyBytes)) as Map<String, dynamic>;
      final tagName = (json['tag_name'] as String?) ?? '';
      final parsedTag = AppVersionTag.tryParse(tagName);
      if (parsedTag == null || !parsedTag.isNewerThan(current)) {
        return AppUpdateCheckResult(
          status: AppUpdateCheckStatus.upToDate,
          currentVersion: current,
          message: 'Masz najnowszą wersję (${current.displayVersion}).',
        );
      }

      final assets = (json['assets'] as List<dynamic>?) ?? const [];
      String? apkUrl;
      int? apkSize;
      String? ipaUrl;
      for (final item in assets) {
        if (item is! Map<String, dynamic>) continue;
        final name = ((item['name'] as String?) ?? '').toLowerCase();
        final dl = item['browser_download_url'] as String?;
        if (dl == null || dl.isEmpty) continue;
        if (name.endsWith('.apk') && apkUrl == null) {
          apkUrl = dl;
          apkSize = (item['size'] as num?)?.toInt();
        } else if (name.endsWith('.ipa') && ipaUrl == null) {
          ipaUrl = dl;
        }
      }

      final release = AppUpdateRelease(
        tagName: tagName,
        versionTag: parsedTag,
        notes: ((json['body'] as String?) ?? '').trim(),
        htmlUrl: (json['html_url'] as String?) ?? kReleasesPageUrl,
        apkDownloadUrl: apkUrl,
        apkSizeBytes: apkSize,
        ipaDownloadUrl: ipaUrl,
      );

      final skipped = _prefs.getString(_skippedVersionKey);
      if (!manual && skipped == release.displayVersion) {
        return AppUpdateCheckResult(
          status: AppUpdateCheckStatus.snoozedOrSkipped,
          currentVersion: current,
          release: release,
        );
      }

      return AppUpdateCheckResult(
        status: AppUpdateCheckStatus.updateAvailable,
        currentVersion: current,
        release: release,
      );
    } catch (_) {
      return AppUpdateCheckResult(
        status: AppUpdateCheckStatus.unavailable,
        currentVersion: current,
        message: 'Nie udało się połączyć z GitHub Releases.',
      );
    }
  }

  Future<void> skipVersion(String displayVersion) async {
    await _prefs.setString(_skippedVersionKey, displayVersion);
  }

  Future<void> remindLater([Duration delay = const Duration(hours: 24)]) async {
    final until = DateTime.now().add(delay).millisecondsSinceEpoch;
    await _prefs.setInt(_snoozedUntilKey, until);
  }

  /// Downloads APK in the background with progress updates and triggers system installer.
  Future<void> downloadAndInstallApk(AppUpdateRelease release) async {
    final url = release.apkDownloadUrl;
    if (url == null || url.isEmpty) {
      downloadState.value = const AppUpdateDownloadState(
        phase: UpdateDownloadPhase.error,
        errorMessage: 'To wydanie nie zawiera pliku APK.',
      );
      return;
    }

    if (downloadState.value.phase == UpdateDownloadPhase.downloading) return;

    downloadState.value = AppUpdateDownloadState(
      phase: UpdateDownloadPhase.downloading,
      progress: 0,
      totalBytes: release.apkSizeBytes ?? 0,
    );

    try {
      final tmpDir = await getTemporaryDirectory();
      final outPath = p.join(tmpDir.path, 'pkstt_update_${release.displayVersion}.apk');
      final tmpPath = '$outPath.part';
      final tmpFile = File(tmpPath);
      if (await tmpFile.exists()) {
        await tmpFile.delete();
      }

      final req = http.Request('GET', Uri.parse(url));
      final streamed = await _client.send(req).timeout(const Duration(seconds: 30));
      if (streamed.statusCode < 200 || streamed.statusCode >= 300) {
        downloadState.value = AppUpdateDownloadState(
          phase: UpdateDownloadPhase.error,
          errorMessage: 'Błąd pobierania APK (HTTP ${streamed.statusCode}).',
        );
        return;
      }

      final expectedTotal = streamed.contentLength ?? release.apkSizeBytes ?? 0;
      var received = 0;
      final sink = tmpFile.openWrite();
      try {
        await for (final chunk in streamed.stream.timeout(const Duration(seconds: 45))) {
          sink.add(chunk);
          received += chunk.length;
          final pct = expectedTotal > 0 ? (received / expectedTotal).clamp(0.0, 1.0) : 0.0;
          downloadState.value = AppUpdateDownloadState(
            phase: UpdateDownloadPhase.downloading,
            progress: pct,
            receivedBytes: received,
            totalBytes: expectedTotal,
          );
        }
        await sink.flush();
      } finally {
        await sink.close();
      }

      final targetFile = File(outPath);
      if (await targetFile.exists()) {
        await targetFile.delete();
      }
      await tmpFile.rename(outPath);

      await _launchAndroidInstaller(outPath);
    } catch (e) {
      downloadState.value = AppUpdateDownloadState(
        phase: UpdateDownloadPhase.error,
        errorMessage: 'Błąd pobierania aktualizacji: $e',
      );
    }
  }

  Future<void> retryInstallDownloadedApk() async {
    final path = downloadState.value.downloadedFilePath;
    if (path == null || path.isEmpty) return;
    await _launchAndroidInstaller(path);
  }

  Future<void> _launchAndroidInstaller(String apkPath) async {
    try {
      final status = await _channel.invokeMethod<String>(
        'installApk',
        <String, dynamic>{'path': apkPath},
      );
      if (status == 'needs_permission') {
        downloadState.value = AppUpdateDownloadState(
          phase: UpdateDownloadPhase.needsPermission,
          progress: 1.0,
          downloadedFilePath: apkPath,
        );
      } else {
        downloadState.value = AppUpdateDownloadState(
          phase: UpdateDownloadPhase.launchedInstaller,
          progress: 1.0,
          downloadedFilePath: apkPath,
        );
      }
    } catch (e) {
      downloadState.value = AppUpdateDownloadState(
        phase: UpdateDownloadPhase.error,
        downloadedFilePath: apkPath,
        errorMessage: 'Nie udało się uruchomić instalatora: $e',
      );
    }
  }

  Future<bool> openSideStoreSource() async {
    if (await canLaunchUrl(sideStoreSourceUri)) {
      return launchUrl(sideStoreSourceUri, mode: LaunchMode.externalApplication);
    }
    return false;
  }

  Future<bool> openAltStoreSource() async {
    if (await canLaunchUrl(altStoreSourceUri)) {
      return launchUrl(altStoreSourceUri, mode: LaunchMode.externalApplication);
    }
    return false;
  }

  Future<bool> openUrl(String url) async {
    final uri = Uri.parse(url);
    return launchUrl(uri, mode: LaunchMode.externalApplication);
  }

  void dispose() {
    downloadState.dispose();
  }
}

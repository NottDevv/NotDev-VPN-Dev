import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:http/http.dart' as http;
import 'package:pointycastle/digests/sha256.dart';

import '../product.dart';

class AppUpdate {
  final String version;
  final String notes;
  final String pageUrl;
  final String? apkUrl;
  final String? sha256;
  final int? size;
  final String? assetName;
  final bool deltaAvailable;

  bool get isDelta => assetName?.endsWith('.delta.zip') ?? false;

  const AppUpdate({
    required this.version,
    required this.notes,
    required this.pageUrl,
    this.apkUrl,
    this.sha256,
    this.size,
    this.assetName,
    this.deltaAvailable = false,
  });
}

class UpdateDownloadProgress {
  final int receivedBytes;
  final int? totalBytes;
  final double bytesPerSecond;

  const UpdateDownloadProgress({
    required this.receivedBytes,
    required this.totalBytes,
    required this.bytesPerSecond,
  });

  double? get fraction => totalBytes == null || totalBytes! <= 0
      ? null
      : (receivedBytes / totalBytes!).clamp(0.0, 1.0).toDouble();
}

class UpdateException implements Exception {
  final String message;
  const UpdateException(this.message);

  @override
  String toString() => message;
}

class UpdateChecker {
  static const repository = 'bia-pain-bache/BPB-VPN';
  static const _latest = 'https://api.github.com/repos/$repository/releases/latest';
  static const desktopRepository = 'NottDevv/NotDev-VPN';
  static const _desktopLatest = 'https://api.github.com/repos/$desktopRepository/releases/latest';

  final http.Client client;
  const UpdateChecker(this.client);

  Future<Map<String, dynamic>> _latestRelease(String url) async {
    final http.Response response;
    try {
      response = await client.get(
        Uri.parse(url),
        headers: {'Accept': 'application/vnd.github+json'},
      ).timeout(const Duration(seconds: 20));
    } catch (error) {
      throw UpdateException("Can't reach GitHub: $error");
    }
    if (response.statusCode == 404) {
      throw const UpdateException(
        'GitHub returned 404. The repository may be private or have no published release; update status is unknown.',
      );
    }
    if (response.statusCode != 200) {
      throw UpdateException('GitHub answered HTTP ${response.statusCode}');
    }
    try {
      return jsonDecode(response.body) as Map<String, dynamic>;
    } catch (_) {
      throw const UpdateException('Unexpected answer from GitHub');
    }
  }

  Future<AppUpdate?> check({required String installed, required List<String> abis}) async {
    final json = await _latestRelease(_latest);
    final version = '${json['tag_name'] ?? ''}'.replaceFirst(RegExp('^v'), '');
    if (compareVersions(version, installed) <= 0) return null;
    final assets = (json['assets'] as List? ?? const []).whereType<Map>();
    String? apkUrl;
    for (final abi in abis) {
      apkUrl = assets
          .where((asset) => '${asset['name']}'.endsWith('-$abi.apk'))
          .map((asset) => '${asset['browser_download_url']}')
          .firstOrNull;
      if (apkUrl != null) break;
    }
    return AppUpdate(
      version: version,
      notes: '${json['body'] ?? ''}'.trim(),
      pageUrl: '${json['html_url'] ?? 'https://github.com/$repository/releases'}',
      apkUrl: apkUrl,
    );
  }

  /// Windows products share one vX.Y.Z release and select their own installer asset.
  /// Product suffixes and CI build numbers are display metadata, not version components.
  Future<AppUpdate?> checkDesktop({required String installed, bool preferDelta = true}) async {
    final json = await _latestRelease(_desktopLatest);
    if (json['draft'] == true || json['prerelease'] == true) return null;

    final latestVersion = parseDesktopVersion('${json['tag_name'] ?? ''}');
    final currentVersion = parseDesktopVersion(installed);
    if (latestVersion == null || currentVersion == null) {
      throw const UpdateException('The installed or published desktop version has an unsupported format.');
    }
    if (compareVersions(latestVersion, currentVersion) <= 0) return null;

    final installerName = desktopInstallerAssetName(latestVersion);
    final deltaName = desktopDeltaInstallerAssetName(latestVersion, currentVersion);
    final assets = (json['assets'] as List? ?? const []).whereType<Map>();
    // Delta is offered only when the release contains a package for this exact installed base.
    // The user explicitly chooses between this package and the full installer.
    final deltaAsset = assets.where((asset) => asset['name'] == deltaName).firstOrNull;
    final fullAsset = assets.where((asset) => asset['name'] == installerName).firstOrNull;
    final useDelta = preferDelta && deltaAsset != null;
    final installerAsset = useDelta ? deltaAsset : fullAsset;
    final selectedAssetName = useDelta ? deltaName : installerName;
    final installerUrl = installerAsset == null
        ? null
        : '${installerAsset['browser_download_url']}';
    if (installerUrl == null || installerUrl.isEmpty || installerUrl == 'null') {
      throw UpdateException(
        'A newer desktop release exists, but its matching installer ($installerName) is not attached yet.',
      );
    }

    final rawDigest = '${installerAsset?['digest'] ?? ''}'.trim();
    var digest = rawDigest.startsWith('sha256:')
        ? rawDigest.substring('sha256:'.length).toLowerCase()
        : rawDigest.toLowerCase();
    if (!RegExp(r'^[0-9a-f]{64}$').hasMatch(digest)) {
      digest = await _readManifestDigest(json, selectedAssetName) ?? '';
    }

    return AppUpdate(
      version: latestVersion,
      notes: _shortReleaseNotes('${json['body'] ?? ''}'),
      pageUrl: '${json['html_url'] ?? 'https://github.com/$desktopRepository/releases'}',
      apkUrl: installerUrl,
      sha256: RegExp(r'^[0-9a-f]{64}$').hasMatch(digest) ? digest : null,
      size: (installerAsset?['size'] as num?)?.toInt(),
      assetName: selectedAssetName,
      deltaAvailable: deltaAsset != null,
    );
  }

  Future<String?> _readManifestDigest(
    Map<String, dynamic> release,
    String installerName,
  ) async {
    final assets = (release['assets'] as List? ?? const []).whereType<Map>();
    final manifest = assets.where((asset) => asset['name'] == 'SHA256SUMS.txt').firstOrNull;
    final url = manifest == null ? null : '${manifest['browser_download_url']}';
    if (url == null || url.isEmpty || url == 'null') return null;
    try {
      final response = await client.get(Uri.parse(url)).timeout(const Duration(seconds: 20));
      if (response.statusCode != 200) return null;
      for (final line in response.body.split(RegExp(r'\r?\n'))) {
        final match = RegExp(r'^([0-9a-fA-F]{64})\s+\*?(.+)$').firstMatch(line.trim());
        if (match != null && match.group(2)!.trim() == installerName) {
          return match.group(1)!.toLowerCase();
        }
      }
    } catch (_) {
      // The API-provided asset digest remains the preferred source.
    }
    return null;
  }

  /// Accepts official versions and NotDev development labels:
  /// X.Y.Z, X.Y.Z-ND1, X.Y.Z-ND1 F, and legacy X.Y.Z Build N.
  /// The F suffix identifies the Firefox product; ND is the development revision.
  static String? parseDesktopVersion(String value) {
    final match = RegExp(
      r'^v?(\d+\.\d+\.\d+)(?:-ND(\d+))?(?:\s+F)?(?:[- ]build[. ]?\d+)?$',
      caseSensitive: false,
    ).firstMatch(value.trim());
    if (match == null) return null;
    final base = match.group(1)!;
    final revision = match.group(2);
    return revision == null ? base : '$base-ND$revision';
  }

  static String _shortReleaseNotes(String body) {
    final lines = body.split(RegExp(r'\r?\n'));
    var inNotes = false;
    final bullets = <String>[];
    for (final raw in lines) {
      final line = raw.trim();
      if (RegExp(r'^#{1,6}\s*(what.?s changed|release notes)\s*$', caseSensitive: false).hasMatch(line)) {
        inNotes = true;
        continue;
      }
      if (inNotes && RegExp(r'^#{1,6}\s+').hasMatch(line)) break;
      if (!inNotes || !RegExp(r'^[-*]\s+').hasMatch(line)) continue;
      var item = line.replaceFirst(RegExp(r'^[-*]\s+'), '');
      item = item.replaceAll(RegExp(r'[\x60*_]'), '').replaceAll(RegExp(r'\s+'), ' ').trim();
      if (item.isEmpty) continue;
      if (item.length > 112) item = '${item.substring(0, 109).trimRight()}…';
      bullets.add(item);
      if (bullets.length == 3) break;
    }
    return bullets.map((item) => '• $item').join('\n');
  }
}

/// Downloads the matching installer to the current Windows user's Downloads folder.
/// A verified SHA-256 digest is mandatory before the file is made available for installation.
class UpdateDownloader {
  final http.Client client;
  const UpdateDownloader(this.client);

  Future<File> download(
    AppUpdate update, {
    required void Function(UpdateDownloadProgress progress) onProgress,
  }) async {
    final url = update.apkUrl;
    final expectedDigest = update.sha256;
    if (url == null || url.isEmpty) {
      throw const UpdateException('The installer download URL is missing.');
    }
    if (expectedDigest == null || !RegExp(r'^[0-9a-f]{64}$').hasMatch(expectedDigest)) {
      throw const UpdateException('GitHub did not provide a valid SHA-256 digest for this installer.');
    }
    final home = Platform.environment['USERPROFILE'];
    if (home == null || home.isEmpty) {
      throw const UpdateException('Could not resolve the current Windows user profile.');
    }

    final downloads = Directory('$home${Platform.pathSeparator}Downloads');
    await downloads.create(recursive: true);
    final target = File('${downloads.path}${Platform.pathSeparator}${update.assetName ?? desktopInstallerAssetName(update.version)}');
    final temporary = File('${target.path}.part');
    if (await temporary.exists()) await temporary.delete();

    final response = await client.send(http.Request('GET', Uri.parse(url)))
        .timeout(const Duration(seconds: 30));
    if (response.statusCode != 200) {
      throw UpdateException('Installer download failed with HTTP ${response.statusCode}.');
    }

    final contentLength = response.contentLength;
    final total = contentLength != null && contentLength > 0 ? contentLength : update.size;
    final stopwatch = Stopwatch()..start();
    var received = 0;
    final digest = SHA256Digest()..reset();
    RandomAccessFile? output;
    try {
      output = await temporary.open(mode: FileMode.write);
      await for (final chunk in response.stream.timeout(const Duration(seconds: 60))) {
        await output.writeFrom(chunk);
        final bytes = Uint8List.fromList(chunk);
        digest.update(bytes, 0, bytes.length);
        received += chunk.length;
        final elapsed = stopwatch.elapsedMilliseconds.clamp(1, 1 << 30) / 1000;
        onProgress(UpdateDownloadProgress(
          receivedBytes: received,
          totalBytes: total,
          bytesPerSecond: received / elapsed,
        ));
      }
      await output.flush();
      await output.close();
      output = null;

      final digestBytes = Uint8List(digest.digestSize);
      digest.doFinal(digestBytes, 0);
      final actualDigest = digestBytes.map((byte) => byte.toRadixString(16).padLeft(2, '0')).join();
      if (actualDigest != expectedDigest) {
        throw const UpdateException('Installer SHA-256 verification failed. The downloaded file was rejected.');
      }
      if (await target.exists()) await target.delete();
      await temporary.rename(target.path);
      final elapsed = stopwatch.elapsedMilliseconds.clamp(1, 1 << 30) / 1000;
      onProgress(UpdateDownloadProgress(
        receivedBytes: received,
        totalBytes: total,
        bytesPerSecond: received / elapsed,
      ));
      return target;
    } catch (error) {
      try {
        await output?.close();
      } catch (_) {}
      if (await temporary.exists()) await temporary.delete();
      if (error is UpdateException) rethrow;
      throw UpdateException('Installer download failed: $error');
    }
  }
}

/// Names a product-specific file-level delta installer for one exact base version.
String desktopDeltaInstallerAssetName(String version, String fromVersion) =>
    desktopInstallerAssetName(version).replaceFirst(
      '.exe',
      '-from-v.$fromVersion.delta.zip',
    );

/// Compares the numeric upstream version first, then the NotDev revision.
/// An official X.Y.Z build is older than X.Y.Z-ND1; ND counters are compared numerically.
/// Legacy "Build N" labels remain equivalent to X.Y.Z.
int compareVersions(String a, String b) {
  final leftVersion = UpdateChecker.parseDesktopVersion(a);
  final rightVersion = UpdateChecker.parseDesktopVersion(b);
  final versionPattern =
      RegExp(r'^(\d+)\.(\d+)\.(\d+)(?:-ND(\d+))?$');
  final left = versionPattern.firstMatch(leftVersion ?? '');
  final right = versionPattern.firstMatch(rightVersion ?? '');
  if (left == null || right == null) return 0;

  for (var index = 1; index <= 3; index++) {
    final comparison = int.parse(left.group(index)!)
        .compareTo(int.parse(right.group(index)!));
    if (comparison != 0) return comparison;
  }
  final leftRevision = int.tryParse(left.group(4) ?? '') ?? 0;
  final rightRevision = int.tryParse(right.group(4) ?? '') ?? 0;
  return leftRevision.compareTo(rightRevision);
}

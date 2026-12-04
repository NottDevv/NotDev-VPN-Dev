import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:flutter/material.dart' show ThemeMode;
import 'package:flutter/services.dart' show PlatformException;
import 'package:flutter/widgets.dart';
import 'package:flutter/foundation.dart' show defaultTargetPlatform, TargetPlatform, kDebugMode;
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../models/cf_account.dart';
import '../product.dart';
import 'connection_health.dart';
import '../models/settings.dart';
import '../models/theme_color.dart';
import '../services/cloudflare_api.dart';
import '../services/geo_assets.dart';
import '../services/local_proxy.dart';
import '../services/masque.dart';
import '../services/mitm_ca.dart';
import '../services/cloudflare_client.dart';
import '../services/my_ip.dart';
import '../services/scanner_channel.dart';
import '../services/net_errors.dart';
import '../services/tor_bridges.dart';
import '../services/updates.dart';
import '../services/vpn_channel.dart';
import '../services/user_fonts.dart';
import '../services/warp.dart';
import '../services/webrtc_leak_protection.dart';
import '../services/xray_config.dart';

/// The app's state. Settings live in three stores (see models/settings.dart): the profile,
/// [device] (this phone only) and secrets (the Cloudflare accounts with their tokens, UUIDs
/// and deployments, encrypted). Each deployment has its own VLESS settings.
class AppState extends ChangeNotifier {
  /// Tests inject a stable executable identity and avoid reading the host install marker.
  /// Production leaves this null and resolves the real executable path in [init].
  final String? executablePathForTesting;

  AppState({this.executablePathForTesting});

  static const _kProfile = 'profile';
  static const _kDevice = 'device';
  static const _kLastUpdateCheck = 'updates.lastCheckedAt';
  static const _kLastAutomaticUpdatePrompt = 'updates.lastAutomaticPromptAt';
  static const _kSecretAccounts = 'cloudflareAccounts';
  static const _kGeoAssetsUpdatedAt = 'geoAssetsUpdatedAt';
  static const _kGeoAssetsCountry = 'geoAssetsCountry';
  static const _kGeoAssetsFingerprint = 'geoAssetsFingerprint';

  late SharedPreferences _prefs;
  // ignore: prefer_final_fields
  bool _prefsReady = false;
  late String _portableNamespace;
  String get _aetherConfigDir {
    final base = Platform.environment['LOCALAPPDATA'] ?? Directory.systemTemp.path;
    return '$base${Platform.pathSeparator}$appDataDirectoryName${Platform.pathSeparator}aether-$_portableNamespace';
  }
  String get _secretAccountsKey => '$_kSecretAccounts.$_portableNamespace';
  final _secrets = const FlutterSecureStorage();

  /// The stored profile, without the VLESS part (that's each deployment's).
  Profile _stored = const Profile();
  Profile? _profile;

  /// How configs are built: the stored profile with the selected deployment's VLESS settings.
  Profile get profile => _profile ??= _stored
      .updated(
        'routing.geoFilesCountry',
        _prefsReady ? (_prefs.getString(_kGeoAssetsCountry) ?? 'iran') : 'iran',
      )
      .updated('vless', vless.toJson());

  DeviceSettings device = const DeviceSettings();

  /// Last successful Windows geo-assets update, stored per app preferences.
  DateTime? get geoAssetsUpdatedAt {
    final raw = _prefs.getString(_kGeoAssetsUpdatedAt);
    return raw == null ? null : DateTime.tryParse(raw)?.toLocal();
  }

  /// Cloudflare accounts saved on this device, each with the deployments this install made in
  /// it (secret: tokens and UUIDs).
  List<SavedCfAccount> cfAccounts = [];

  /// Every deployment of the accounts in use: those with both Workers and Pages deployed.
  List<({SavedCfAccount account, Deployment deployment})> get deployments => [
    for (final a in cfAccounts.where((a) => a.isComplete))
      for (final d in a.deployments) (account: a, deployment: d),
  ];

  /// How [DeviceSettings.deployment] names a deployment.
  static String deploymentKey(SavedCfAccount a, Deployment d) =>
      '${a.id}/${d.type.name}';

  /// The deployment Worker mode connects to and Settings → VLESS edits (the first by default).
  ({SavedCfAccount account, Deployment deployment})? get selected {
    final all = deployments;
    return all
            .where(
              (e) =>
                  deploymentKey(e.account, e.deployment) == device.deployment,
            )
            .firstOrNull ??
        all.firstOrNull;
  }

  void selectDeployment(SavedCfAccount a, Deployment d) =>
      write('device.deployment', deploymentKey(a, d));

  /// Uses [a], with the same deployment type as now when it has one.
  void selectAccount(SavedCfAccount a) => selectDeployment(
    a,
    a.deployment(selected?.deployment.type ?? WorkerType.workers) ??
        a.deployments.first,
  );

  /// The selected deployment's VLESS settings.
  VlessSettings get vless =>
      selected?.deployment.vless ?? const VlessSettings();

  /// The selected deployment, as configs use it.
  ActiveWorker? get worker {
    final s = selected;
    if (s == null) return null;
    final d = s.deployment;
    return ActiveWorker(
      accountId: s.account.id,
      name: d.name,
      type: d.type,
      host: d.host,
      customDomain: d.customDomain,
    );
  }

  /// The selected deployment's VLESS UUID.
  String? get workerUuid => selected?.account.uuid;

  /// Default private DoH endpoints used before the DNS settings page has saved selections.
  List<String> get defaultPrivateDnsServers {
    if (profile.serverless.dnsSettings.fakeSniServers) return const [];
    final current = selected;
    final id = workerUuid;
    if (current == null || id == null) return const [];
    final customDomain = worker?.customDomain;
    return {
      for (final entry in deployments.where(
        (entry) => entry.account.id == current.account.id,
      ))
        'https://${entry.deployment.host}/$id',
      if (customDomain != null) 'https://$customDomain/$id',
    }.toList();
  }

  /// App theme colour and light/dark mode. Separate notifiers so only the theme rebuilds.
  final themeColor = ValueNotifier(ThemeColor.blue);
  final themeMode = ValueNotifier(ThemeMode.system);
  final fontScale = ValueNotifier(1.0);
  final fontFamily = ValueNotifier<String>('Tahoma');
  List<UserFont> userFonts = [];

  VpnStatus status = VpnStatus.disconnected;
  String? error;
  DateTime? connectedAt;

  /// Settings changed while connected; reconnect to apply them.
  bool needsReconnect = false;
  bool _connectionSelectionDirty = false;
  bool _otherSettingsNeedReconnect = false;
  Map<String, dynamic>? _connectedSelectionSnapshot;

  bool get hasPendingConnectionSelectionChanges => _connectionSelectionDirty;

  /// What the Psiphon / Tor exit is doing (progress while connecting, or reconnecting).
  String? exitDetail;

  /// The setup wizard is installing or showing its last page: keep it on screen even
  /// though a worker now exists.
  bool setupInProgress = false;

  /// Whether the app still needs the setup wizard: never finished (installs from before the
  /// flag count as finished when they have a deployment), or showing its last page.
  bool get needsSetup =>
      (!device.setupDone && deployments.isEmpty) || setupInProgress;

  /// Marks the wizard finished and leaves it.
  void finishSetup() {
    setupInProgress = false;
    write('device.setupDone', true);
  }

  void setSetupInProgress(bool value) {
    if (setupInProgress == value) return;
    setupInProgress = value;
    notifyListeners();
  }

  int upSpeed = 0;
  int downSpeed = 0;

  /// Bytes sent/received since the current connection started.
  int totalUp = 0;
  int totalDown = 0;
  int allTimeUp = 0;
  int allTimeDown = 0;
  int? pingMs;
  bool pinging = false;

  /// Exit IPs seen by Cloudflare-hosted and other sites (while connected).
  MyIps? myIps;
  bool loadingIps = false;

  /// This phone's address on Wi-Fi / hotspot / USB tethering (null on mobile data only).
  String? lanIp;

  /// Workers requests in the last 24 hours for the active worker's account.
  ({int total, int worker})? usage;
  bool loadingUsage = false;
  String? usageError;
  final Map<String, ({int total, int worker})> usageByAccount = {};
  final Set<String> loadingUsageAccounts = {};
  final Map<String, String> usageErrorsByAccount = {};

  StreamSubscription<VpnStateEvent>? _stateSub;
  Timer? _trafficTimer;
  Timer? _healthTimer;
  bool _trafficSampleInProgress = false;
  bool _healthCheckInProgress = false;
  int _windowsVerificationToken = 0;
  Timer? _lanTimer;
  Timer? _updateCheckTimer;
  bool _checkingForUpdate = false;
  bool automaticUpdatePromptPending = false;
  AppUpdate? availableUpdate;
  bool updateDownloading = false;
  UpdateDownloadProgress? updateDownloadProgress;
  String? downloadedUpdatePath;
  bool downloadedUpdateIsDelta = false;
  String? downloadedUpdateVersion;
  String? updateDownloadError;
  Future<void>? _aetherProvisioning;
  Future<bool>? _aetherMasqueIdentityCheck;
  Future<bool>? _aetherWgIdentityCheck;
  bool _disposed = false;

  bool get isConnected => status == VpnStatus.connected;
  bool get isBusy =>
      status == VpnStatus.connecting || status == VpnStatus.disconnecting;

  // region connection type

  /// The connection types that can be used: Worker with an account that has both deployments,
  /// WARP / MASQUE once registered; Psiphon, Tor and Serverless always.
  List<ConnectionMode> get availableModes => [
    for (final m in const [
      ConnectionMode.worker,
      ConnectionMode.masque,
      ConnectionMode.warp,
      ConnectionMode.firefox,
      ConnectionMode.ssh,
      ConnectionMode.psiphon,
      ConnectionMode.tor,
      ConnectionMode.serverless,
    ])
      if (switch (m) {
        ConnectionMode.worker => deployments.isNotEmpty,
        ConnectionMode.warp => profile.warp.account != null || defaultTargetPlatform == TargetPlatform.windows,
        ConnectionMode.masque => profile.masque.account != null || defaultTargetPlatform == TargetPlatform.windows,
        ConnectionMode.firefox => isFirefoxProduct && defaultTargetPlatform == TargetPlatform.windows,
        _ => true,
      })
        m,
  ];

  /// The chosen type, or the first available one when it can't be used (yet).
  CoreType get core =>
      defaultTargetPlatform == TargetPlatform.windows &&
          (mode == ConnectionMode.masque || mode == ConnectionMode.warp)
      ? CoreType.values.asNameMap()[device.connectionCore] ?? CoreType.bpb
      : CoreType.bpb;

  bool get showCoreSelector =>
      defaultTargetPlatform == TargetPlatform.windows &&
      (mode == ConnectionMode.masque || mode == ConnectionMode.warp);

  void setCore(CoreType value) => write('device.connection.core', value.name);

  ConnectionMode get mode {
    final savedType = device.connectionType == 'aether' ? 'masque' : device.connectionType;
    final chosen = ConnectionMode.values.asNameMap()[savedType] ?? ConnectionMode.worker;
    final available = availableModes;
    return available.contains(chosen) ? chosen : available.first;
  }

  /// Types with a Mode row on the home page: Worker's and WARP's variant, Serverless's mode or
  /// Tor's bridge.
  bool get hasModeOption =>
      (core == CoreType.bpb &&
          (mode.hasVariants || mode == ConnectionMode.masque)) ||
      (core == CoreType.aether && mode == ConnectionMode.masque &&
          device.aetherMasqueTransport == 'h2') ||
      mode == ConnectionMode.serverless ||
      mode == ConnectionMode.tor;

  /// The current type's variant (Worker and WARP; [ConnectionVariant.normal] for the others).
  ConnectionVariant get variant {
    final name = switch (mode) {
      ConnectionMode.worker => device.workerVariant,
      ConnectionMode.warp => device.warpVariant,
      _ => null,
    };
    final selected = ConnectionVariant.values.asNameMap()[name] ??
        ConnectionVariant.normal;
    return selected;
  }

  /// Proxy mode: only the local SOCKS/HTTP proxy, no VPN.
  bool get proxyMode => device.appMode == AppMode.proxy;

  /// Full-device VPN mode (TUN). System proxy and local proxy do not need VPN permission.
  bool get tunMode => device.appMode == AppMode.vpn;

  void setMode(ConnectionMode value) =>
      write('device.connection.type', value.name);

  /// Switches the current type's (Worker / WARP) variant.
  void setVariant(ConnectionVariant value) {
    if (!mode.hasVariants) return;
    write('device.connection.${mode.name}Variant', value.name);
  }

  MasqueVariant get masqueVariant => XrayConfigBuilder.masqueVariantOf(device);

  void setMasqueVariant(MasqueVariant value) =>
      write('device.connection.masqueVariant', value.name);

  void setAetherMasqueFragment(bool value) =>
      write('device.aether.masqueFragment', value);

  ServerlessMode get serverlessMode =>
      XrayConfigBuilder.serverlessModeOf(device);

  void setServerlessMode(ServerlessMode value) =>
      write('device.connection.serverlessMode', value.name);

  /// Domain Fronting's CA files (bpb-cert.crt / .key) are on this device.
  Future<bool> hasMitmCa() => VpnChannel.mitmCaExists();

  Future<bool> isMitmCaInstalled() => VpnChannel.mitmCaInstalled();

  /// Creates this device's personal CA without exporting its private key.
  Future<void> createMitmCa() async {
    if (!await VpnChannel.mitmCaExists()) {
      await VpnChannel.saveMitmCa(await Isolate.run(MitmCa.generate));
    }
  }

  /// Android creates on first use and opens its certificate installer.
  Future<String?> installMitmCa() async {
    await createMitmCa();
    return VpnChannel.installMitmCa();
  }

  Future<void> openMitmCaCertificate() => VpnChannel.openMitmCaCertificate();

  void setAppMode(AppMode value) => write('device.appMode', value.name);

  /// The exit node in use with the current type (chosen per type; Serverless has no chain proxy).
  ExitNode get exitNode =>
      XrayConfigBuilder.exitFor(mode, device, profile.chains);

  void setExitNode(ExitNode value) =>
      write('device.exit.nodes.${mode.name}', value.name);

  /// The chain proxies the current type can carry, and the one it exits through.
  List<ChainProxy> get usableChains =>
      XrayConfigBuilder.chainsFor(mode, profile.chains);
  ChainProxy? get exitChain =>
      XrayConfigBuilder.chainFor(mode, device, profile.chains);

  void setExitChain(ChainProxy chain) =>
      write('device.exit.chains.${mode.name}', chain.id);

  /// Adds chain proxies (Settings → Chain proxies).
  void addChains(List<ChainProxy> chains) => write('chains', [
    for (final c in [...profile.chains, ...chains]) c.toJson(),
  ]);

  void deleteChain(ChainProxy chain) => write('chains', [
    for (final c in profile.chains)
      if (c.id != chain.id) c.toJson(),
  ]);

  /// [region]: an exitRegions code, or empty for the fastest (any region).
  void setExitRegion(String region) => write('device.exit.region', region);

  /// A Firefox VPN location change must offer Apply while a Firefox session is active.
  void markFirefoxRegionChanged() {
    if (mode != ConnectionMode.firefox) return;
    _markChangedWhileConnected();
    notifyListeners();
  }

  /// Tor type: a torBridges name.
  void setTorBridge(String bridge) =>
      write('device.connection.torBridge', bridge);

  void setThemeColor(ThemeColor value) =>
      write('device.theme.color', value.name);

  void setThemeMode(ThemeMode value) => write('device.theme.mode', value.name);

  void setFontScale(double value) => write('device.fontScale', value.clamp(0.8, 1.3));

  Future<void> applyFontFamily(String family) async {
    final custom = userFonts.where((font) => font.family == family).firstOrNull;
    if (custom != null) {
      await UserFontService.load(custom);
    } else if (!const {'Tahoma', 'ClashGrotesk', 'Segoe UI', 'Arial'}.contains(family)) {
      return;
    }
    write('device.theme.fontFamily', family);
  }

  Future<void> _restoreUserFonts() async {
    try {
      await refreshUserFonts(notify: false);
      if (device.fontFamily.startsWith('BPBUser_')) {
        final selectedFont = userFonts
            .where((font) => font.family == device.fontFamily)
            .firstOrNull;
        if (selectedFont == null) {
          device = device.updated('theme.fontFamily', 'Tahoma');
          _applyDeviceSideEffects();
        } else {
          await UserFontService.load(selectedFont);
        }
      }
    } catch (_) {
      device = device.updated('theme.fontFamily', 'Tahoma');
      _applyDeviceSideEffects();
    }
    if (!_disposed) notifyListeners();
  }

  Future<void> refreshUserFonts({bool notify = true}) async {
    if (!Platform.isWindows) return;
    try {
      userFonts = await UserFontService.discover();
    } catch (_) {
      // A read-only portable install can still use the built-in fonts.
      userFonts = [];
    }
    if (notify) notifyListeners();
  }

  Future<void> openUserFontsFolder() => UserFontService.openFolder();

  // endregion

  // region configs

  XrayConfigBuilder get builder => XrayConfigBuilder(
    profile,
    device,
    worker: worker,
    uuid: workerUuid,
    defaultPrivateDnsServers: defaultPrivateDnsServers,
  );

  /// Builds the config used for both display and connection startup.
  Future<XrayBuild> buildConfig() => builder.build(mode, variant: variant, core: core);

  // endregion

  // region init

  Future<void> init({bool cleanStart = false, bool startLanTimer = true}) async {
    // Portable copies keep independent settings/secrets based on their own folder.
    // Moving a portable folder intentionally starts a separate profile; old folders remain untouched.
    var executablePath =
        (executablePathForTesting ?? Platform.resolvedExecutable).toLowerCase();
    // Build 59 used this filename to derive the Firefox profile namespace. Keep
    // that identity while the actual installed executable is renamed to NotDev-VPN.exe.
    if (Platform.isWindows && isFirefoxProduct &&
        File(executablePath).uri.pathSegments.last.toLowerCase() == 'notdev-vpn.exe') {
      executablePath = '${File(executablePath).parent.path}${Platform.pathSeparator}notdev-vpn-firefox.exe';
    }
    var hash = 0x811c9dc5;
    for (final unit in executablePath.codeUnits) {
      hash = ((hash ^ unit) * 0x01000193) & 0xffffffff;
    }
    _portableNamespace = hash.toRadixString(16).padLeft(8, '0');
    // Move the existing F-edition Aether data folder to its neutral name once.
    // This preserves saved Core settings while removing the old product label.
    if (Platform.isWindows && isFirefoxProduct && executablePathForTesting == null) {
      // Unit tests must not inspect or move folders in the runner's real LocalAppData.
      final localAppData = Platform.environment['LOCALAPPDATA'] ?? Directory.systemTemp.path;
      final oldDataDir = Directory('$localAppData${Platform.pathSeparator}NotDev VPN Firefox');
      final newDataDir = Directory('$localAppData${Platform.pathSeparator}NotDev VPN F');
      if (!await newDataDir.exists() && await oldDataDir.exists()) {
        await oldDataDir.rename(newDataDir.path);
      }
    }
    VpnChannel.configureAetherLogPath(_aetherConfigDir);
    SharedPreferences.setPrefix('bpb_$_portableNamespace.');
    _prefs = await SharedPreferences.getInstance();
    allTimeUp = _prefs.getInt('traffic.allTimeUp') ?? 0;
    allTimeDown = _prefs.getInt('traffic.allTimeDown') ?? 0;
    if (cleanStart) {
      await WebRtcLeakProtection.apply(false, _prefs);
      await _prefs.clear();
      // Clean start leaves the on-disk Geo files untouched, so do not assume they are Iran.
      await _prefs.setString(_kGeoAssetsCountry, 'unknown');
      try {
        await VpnChannel.saveGeoAssetsCountryMarker('unknown');
      } catch (_) {
        // Preferences still block Geo use if the install directory is not writable.
      }
      await _secrets.delete(key: _secretAccountsKey);
    }
    if (Platform.isWindows) {
      final fingerprint = await VpnChannel.geoAssetsFingerprint();
      final previousFingerprint = _prefs.getString(_kGeoAssetsFingerprint);
      if (fingerprint == null) {
        await _prefs.setString(_kGeoAssetsCountry, 'unknown');
        try {
          await VpnChannel.saveGeoAssetsCountryMarker('unknown');
        } catch (_) {
          // The device-local preference remains authoritative if the marker cannot be written.
        }
        await _prefs.remove(_kGeoAssetsFingerprint);
        await _prefs.remove(_kGeoAssetsUpdatedAt);
      } else if (previousFingerprint == null) {
        // First launch: recover the country from the marker that travels with portable assets.
        if (!_prefs.containsKey(_kGeoAssetsCountry)) {
          final marker = await VpnChannel.geoAssetsCountryMarker();
          await _prefs.setString(_kGeoAssetsCountry, marker ?? 'iran');
        }
        await _prefs.setString(_kGeoAssetsFingerprint, fingerprint);
      } else if (previousFingerprint != fingerprint) {
        // The installer or a portable-folder replacement changed the files. Their country
        // is unknown until the user runs Update Geo again.
        await _prefs.setString(_kGeoAssetsCountry, 'unknown');
        try {
          await VpnChannel.saveGeoAssetsCountryMarker('unknown');
        } catch (_) {
          // The device-local preference remains authoritative if the marker cannot be written.
        }
        await _prefs.setString(_kGeoAssetsFingerprint, fingerprint);
        await _prefs.remove(_kGeoAssetsUpdatedAt);
      }
    }
    _stored = Profile.fromJson(_decodeMap(_prefs.getString(_kProfile)))
        .updated('vless', null);
    // Apply browser policy before the UI is shown and before a connection can start.
    await WebRtcLeakProtection.apply(
      _stored.general.webRtcLeakProtection,
      _prefs,
    );
    device = DeviceSettings.fromJson(_decodeMap(_prefs.getString(_kDevice)));
    if (Platform.isWindows) {
      // Register both Aether identities in the background on first launch; existing files are kept.
      _aetherProvisioning = VpnChannel.provisionAetherIdentities(_aetherConfigDir);
      unawaited(
        _aetherProvisioning!
            .then((_) => _syncAetherEndpointsFromXray())
            .catchError((_) {}),
      );
    }
    if (_prefs.containsKey('configOverrides')) {
      await _prefs.remove('configOverrides');
    }

    try {
      final accounts = await _secrets.read(key: _secretAccountsKey);
      if (accounts != null) {
        cfAccounts = (jsonDecode(accounts) as List)
            .whereType<Map>()
            .map((e) => SavedCfAccount.fromJson(Map<String, dynamic>.from(e)))
            .whereType<SavedCfAccount>()
            .toList();
      }
    } catch (_) {
      // Unreadable secrets (e.g. restored from another device): set up again.
    }
    _applyDeviceSideEffects();

    _stateSub = VpnChannel.states.listen(_onVpnState);
    CloudflareClient.tunnelPort = () => isConnected ? LocalProxy.port : null;
    notifyListeners();
    if (Platform.isWindows) unawaited(_restoreUserFonts());
    _redeployDue();
    unawaited(refreshUsage());
    if (startLanTimer) {
      unawaited(refreshLanIp());
      _lanTimer = Timer.periodic(
        const Duration(seconds: 5),
        (_) => refreshLanIp(),
      );
    }
    if (Platform.isWindows && !kDebugMode) {
      unawaited(_checkForUpdateIfDue());
      _updateCheckTimer = Timer.periodic(
        const Duration(hours: 24),
        (_) => _checkForUpdateIfDue(force: true),
      );
    }
  }

  static Map<String, dynamic> _decodeMap(String? raw) {
    if (raw == null) return {};
    try {
      final v = jsonDecode(raw);
      return v is Map ? Map<String, dynamic>.from(v) : {};
    } catch (_) {
      return {};
    }
  }

  @override
  void dispose() {
    _disposed = true;
    _stateSub?.cancel();
    _trafficTimer?.cancel();
    _healthTimer?.cancel();
    _lanTimer?.cancel();
    _updateCheckTimer?.cancel();
    super.dispose();
  }

  // endregion

  // region reading and writing settings

  /// A setting by path: "device.…" reads [device], anything else [profile]
  /// (e.g. "vless.ech.enabled", the selected deployment's).
  Object? read(String path) => path.startsWith('device.')
      ? readPath(device.toJson(), path.substring(7))
      : readPath(profile.toJson(), path);

  String readString(String path) => '${read(path) ?? ''}';

  bool readBool(String path) => read(path) == true;

  int readInt(String path) => (read(path) as num?)?.toInt() ?? 0;

  List<String> readList(String path) =>
      (read(path) as List? ?? const []).map((e) => '$e').toList();

  /// Sets a setting by path (see [read]). Empty strings mean "not set".
  void write(String path, Object? value) {
    if (value is String && value.trim().isEmpty) value = null;
    if (path.startsWith('device.')) {
      _setDevice(
        device.updated(path.substring(7), value),
        reconnect: !path.startsWith('device.theme.'),
        connectionSelection: path == 'device.appMode' ||
            path.startsWith('device.connection.') ||
            path.startsWith('device.exit.') ||
            path == 'device.aether.masqueFragment',
      );
    } else if (path.startsWith('vless.')) {
      _setVless(
        VlessSettings.parse(
          writePath(vless.toJson(), path.substring(6), value),
        ),
      );
    } else {
      _setProfile(profile.updated(path, value));
    }
  }

  /// Pins the first SSH host key after the user explicitly accepts it.
  /// This is identity metadata for the just-starting session, not a tunnel setting change.
  Future<void> saveSshHostKey(String fingerprint) async {
    _stored = profile.updated('ssh.hostKey', fingerprint).updated('vless', null);
    _profile = null;
    await _prefs.setString(_kProfile, jsonEncode(_stored.toSparseJson()));
    notifyListeners();
  }

  /// Applies WebRTC protection and reports only a registry-verified result.
  Future<bool> setWebRtcLeakProtection(bool enabled) async {
    final updated = profile.updated('general.webRtcLeakProtection', enabled);
    _stored = updated.updated('vless', null);
    _profile = null;
    await _prefs.setString(_kProfile, jsonEncode(_stored.toSparseJson()));
    _markChangedWhileConnected();
    notifyListeners();
    final verified = await WebRtcLeakProtection.apply(enabled, _prefs);
    if (enabled && !verified) {
      _stored = profile.updated('general.webRtcLeakProtection', false).updated('vless', null);
      _profile = null;
      await _prefs.setString(_kProfile, jsonEncode(_stored.toSparseJson()));
      await WebRtcLeakProtection.apply(false, _prefs);
      notifyListeners();
    }
    return verified;
  }

  /// Stores [value]; its VLESS part goes to the selected deployment.
  void _setProfile(Profile value) {
    final oldWebRtcProtection = profile.general.webRtcLeakProtection;
    _stored = value.updated('vless', null);
    _profile = null;
    if (oldWebRtcProtection != profile.general.webRtcLeakProtection) {
      unawaited(
        WebRtcLeakProtection.apply(
          profile.general.webRtcLeakProtection,
          _prefs,
        ).then((_) {}),
      );
    }
    _prefs.setString(_kProfile, jsonEncode(_stored.toSparseJson()));
    _markChangedWhileConnected();
    if (jsonEncode(value.vless.toJson()) != jsonEncode(vless.toJson())) {
      _setVless(value.vless);
    }
    notifyListeners();
  }

  /// Saves the selected deployment's VLESS settings. A new proxy IPs list or fallback website
  /// (its ENV) is deployed right away.
  void _setVless(VlessSettings value) {
    final s = selected;
    if (s == null) return;
    final old = s.deployment.vless;
    final envChanged =
        jsonEncode(old.proxyIps) != jsonEncode(value.proxyIps) ||
        old.fallbackUrl != value.fallbackUrl;
    _putDeployment(
      s.account,
      s.deployment.copyWith(vless: value, pending: envChanged ? true : null),
    );
    _markChangedWhileConnected();
    notifyListeners();
    if (envChanged) unawaited(redeploy(s.account, s.deployment.type));
  }

  void _setDevice(
    DeviceSettings value, {
    bool reconnect = true,
    bool connectionSelection = false,
  }) {
    device = value;
    _profile = null;
    _prefs.setString(_kDevice, jsonEncode(device.toSparseJson()));
    _applyDeviceSideEffects();
    if (reconnect) {
      _markChangedWhileConnected(connectionSelection: connectionSelection);
    }
    notifyListeners();
  }

  void _applyDeviceSideEffects() {
    LocalProxy.credentials = device.lanAuth;
    themeColor.value =
        ThemeColor.values.asNameMap()[device.themeColor] ?? ThemeColor.blue;
    themeMode.value =
        ThemeMode.values.asNameMap()[device.themeMode] ?? ThemeMode.system;
    fontScale.value = device.fontScale;
    fontFamily.value = device.fontFamily;
  }

  /// Defaults everywhere except the private parts and the configured clean IPs and endpoints.
  void resetSettings() {
    final current = profile;
    _setProfile(
      current
          .keepingPrivate(const Profile())
          .updated('vless.cleanIps', current.vless.cleanIps)
          .updated('warp.endpoints', current.warp.endpoints)
          .updated('masque.endpoints', current.masque.endpoints),
    );
  }

  void _markChangedWhileConnected({bool connectionSelection = false}) {
    if (status == VpnStatus.disconnected) return;
    if (connectionSelection) {
      if (status == VpnStatus.connected && _connectedSelectionSnapshot == null) {
        _connectedSelectionSnapshot = _selectionSnapshot();
      }
      _connectionSelectionDirty = true;
    } else {
      _otherSettingsNeedReconnect = true;
    }
    needsReconnect = true;
  }

  Map<String, dynamic> _selectionSnapshot() {
    final json = device.toJson();
    return {
      'appMode': json['appMode'],
      'connection': json['connection'],
      'exit': json['exit'],
      'aetherMasqueFragment': (json['aether'] as Map)['masqueFragment'],
    };
  }

  void _captureConnectedSelection() {
    _connectedSelectionSnapshot = _selectionSnapshot();
    _connectionSelectionDirty = false;
    _otherSettingsNeedReconnect = false;
    needsReconnect = false;
  }

  void _clearConnectionSelectionTracking() {
    _connectedSelectionSnapshot = null;
    _connectionSelectionDirty = false;
    _otherSettingsNeedReconnect = false;
    needsReconnect = false;
  }

  /// Reverts only the connection selectors to the values used by the active session.
  void cancelConnectionSelectionChanges() {
    final snapshot = _connectedSelectionSnapshot;
    if (!_connectionSelectionDirty || snapshot == null) return;
    final json = device.toJson();
    json['appMode'] = snapshot['appMode'];
    json['connection'] = snapshot['connection'];
    json['exit'] = snapshot['exit'];
    final aether = Map<String, dynamic>.from(json['aether'] as Map);
    aether['masqueFragment'] = snapshot['aetherMasqueFragment'];
    json['aether'] = aether;
    _connectionSelectionDirty = false;
    needsReconnect = _otherSettingsNeedReconnect;
    _setDevice(DeviceSettings.fromJson(json), reconnect: false);
  }

  // endregion

  // region settings file

  static const _settingsFileFormat = 'bpb-settings';

  /// A settings file to share: the profile (VLESS: the selected deployment's) without the
  /// private parts.
  String exportSettingsFile() => const JsonEncoder.withIndent('  ').convert({
    'format': _settingsFileFormat,
    'exportedAt': DateTime.now().toUtc().toIso8601String(),
    'profile': profile.toExportJson(),
  });

  /// Applies a file from [exportSettingsFile] (its VLESS settings to the selected deployment);
  /// the private parts and device settings stay. Throws [FormatException] if [text] isn't a
  /// settings file.
  void importSettingsFile(String text) {
    final Object? data;
    try {
      data = jsonDecode(text);
    } on FormatException {
      throw const FormatException("This file isn't valid JSON.");
    }
    if (data is! Map ||
        data['format'] != _settingsFileFormat ||
        data['profile'] is! Map) {
      throw const FormatException("This isn't a BPB settings file.");
    }
    final imported = Profile.fromJson(
      Map<String, dynamic>.from(data['profile'] as Map),
    );
    _setProfile(profile.keepingPrivate(imported));
  }

  // endregion

  // region VPN

  void _onVpnState(VpnStateEvent event) {
    if (defaultTargetPlatform == TargetPlatform.windows &&
        event.status == VpnStatus.connected &&
        event.connectedAt != connectedAt) {
      // Windows Xray can start before its outbound is usable. Keep the UI in CONNECTING
      // until an exit IP and a successful latency probe have both been obtained.
      final token = ++_windowsVerificationToken;
      status = VpnStatus.connecting;
      error = null;
      connectedAt = event.connectedAt;
      exitDetail = event.detail;
      loadingIps = true;
      myIps = null;
      pingMs = null;
      _trafficTimer?.cancel();
      upSpeed = downSpeed = 0;
      notifyListeners();
      unawaited(_verifyWindowsConnection(event, token));
      return;
    }

    _windowsVerificationToken++;
    final wasConnected = status == VpnStatus.connected;
    final sameSession = connectedAt != null && connectedAt == event.connectedAt;
    status = event.status;
    error = event.error;
    connectedAt = event.connectedAt;
    exitDetail = event.detail;
    if (status == VpnStatus.connected) {
      _startTrafficTimer();
      _startHealthTimer();
      if (!wasConnected && !sameSession) {
        _captureConnectedSelection();
        totalUp = totalDown = 0;
        // Fetch exit IPs first, then automatically measure latency through the tunnel.
        unawaited(() async {
          try {
            await refreshMyIps();
          } catch (_) {
            // Latency is still useful when an IP lookup provider is unavailable.
          }
          await testPing();
        }());
        unawaited(refreshUsage());
        _redeployDue(); // The API may only be reachable through the tunnel.
      }
    } else {
      _trafficTimer?.cancel();
      _healthTimer?.cancel();
          upSpeed = downSpeed = 0;
      if (status == VpnStatus.disconnected) {
        pingMs = null;
        pinging = false;
        myIps = null;
        loadingIps = false;
        _clearConnectionSelectionTracking();
      }
    }
    notifyListeners();
  }

  Future<void> _verifyWindowsConnection(VpnStateEvent event, int token) async {
    String? failure;
    try {
      // Serverless DNS is a DNS-only service and has no exit IP to display.
      if (mode == ConnectionMode.serverless &&
          serverlessMode == ServerlessMode.dns) {
        if (token != _windowsVerificationToken) return;
        status = VpnStatus.connected;
        connectedAt = event.connectedAt ?? DateTime.now();
        _captureConnectedSelection();
        _startTrafficTimer();
        _startHealthTimer();
        unawaited(refreshUsage());
        return;
      }
      if (mode == ConnectionMode.ssh) {
        VpnChannel.appendLog('[SSH] Tunnel started; checking the exit IP through the local proxy.');
      }
      var ips = await fetchMyIps(proxyPort: LocalProxy.port)
          .timeout(const Duration(seconds: 24));
      // Aether can expose the exit IP a moment before the country lookup is ready.
      // Retry only when a flag is missing; keep the first valid IP/country if the retry
      // provider is still unavailable.
      if (core == CoreType.aether &&
          ((ips.other?.country?.isNotEmpty ?? false) == false ||
              (ips.cloudflare?.country?.isNotEmpty ?? false) == false)) {
        await Future<void>.delayed(const Duration(milliseconds: 900));
        if (token != _windowsVerificationToken) return;
        final retry = await fetchMyIps(proxyPort: LocalProxy.port)
            .timeout(const Duration(seconds: 24));
        IpInfo? preferCountry(IpInfo? first, IpInfo? second) =>
            second?.country?.isNotEmpty == true ? second : first ?? second;
        ips = MyIps(
          cloudflare: preferCountry(ips.cloudflare, retry.cloudflare),
          other: preferCountry(ips.other, retry.other),
        );
      }
      if (mode == ConnectionMode.ssh) {
        VpnChannel.appendLog(
          '[SSH] Exit IP lookup result: Cloudflare=${ips.cloudflare != null}, alternate=${ips.other != null}.',
        );
      }
      if (token != _windowsVerificationToken) return;
      if (ips.cloudflare == null && ips.other == null) {
        throw StateError('Could not retrieve an exit IP through the connection.');
      }
      final delay = await VpnChannel.measureDelay();
      if (token != _windowsVerificationToken) return;
      if (delay < 0) {
        throw StateError('The connection did not pass the latency test.');
      }
      myIps = ips;
      pingMs = delay;
      status = VpnStatus.connected;
      error = null;
      connectedAt = event.connectedAt ?? DateTime.now();
      _captureConnectedSelection();
      totalUp = totalDown = 0;
      _startTrafficTimer();
      _startHealthTimer();
      unawaited(refreshUsage());
      _redeployDue();
    } catch (e) {
      if (token != _windowsVerificationToken) return;
      if (mode == ConnectionMode.ssh) {
        VpnChannel.appendLog('[SSH] Connection verification failed: $e');
      }
      failure = 'Connection verification failed: $e';
      status = VpnStatus.disconnected;
      error = failure;
      connectedAt = null;
      myIps = null;
      pingMs = null;
      try {
        await VpnChannel.stop();
      } catch (_) {
        // Keep the original verification failure visible.
      }
      // Let the asynchronous stop events settle before restoring the verification error.
      await Future<void>.delayed(Duration.zero);
      status = VpnStatus.disconnected;
      error = failure;
      connectedAt = null;
      _clearConnectionSelectionTracking();
      loadingIps = false;
      notifyListeners();
    } finally {
      if (token == _windowsVerificationToken) {
        loadingIps = false;
        notifyListeners();
      }
    }
  }

  void _startTrafficTimer() {
    _trafficTimer?.cancel();
    _trafficSampleInProgress = false;
    _trafficTimer = Timer.periodic(const Duration(seconds: 1), (_) async {
      if (_trafficSampleInProgress || !isConnected) return;
      _trafficSampleInProgress = true;
      try {
        final t = await VpnChannel.traffic();
        if (!isConnected) return;
        upSpeed = t.up;
        downSpeed = t.down;
        if (defaultTargetPlatform == TargetPlatform.windows) {
          // The Windows host reads and resets Xray's counters each second, so
          // these values are deltas; accumulate them for the session totals.
          totalUp += t.up;
          totalDown += t.down;
          allTimeUp += t.up;
          allTimeDown += t.down;
          unawaited(_prefs.setInt('traffic.allTimeUp', allTimeUp));
          unawaited(_prefs.setInt('traffic.allTimeDown', allTimeDown));
        } else {
          totalUp = t.totalUp;
          totalDown = t.totalDown;
        }
        notifyListeners();
      } catch (_) {
        // Core stopping; ignore.
      } finally {
        _trafficSampleInProgress = false;
      }
    });
  }

  void _startHealthTimer() {
    _healthTimer?.cancel();
    _healthCheckInProgress = false;
    final interval = connectionHealthInterval(
      workerMode: mode == ConnectionMode.worker,
    );
    _healthTimer = Timer.periodic(
      interval,
      (_) => unawaited(_checkConnectionHealth()),
    );
  }

  /// Runs immediately when the app window is restored, using the scheduled retry/recovery flow.
  Future<void> checkConnectionHealthNow() => _checkConnectionHealth();

  Future<int> _measureHealthPing() async {
    try {
      return await VpnChannel.measureDelay().timeout(
        const Duration(seconds: 22),
        onTimeout: () => -1,
      );
    } catch (_) {
      return -1;
    }
  }

  Future<void> _checkConnectionHealth() async {
    if (!isConnected || _healthCheckInProgress) return;
    final session = connectedAt;
    _healthCheckInProgress = true;
    try {
      if (!await VpnChannel.isCoreRunning()) {
        await _disconnectAfterHealthFailure(
          session,
          'The VPN core stopped unexpectedly.',
        );
        return;
      }
      if (!isConnected || connectedAt != session) return;

      // DNS-only Serverless has no tunneled HTTP route to ping.
      if (mode == ConnectionMode.serverless &&
          serverlessMode == ServerlessMode.dns) {
        return;
      }

      pinging = true;
      notifyListeners();
      var delay = await _measureHealthPing();
      if (!isConnected || connectedAt != session) return;

      if (delay < 0) {
        pingMs = -1;
        pinging = false;
        notifyListeners();
        await Future<void>.delayed(const Duration(seconds: 10));
        if (!isConnected || connectedAt != session) return;
        pinging = true;
        notifyListeners();
        delay = await _measureHealthPing();
        if (!isConnected || connectedAt != session) return;
      }

      if (delay >= 0) {
        pingMs = delay;
      } else {
        pingMs = -1;
        await _disconnectAfterHealthFailure(
          session,
          'The VPN connection lost internet connectivity.',
        );
      }
      notifyListeners();
    } catch (_) {
      if (isConnected && connectedAt == session) {
        pingMs = -1;
        await _disconnectAfterHealthFailure(
          session,
          'The VPN connection health check failed.',
        );
      }
    } finally {
      pinging = false;
      _healthCheckInProgress = false;
      if (!isConnected) _healthTimer?.cancel();
      notifyListeners();
    }
  }

  Future<void> _disconnectAfterHealthFailure(
    DateTime? session,
    String reason,
  ) async {
    if (!isConnected || connectedAt != session) return;

    // Give the current tunnel one automatic recovery attempt before declaring
    // the connection disconnected. Starting again replaces the active session.
    _healthTimer?.cancel();
    _trafficTimer?.cancel();
    _windowsVerificationToken++;
    status = VpnStatus.connecting;
    error = null;
    exitDetail = 'Connection lost · Retrying…';
    pingMs = -1;
    connectedAt = null;
    myIps = null;
    loadingIps = false;
    upSpeed = downSpeed = 0;
    notifyListeners();

    final recoveryDeadline = DateTime.now().add(const Duration(seconds: 10));
    Duration remainingRecoveryTime() =>
        recoveryDeadline.difference(DateTime.now());
    try {
      final prepareTimeout = remainingRecoveryTime();
      if (prepareTimeout <= Duration.zero) throw TimeoutException('Reconnect timed out');
      if (!await VpnChannel.prepare(vpn: tunMode).timeout(prepareTimeout)) {
        throw StateError('VPN permission denied');
      }
      final startTimeout = remainingRecoveryTime();
      if (startTimeout <= Duration.zero) throw TimeoutException('Reconnect timed out');
      await _start().timeout(startTimeout);
      final remaining = remainingRecoveryTime();
      if (remaining > Duration.zero && !isConnected) {
        await Future<void>.delayed(remaining);
      }
      if (!isConnected) {
        await VpnChannel.stop();
        status = VpnStatus.disconnected;
        error = reason;
        connectedAt = null;
        pingMs = null;
        myIps = null;
        loadingIps = false;
        exitDetail = null;
        notifyListeners();
      }
    } catch (e) {
      try {
        await VpnChannel.stop();
      } catch (_) {}
      status = VpnStatus.disconnected;
      error = e is StateError ? e.message : '$e';
      connectedAt = null;
      pingMs = null;
      myIps = null;
      loadingIps = false;
      exitDetail = null;
      notifyListeners();
    }
  }

  Future<void> toggle({Future<bool> Function(String fingerprint)? onSshHostKey}) =>
      status == VpnStatus.disconnected
          ? connect(onSshHostKey: onSshHostKey)
          : disconnect();

  Future<void> connect({Future<bool> Function(String fingerprint)? onSshHostKey}) async {
    if (isBusy) return;
    error = null;
    status = VpnStatus.connecting;
    notifyListeners();
    try {
      if (!await VpnChannel.prepare(vpn: tunMode)) {
        throw StateError('VPN permission denied');
      }
      // First WARP / MASQUE connection: register the account, which also gives its endpoints.
      final warp = profile.warp, masque = profile.masque;
      if (core == CoreType.bpb && mode.isWarp && (warp.account == null || warp.endpoints.isEmpty)) {
        await renewWarpAccount();
      }
      if (core == CoreType.bpb && mode == ConnectionMode.masque &&
          (masque.account == null || masque.endpoints.isEmpty)) {
        await renewMasqueAccount();
      }
      if (mode == ConnectionMode.serverless &&
          serverlessMode == ServerlessMode.domainFronting) {
        if (!await VpnChannel.mitmCaExists()) {
          throw StateError(
            'Create the MITM certificate first: Settings → Serverless.',
          );
        }
        if (defaultTargetPlatform == TargetPlatform.windows &&
            !await VpnChannel.mitmCaInstalled()) {
          throw StateError(
            'Install the MITM certificate in Windows Trusted Root: Settings → Serverless.',
          );
        }
      }
      await _start(onSshHostKey: onSshHostKey);
    } catch (e) {
      status = VpnStatus.disconnected;
      error = e is StateError ? e.message : '$e';
      _clearConnectionSelectionTracking();
      notifyListeners();
    }
  }

  Future<void> disconnect() => VpnChannel.stop();

  Future<void> reconnect({
    Future<bool> Function(String fingerprint)? onSshHostKey,
  }) async {
    if (status == VpnStatus.disconnected) {
      return connect(onSshHostKey: onSshHostKey);
    }
    // Starting again replaces the running session in the service.
    // Switching from Proxy to VPN mode needs the VPN permission.
    // Dismiss the Apply banner immediately; the connection state below shows the
    // reconnect attempt instead of leaving a stale notification on screen.
    needsReconnect = false;
    notifyListeners();
    if (!await VpnChannel.prepare(vpn: tunMode)) {
      error = 'VPN permission denied';
      needsReconnect = _connectionSelectionDirty || _otherSettingsNeedReconnect;
      notifyListeners();
      return;
    }
    try {
      await _start(onSshHostKey: onSshHostKey);
      notifyListeners();
    } catch (e) {
      error = e is StateError ? e.message : '$e';
      needsReconnect = _connectionSelectionDirty || _otherSettingsNeedReconnect;
      notifyListeners();
    }
  }

  Map<String, String> _aetherEnvironmentFor(
    String protocol, {
    bool includeSavedEndpoint = true,
  }) {
    final masque = protocol == 'masque';
    return {
      'AETHER_SCAN': device.aetherScanMode,
      'AETHER_IP': switch (device.aetherIpVersion) {
        'v6' => '6',
        'both' => 'dual',
        _ => '4',
      },
      'AETHER_NOIZE': masque ? device.aetherMasqueNoize : device.aetherWgNoize,
      'AETHER_DNS': (masque ? device.aetherMasqueDns : device.aetherWgDns).replaceAll(' ', ''),
      if (masque) ...{
        'AETHER_MASQUE_HTTP2': device.aetherMasqueTransport == 'h2' ? '1' : '0',
        'AETHER_MASQUE_SNI': device.aetherMasqueSni,
        if (!device.aetherQuicV2) 'AETHER_QUIC_V2': '0',
        if (device.aetherMasqueFragment) ...{
          'AETHER_MASQUE_H2_FRAGMENT': '1',
          'AETHER_MASQUE_H2_FRAGMENT_SIZE': device.aetherMasqueFragmentSize,
          'AETHER_MASQUE_H2_FRAGMENT_DELAY': device.aetherMasqueFragmentDelay,
        },
        if (includeSavedEndpoint && device.aetherMasqueEndpoints.isNotEmpty)
          'AETHER_PEER': device.aetherMasqueEndpoints.first,
      },
      if (!masque) ...{
        'AETHER_WG_KEEPALIVE': '${device.aetherWgKeepalive}',
        if (device.aetherWgNoProfileRetry) 'AETHER_WG_NO_PROFILE_RETRY': '1',
        if (includeSavedEndpoint && device.aetherWgEndpoints.isNotEmpty)
          'AETHER_WG_PEER': device.aetherWgEndpoints.first,
      },
    };
  }

  /// Ensures both Aether identities exist and reuses the WARP / MASQUE endpoints registered for Xray.
  Future<void> ensureAetherIdentitiesRegistered() async {
    if (defaultTargetPlatform != TargetPlatform.windows) return;
    var identitiesReady = false;
    final pending = _aetherProvisioning;
    if (pending != null) {
      try {
        await pending;
        identitiesReady =
            await hasAetherMasqueIdentity && await hasAetherWgIdentity;
      } catch (_) {
        // Retry synchronously so Setup can report the provisioning failure.
      }
    }
    if (!identitiesReady) {
      await VpnChannel.provisionAetherIdentities(_aetherConfigDir);
      _aetherProvisioning = Future<void>.value();
      _aetherMasqueIdentityCheck = null;
      _aetherWgIdentityCheck = null;
      identitiesReady =
          await hasAetherMasqueIdentity && await hasAetherWgIdentity;
    }
    if (!identitiesReady) {
      throw StateError('Aether did not create both MASQUE and WARP identities.');
    }

    // Reuse the same WARP / MASQUE endpoint candidates already registered for Xray.
    _syncAetherEndpointsFromXray();
    final missing = <String>[
      if (profile.masque.endpoints.isEmpty) 'MASQUE',
      if (profile.warp.endpoints.isEmpty) 'WARP',
    ];
    if (missing.isNotEmpty) {
      throw StateError(
        'Aether identities are registered, but Xray has no registered ${missing.join(' and ')} '
        'endpoints to reuse. Register WARP and MASQUE first.',
      );
    }
  }

  /// Keeps Aether on the same registered endpoint candidates as Xray; no second scan is needed.
  void _syncAetherEndpointsFromXray() {
    final masque = profile.masque.endpoints.take(3).toList();
    final warp = profile.warp.endpoints.take(3).toList();
    if (masque.isNotEmpty && device.aetherMasqueEndpoints.join('|') != masque.join('|')) {
      write('device.aether.masqueEndpoints', masque);
    }
    if (warp.isNotEmpty && device.aetherWgEndpoints.join('|') != warp.join('|')) {
      write('device.aether.wgEndpoints', warp);
    }
  }

  Future<bool> get hasAetherMasqueIdentity {
    if (defaultTargetPlatform != TargetPlatform.windows) {
      return Future.value(false);
    }
    return _aetherMasqueIdentityCheck ??=
        _readAetherIdentity('aether-masque.toml');
  }

  Future<bool> _readAetherIdentity(String fileName) async {
    try {
      final provisioning = _aetherProvisioning;
      if (provisioning != null) await provisioning;
      final file = File('$_aetherConfigDir${Platform.pathSeparator}$fileName');
      return await file.exists() && await file.length() > 0;
    } catch (_) {
      return false;
    }
  }

  bool renewingAetherMasque = false;

  Future<void> renewAetherMasqueIdentity() async {
    if (renewingAetherMasque) return;
    if (isConnected || isBusy) {
      throw StateError('Disconnect before renewing the Aether MASQUE identity.');
    }
    renewingAetherMasque = true;
    notifyListeners();
    try {
      await VpnChannel.renewAetherMasqueIdentity(_aetherConfigDir);
      _aetherMasqueIdentityCheck = Future.value(true);
    } finally {
      renewingAetherMasque = false;
      notifyListeners();
    }
  }

  Future<bool> get hasAetherWgIdentity {
    if (defaultTargetPlatform != TargetPlatform.windows) {
      return Future.value(false);
    }
    return _aetherWgIdentityCheck ??= _readAetherIdentity('aether-wg.toml');
  }

  bool renewingAetherWg = false;

  Future<void> renewAetherWgIdentity() async {
    if (renewingAetherWg) return;
    if (isConnected || isBusy) {
      throw StateError('Disconnect before renewing the Aether WARP identity.');
    }
    renewingAetherWg = true;
    notifyListeners();
    try {
      await VpnChannel.renewAetherWgIdentity(_aetherConfigDir);
      _aetherWgIdentityCheck = Future.value(true);
    } finally {
      renewingAetherWg = false;
      notifyListeners();
    }
  }

  /// Requests cancellation of the active Aether endpoint scan.
  Future<void> cancelAetherEndpointScan() =>
      VpnChannel.cancelAetherEndpointScan();

  /// Runs Aether's own protocol verifier and returns measured endpoints.
  Future<List<AetherScanResult>> scanAetherEndpoints(
    String protocol, {
    int outputCount = 10,
    int timeoutSeconds = 150,
  }) async {
    if (defaultTargetPlatform != TargetPlatform.windows) {
      throw UnsupportedError('Aether endpoint scanning is available on Windows only.');
    }
    if (isBusy || isConnected) {
      throw StateError('Disconnect before scanning Aether endpoints.');
    }
    if (protocol != 'masque' && protocol != 'wg') {
      throw ArgumentError.value(protocol, 'protocol');
    }
    final results = await VpnChannel.scanAetherEndpoints(
      protocol: protocol,
      configDir: _aetherConfigDir,
      environment: _aetherEnvironmentFor(protocol, includeSavedEndpoint: false),
      outputCount: outputCount.clamp(1, 10).toInt(),
      timeoutSeconds: timeoutSeconds.clamp(10, 150).toInt(),
    );
    if (results.isEmpty) throw StateError('Aether did not find any healthy endpoints.');
    return results;
  }

  /// Replaces a protocol's endpoint list with up to the three fastest verified scan results.
  int installAetherScannedEndpoints(String protocol, List<String> endpoints) {
    if (protocol != 'masque' && protocol != 'wg') {
      throw ArgumentError.value(protocol, 'protocol');
    }
    final path =
        'device.aether.${protocol == 'masque' ? 'masqueEndpoints' : 'wgEndpoints'}';
    final current = readList(path);
    final selected = endpoints
        .map((endpoint) => endpoint.trim())
        .where((endpoint) => endpoint.isNotEmpty)
        .toSet()
        .take(3)
        .toList();
    if (selected.isEmpty) return 0;
    if (current.length == selected.length &&
        current.asMap().entries.every((entry) => entry.value == selected[entry.key])) {
      return 0;
    }
    write(path, selected);
    return selected.length;
  }

  Future<void> _start({Future<bool> Function(String fingerprint)? onSshHostKey}) async {
    if (defaultTargetPlatform == TargetPlatform.windows) {
      // A background first-run Aether scan must not hold up a user-initiated connection.
      try {
        await VpnChannel.cancelAetherEndpointScan();
      } catch (_) {
        // Cancellation is best-effort; the connection attempt must still proceed.
      }
    }
    final build = await buildConfig();
    // The Psiphon / Tor types connect directly. As an exit, Psiphon / Tor run only when the
    // config has their upstream inbound.
    final exitType = switch (mode) {
      ConnectionMode.psiphon => ExitNode.psiphon,
      ConnectionMode.tor => ExitNode.tor,
      _ => null,
    };
    final inbounds = (build.config['inbounds'] as List?) ?? const [];
    if (defaultTargetPlatform == TargetPlatform.windows && tunMode) {
      // Xray-core owns the Wintun adapter, routes and DNS lifecycle on Windows.
      final tunInbound = inbounds.where((item) =>
          item is Map && item['tag'] == 'tun').firstOrNull;
      if (tunInbound is Map) {
        final settings = Map<String, dynamic>.from(
          (tunInbound['settings'] as Map?) ?? const {},
        );
        settings.addAll({
          // A stable, app-specific name avoids colliding with a stale generic xray0 adapter.
          'name': 'BPB VPN',
          'desc': 'BPB',
          'gateway': ['198.18.0.1/30', 'fd00:198:18::1/126'],
          'dns': ['1.1.1.1', '8.8.8.8'],
          'autoSystemRoutingTable': ['0.0.0.0/0', '::/0'],
          'autoOutboundsInterface': 'auto',
          'autoSystemWfpBlockLeak': ['dns', 'misconfigtun'],
        });
        tunInbound['settings'] = settings;
      }
    }
    bool hasInbound(String tag) =>
        inbounds.any((i) => i is Map && i['tag'] == tag);
    final dnsMode =
        mode == ConnectionMode.serverless &&
        serverlessMode == ServerlessMode.dns;
    // The exit process: "psiphon" or "tor".
    final aetherMode = core == CoreType.aether && mode.isWarpLike;
    final exit = dnsMode ? null : exitType?.name ??
              const [
                'psiphon',
                'tor',
              ].where((name) => hasInbound('$name-in')).firstOrNull;
    // The Psiphon / Tor types are already named after their exit.
    final exitInRemark = exit != null && exitType == null && !aetherMode;
    Map<String, dynamic>? sshConfig = mode == ConnectionMode.ssh ? profile.ssh.toJson() : null;
    if (defaultTargetPlatform == TargetPlatform.windows &&
        mode == ConnectionMode.ssh &&
        profile.ssh.hostKey.trim().isEmpty) {
      if (onSshHostKey == null) {
        throw StateError('The SSH server must be verified on its first connection.');
      }
      final fingerprint = await VpnChannel.fetchSshHostKey(sshConfig!);
      if (!await onSshHostKey(fingerprint)) {
        throw StateError('SSH host key verification was canceled.');
      }
      // Save identity metadata without marking the tunnel configuration as changed.
      await saveSshHostKey(fingerprint);
      sshConfig = profile.ssh.toJson();
    }
    await VpnChannel.start(
      config: build.config,
      // Shown after the app name in the notification header: "BPB · Fragment · Psiphon".
      remark: [
        mode.label,
        if (exitInRemark)
          XrayConfigBuilder.exitLabel(ExitNode.values.byName(exit)),
        if (device.appMode == AppMode.proxy) 'Proxy',
        if (device.appMode == AppMode.systemProxy) 'System Proxy',
      ].join(' · '),
      perAppMode: device.perAppMode.name,
      apps: device.perAppApps,
      mtu: device.mtu,
      appendHttpProxy: device.appendHttpProxy,
      proxyOnly: proxyMode,
      appMode: device.appMode.name,
      exit: exit,
      exitDirect: exitType != null,
      aetherProtocol: aetherMode ? (mode == ConnectionMode.masque ? 'masque' : 'wg') : null,
      aetherEnvironment: aetherMode
          ? _aetherEnvironmentFor(mode == ConnectionMode.masque ? 'masque' : 'wg')
          : null,
      aetherConfigDir: aetherMode ? _aetherConfigDir : null,
      exitRegion: dnsMode ? '' : device.exitRegion,
      torBridge: mode == ConnectionMode.tor ? device.torBridge : null,
      torCustomBridges: profile.tor.bridges,
      psiphonConfig: exit == 'psiphon'
          ? XrayConfigBuilder.psiphonConfigFor(mode, device)
          : null,
      sshConfig: sshConfig,
      firefoxVpn: mode == ConnectionMode.firefox,
      browserDialer:
          mode == ConnectionMode.worker &&
          variant == ConnectionVariant.browserDialer,
      verifyConnection:
          mode.verifiesConnection || aetherMode ||
          (mode == ConnectionMode.serverless &&
              serverlessMode != ServerlessMode.dns),
    );
  }

  bool renewingWarp = false;

  /// Registers a fresh WARP account.
  Future<void> renewWarpAccount() async {
    if (renewingWarp) return;
    renewingWarp = true;
    notifyListeners();
    try {
      final reg = await const WarpRegistrar().register();
      write('warp.account', reg.account.toJson());
      // Its endpoints: the v4 / v6 addresses Cloudflare offered, on each port (Best Ping picks).
      write('warp.endpoints', reg.endpoints);
      _syncAetherEndpointsFromXray();
    } on WarpException catch (e) {
      throw e.network ? NetworkStateError(e.message) : StateError(e.message);
    } finally {
      renewingWarp = false;
      notifyListeners();
    }
  }

  bool renewingMasque = false;

  /// Registers a fresh WARP account enrolled for MASQUE, like [renewWarpAccount].
  Future<void> renewMasqueAccount() async {
    if (renewingMasque) return;
    renewingMasque = true;
    notifyListeners();
    try {
      final reg = await const MasqueRegistrar().register();
      write('masque.account', reg.account.toJson());
      write('masque.endpoints', reg.endpoints);
      _syncAetherEndpointsFromXray();
    } on MasqueException catch (e) {
      throw e.network ? NetworkStateError(e.message) : StateError(e.message);
    } finally {
      renewingMasque = false;
      notifyListeners();
    }
  }

  /// Checks GitHub for a newer release: through the tunnel when connected (release downloads
  /// may be slow or blocked otherwise). Null when this is the latest.
  Future<AppUpdate?> checkForUpdate({bool manual = false}) async {
    final info = await VpnChannel.appInfo();
    final client = proxiedClient(isConnected ? LocalProxy.port : null);
    try {
      final checker = UpdateChecker(client);
      final update = Platform.isWindows
          ? await checker.checkDesktop(installed: info.version)
          : await checker.check(installed: info.version, abis: info.abis);
      if (Platform.isWindows) {
        availableUpdate = update;
        if (manual && update != null) {
          // A manually opened update dialog also suppresses automatic prompts for 24 hours.
          automaticUpdatePromptPending = false;
          await _prefs.setInt(
            _kLastAutomaticUpdatePrompt,
            DateTime.now().millisecondsSinceEpoch,
          );
        }
        notifyListeners();
      }
      return update;
    } on UpdateException catch (e) {
      throw StateError(e.message);
    } finally {
      client.close();
    }
  }

  Future<void> _checkForUpdateIfDue({bool force = false}) async {
    if (!Platform.isWindows || _checkingForUpdate || _disposed) return;
    final now = DateTime.now().millisecondsSinceEpoch;
    final last = _prefs.getInt(_kLastUpdateCheck) ?? 0;
    if (!force && last > 0 && now - last < const Duration(hours: 24).inMilliseconds) {
      return;
    }
    _checkingForUpdate = true;
    notifyListeners();
    try {
      final update = await checkForUpdate();
      if (update != null) {
        final lastPrompt = _prefs.getInt(_kLastAutomaticUpdatePrompt) ?? 0;
        final promptCooldown = const Duration(hours: 24).inMilliseconds;
        if (lastPrompt == 0 || now - lastPrompt >= promptCooldown) {
          automaticUpdatePromptPending = true;
        }
      }
    } catch (_) {
      // A network/API failure is not an "up to date" result; the next scheduled check retries it.
    } finally {
      // Record the check attempt so a missing release or temporary outage is not queried on every launch.
      await _prefs.setInt(_kLastUpdateCheck, now);
      _checkingForUpdate = false;
      if (!_disposed) notifyListeners();
    }
  }

  /// Claims an automatic update prompt exactly once and starts its 24-hour cooldown.
  /// Manual checks deliberately do not use this gate.
  Future<bool> consumeAutomaticUpdatePrompt() async {
    if (!automaticUpdatePromptPending || availableUpdate == null || _disposed) {
      return false;
    }
    automaticUpdatePromptPending = false;
    await _prefs.setInt(
      _kLastAutomaticUpdatePrompt,
      DateTime.now().millisecondsSinceEpoch,
    );
    if (!_disposed) notifyListeners();
    return true;
  }

  Future<File> downloadUpdate(AppUpdate update, {bool useDelta = true}) async {
    if (!Platform.isWindows) {
      throw const UpdateException('Automatic installer downloads are supported on Windows only.');
    }
    if (updateDownloading) {
      throw const UpdateException('An update download is already in progress.');
    }
    updateDownloading = true;
    updateDownloadProgress = const UpdateDownloadProgress(
      receivedBytes: 0,
      totalBytes: null,
      bytesPerSecond: 0,
    );
    updateDownloadError = null;
    downloadedUpdatePath = null;
    downloadedUpdateIsDelta = false;
    downloadedUpdateVersion = null;
    notifyListeners();

    final client = proxiedClient(isConnected ? LocalProxy.port : null);
    try {
      final selectedUpdate = Platform.isWindows
          ? await UpdateChecker(client).checkDesktop(
              installed: (await VpnChannel.appInfo()).version,
              preferDelta: useDelta,
            )
          : update;
      if (selectedUpdate == null) {
        throw const UpdateException('The selected update is no longer available.');
      }
      if (useDelta && Platform.isWindows && !selectedUpdate.isDelta) {
        throw const UpdateException('A Delta package for this exact installed version is not available. Choose Full Update.');
      }
      final file = await UpdateDownloader(client).download(
        selectedUpdate,
        onProgress: (progress) {
          updateDownloadProgress = progress;
          notifyListeners();
        },
      );
      downloadedUpdatePath = file.path;
      downloadedUpdateIsDelta = selectedUpdate.isDelta;
      downloadedUpdateVersion = selectedUpdate.version;
      return file;
    } catch (error) {
      updateDownloadError = error.toString();
      rethrow;
    } finally {
      client.close();
      updateDownloading = false;
      if (!_disposed) notifyListeners();
    }
  }

  Future<void> installDownloadedUpdate() async {
    final installerPath = downloadedUpdatePath;
    if (installerPath == null || !await File(installerPath).exists()) {
      throw const UpdateException('The verified installer file is not available.');
    }
    if (isConnected || isBusy) {
      await disconnect().timeout(const Duration(seconds: 30));
    }
    await Future.wait([
      ScannerChannel.shutdownDesktop(),
      VpnChannel.shutdownWindows(),
    ]);
    // Give Windows time to release child-process handles and file locks.
    await Future<void>.delayed(const Duration(seconds: 10));

    if (downloadedUpdateIsDelta) {
      final executable = executablePathForTesting ?? Platform.resolvedExecutable;
      final installDirectory = File(executable).parent.path;
      final executableName = executable.split(Platform.pathSeparator).last;
      final currentPid = pid;
      final tempDirectory = Directory.systemTemp;
      final helper = File(
        '${tempDirectory.path}${Platform.pathSeparator}notdev-delta-applier-$currentPid.ps1',
      );
      final logFile = File(
        '${tempDirectory.path}${Platform.pathSeparator}notdev-delta-applier-$currentPid.log',
      );
      final windowsDirectory = Platform.environment['WINDIR'] ?? r'C:\Windows';
      final powershell = File(
        '$windowsDirectory${Platform.pathSeparator}System32${Platform.pathSeparator}WindowsPowerShell${Platform.pathSeparator}v1.0${Platform.pathSeparator}powershell.exe',
      );
      if (!await File(installerPath).exists()) {
        throw const UpdateException('The downloaded Delta package disappeared before installation.');
      }
      if (!await powershell.exists()) {
        throw UpdateException('Windows PowerShell was not found at ${powershell.path}.');
      }

      await helper.writeAsString(r'''
param([int]$TargetPid,[string]$PackagePath,[string]$InstallDirectory,[string]$AppExe,[string]$Product,[string]$BaseVersion,[string]$TargetVersion,[string]$LogPath)
$ErrorActionPreference='Stop'
function Write-DeltaLog([string]$Message) {
  try { Add-Content -LiteralPath $LogPath -Value "[$(Get-Date -Format o)] $Message" -Encoding UTF8 } catch {}
}
Write-DeltaLog "Helper started. Helper PID=$PID; target PID=$TargetPid; product=$Product; base=$BaseVersion; target=$TargetVersion."
while (Get-Process -Id $TargetPid -ErrorAction SilentlyContinue) { Start-Sleep -Seconds 1 }
Write-DeltaLog 'Target application exited; beginning Delta validation.'
$work=Join-Path $env:TEMP ('NotDevDelta-'+[guid]::NewGuid().ToString('N')); $extract=Join-Path $work 'package'; $backup=Join-Path $work 'backup'
$journal=[System.Collections.Generic.List[object]]::new()
function SafePath([string]$relative) {
  if ([string]::IsNullOrWhiteSpace($relative) -or [IO.Path]::IsPathRooted($relative) -or $relative.Contains(':') -or $relative -match '(^|[\\/])\.\.([\\/]|$)') { throw "Unsafe delta path: $relative" }
  $root=[IO.Path]::GetFullPath($InstallDirectory).TrimEnd('\')+'\'; $full=[IO.Path]::GetFullPath((Join-Path $InstallDirectory $relative))
  if (!$full.StartsWith($root,[StringComparison]::OrdinalIgnoreCase)) { throw "Delta path escapes install directory: $relative" }
  return $full
}
try {
  if (!(Test-Path -LiteralPath $PackagePath)) { throw "Delta archive is missing: $PackagePath" }
  New-Item -ItemType Directory -Force $extract,$backup | Out-Null
  Expand-Archive -LiteralPath $PackagePath -DestinationPath $extract -Force
  $manifestPath=Join-Path $extract 'manifest.json'
  if (!(Test-Path -LiteralPath $manifestPath -PathType Leaf)) { throw 'Delta manifest is missing.' }
  $manifest=Get-Content -LiteralPath $manifestPath -Raw | ConvertFrom-Json
  if ($manifest.schemaVersion -ne 1 -or $manifest.product -ne $Product -or $manifest.fromVersion -ne $BaseVersion -or $manifest.toVersion -ne $TargetVersion) { throw 'Delta package does not match this product/version.' }
  foreach ($item in $manifest.changedFiles) {
    $source=Join-Path (Join-Path $extract 'payload') $item.path
    if (!(Test-Path -LiteralPath $source -PathType Leaf)) { throw "Missing payload: $($item.path)" }
    if ((Get-FileHash -LiteralPath $source -Algorithm SHA256).Hash.ToLowerInvariant() -ne $item.sha256) { throw "Payload hash mismatch: $($item.path)" }
    $null=SafePath $item.path
  }
  foreach ($relative in $manifest.deletedFiles) { $null=SafePath ([string]$relative) }
  $changes=@($manifest.changedFiles | ForEach-Object {$_.path})+@($manifest.deletedFiles)
  foreach ($relative in $changes) {
    $dest=SafePath ([string]$relative); $existed=Test-Path -LiteralPath $dest -PathType Leaf; $backupPath=Join-Path $backup $relative
    if ($existed) { $parent=Split-Path -Parent $backupPath; if ($parent) {New-Item -ItemType Directory -Force $parent|Out-Null}; Copy-Item -LiteralPath $dest -Destination $backupPath }
    $journal.Add([pscustomobject]@{destination=$dest;backup=$backupPath;existed=$existed})
  }
  foreach ($item in $manifest.changedFiles) {
    $dest=SafePath $item.path; $parent=Split-Path -Parent $dest; if ($parent) {New-Item -ItemType Directory -Force $parent|Out-Null}
    Copy-Item -LiteralPath (Join-Path (Join-Path $extract 'payload') $item.path) -Destination $dest -Force
  }
  foreach ($relative in $manifest.deletedFiles) { $dest=SafePath ([string]$relative); if (Test-Path -LiteralPath $dest) {Remove-Item -LiteralPath $dest -Force} }
  foreach ($item in $manifest.files) {
    $dest=SafePath $item.path
    if (!(Test-Path -LiteralPath $dest -PathType Leaf) -or (Get-FileHash -LiteralPath $dest -Algorithm SHA256).Hash.ToLowerInvariant() -ne $item.sha256) { throw "Post-update verification failed: $($item.path)" }
  }
  foreach ($relative in $manifest.deletedFiles) { if (Test-Path -LiteralPath (SafePath ([string]$relative))) {throw "Deleted file remains: $relative"} }
  Write-DeltaLog "Delta payload applied and all $(@($manifest.files).Count) target files verified."
  Start-Process -FilePath (Join-Path $InstallDirectory $AppExe) -WorkingDirectory $InstallDirectory
  Write-DeltaLog 'Updated application relaunched successfully.'
  Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue
  exit 0
} catch {
  $failure=$_.Exception.Message
  Write-DeltaLog "ERROR: $failure"
  for ($i=$journal.Count-1;$i -ge 0;$i--) {
    $entry=$journal[$i]
    try {
      if ($entry.existed) { $parent=Split-Path -Parent $entry.destination; if ($parent) {New-Item -ItemType Directory -Force $parent|Out-Null}; Copy-Item -LiteralPath $entry.backup -Destination $entry.destination -Force }
      elseif (Test-Path -LiteralPath $entry.destination) {Remove-Item -LiteralPath $entry.destination -Force}
    } catch { Write-DeltaLog "ROLLBACK ERROR: $_" }
  }
  Write-DeltaLog 'Rollback attempt finished; trying to reopen the application.'
  Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue
  try {Start-Process -FilePath (Join-Path $InstallDirectory $AppExe) -WorkingDirectory $InstallDirectory} catch {Write-DeltaLog "APP RESTART ERROR: $_"}
  try {Add-Type -AssemblyName PresentationFramework; [System.Windows.MessageBox]::Show("Delta update failed; rollback was attempted. $failure. Log: $LogPath",'NotDev VPN Update')|Out-Null} catch {}
  exit 1
}
''', flush: true);

      if (!await helper.exists() || (await helper.length()) == 0) {
        throw const UpdateException('Could not write the Delta update helper script.');
      }
      if (await logFile.exists()) await logFile.delete();
      await logFile.writeAsString(
        '[${DateTime.now().toIso8601String()}] App prepared Delta helper for PID $currentPid.\n',
        flush: true,
      );

      // Use an absolute executable path and pass the real parent PID as a numeric argument.
      // The helper logs every stage to %TEMP% so a failed detached launch is diagnosable.
      final helperProcess = await Process.start(
        powershell.path,
        [
          '-NoProfile',
          '-NonInteractive',
          '-WindowStyle',
          'Hidden',
          '-ExecutionPolicy',
          'Bypass',
          '-File',
          helper.path,
          '-TargetPid',
          currentPid.toString(),
          '-PackagePath',
          installerPath,
          '-InstallDirectory',
          installDirectory,
          '-AppExe',
          executableName,
          '-Product',
          appProduct,
          '-BaseVersion',
          appVersion,
          '-TargetVersion',
          downloadedUpdateVersion ?? appVersion,
          '-LogPath',
          logFile.path,
        ],
        mode: ProcessStartMode.detached,
      );
      if (helperProcess.pid <= 0) {
        throw const UpdateException('Windows did not start the Delta update helper.');
      }
      exit(0);
    }

    final currentPid = pid;
    final tempDirectory = Directory.systemTemp;
    final helper = File(
      '${tempDirectory.path}${Platform.pathSeparator}notdev-update-launcher-$currentPid.ps1',
    );
    final logFile = File(
      '${tempDirectory.path}${Platform.pathSeparator}notdev-update-launcher-$currentPid.log',
    );
    final windowsDirectory = Platform.environment['WINDIR'] ?? r'C:\Windows';
    final powershell = File(
      '$windowsDirectory${Platform.pathSeparator}System32${Platform.pathSeparator}WindowsPowerShell${Platform.pathSeparator}v1.0${Platform.pathSeparator}powershell.exe',
    );
    if (!await powershell.exists()) {
      throw UpdateException('Windows PowerShell was not found at ${powershell.path}.');
    }
    await helper.writeAsString(r'''
param(
  [Parameter(Mandatory=$true)][int]$TargetPid,
  [Parameter(Mandatory=$true)][string]$InstallerPath,
  [Parameter(Mandatory=$true)][string]$LogPath
)
$ErrorActionPreference = 'Stop'
function Write-UpdateLog([string]$Message) {
  try { Add-Content -LiteralPath $LogPath -Value "[$(Get-Date -Format o)] $Message" -Encoding UTF8 } catch {}
}
try {
  Write-UpdateLog "Helper started. Helper PID=$PID; target PID=$TargetPid."
  while (Get-Process -Id $TargetPid -ErrorAction SilentlyContinue) {
    Start-Sleep -Seconds 1
  }
  Write-UpdateLog 'Target application exited.'
  if (!(Test-Path -LiteralPath $InstallerPath -PathType Leaf)) {
    throw "Installer not found: $InstallerPath"
  }
  Start-Process -FilePath $InstallerPath
  Write-UpdateLog 'Full installer launched.'
} catch {
  Write-UpdateLog "ERROR: $_"
  try {
    Add-Type -AssemblyName PresentationFramework
    [System.Windows.MessageBox]::Show("NotDev VPN could not start the installer. See log: $LogPath",'NotDev VPN Update') | Out-Null
  } catch {}
  exit 1
}
''', flush: true);
    if (!await helper.exists() || (await helper.length()) == 0) {
      throw const UpdateException('Could not write the update launcher script.');
    }
    await logFile.writeAsString(
      '[${DateTime.now().toIso8601String()}] App prepared full-update launcher for PID $currentPid.\n',
      flush: true,
    );
    final helperProcess = await Process.start(
      powershell.path,
      [
        '-NoProfile',
        '-NonInteractive',
        '-WindowStyle',
        'Hidden',
        '-ExecutionPolicy',
        'Bypass',
        '-File',
        helper.path,
        '-TargetPid',
        currentPid.toString(),
        '-InstallerPath',
        installerPath,
        '-LogPath',
        logFile.path,
      ],
      mode: ProcessStartMode.detached,
    );
    if (helperProcess.pid <= 0) {
      throw const UpdateException('Windows did not start the full-update helper.');
    }
    // The detached helper waits for this exact process to exit before launching Setup.
    exit(0);
  }

  /// Replaces Xray's GeoIP/GeoSite pair with the selected country's sources, through the tunnel
  /// when connected (like [checkForUpdate]). A running connection uses them once it reconnects.
  Future<void> updateGeoAssets({
    void Function(String file, int received, int? total)? onProgress,
  }) async {
    final country = profile.routing.geoCountry;
    final client = proxiedClient(isConnected ? LocalProxy.port : null);
    try {
      final files = await GeoAssetsDownloader(
        client,
      ).download(country: country, onProgress: onProgress);
      await VpnChannel.saveGeoAssets(files);
      // Persist the country marker and fingerprint only after the verified Geo pair is saved.
      // This prevents init() from mistaking our own download for an external asset replacement.
      final fingerprint = await VpnChannel.geoAssetsFingerprint();
      if (fingerprint == null) {
        throw StateError("Couldn't verify the saved geo assets.");
      }
      await VpnChannel.saveGeoAssetsCountryMarker(country);
      await _prefs.setString(_kGeoAssetsCountry, country);
      await _prefs.setString(_kGeoAssetsFingerprint, fingerprint);
      _profile = null;
      _markChangedWhileConnected();
      notifyListeners();
      await _prefs.setString(_kGeoAssetsUpdatedAt, DateTime.now().toUtc().toIso8601String());
    } on GeoAssetsException catch (e) {
      throw StateError(e.message);
    } on PlatformException catch (e) {
      throw StateError(e.message ?? "Couldn't save the geo assets");
    } finally {
      client.close();
    }
  }

  /// Gets bridges of [transports] from Tor Project (Moat). Goes through the tunnel when
  /// connected, since bridges.torproject.org is often filtered.
  Future<List<String>> fetchTorBridges(List<String> transports) async {
    try {
      return await TorBridgeFetcher(
        proxyPort: isConnected ? LocalProxy.port : null,
      ).fetch(transports);
    } on TorBridgesException catch (e) {
      throw StateError(
        isConnected
            ? e.message
            : '${e.message}. Connect first, then try again.',
      );
    }
  }

  /// Removes one custom bridge while preserving every other saved bridge.
  void removeTorBridge(String line) {
    final current = profile.tor.bridges;
    final updated = [...current]..remove(line);
    if (updated.length != current.length) write('tor.bridges', updated);
  }

  /// Adds [lines] to the custom bridges, skipping ones already there; returns how many were added.
  int installTorBridges(List<String> lines) {
    final current = profile.tor.bridges;
    final added = lines.where((l) => !current.contains(l)).toSet().toList();
    if (added.isNotEmpty) write('tor.bridges', [...current, ...added]);
    return added.length;
  }

  /// Adds scan results to the selected protocol's existing endpoint setting.
  int installScannedIPs(List<String> ips, {required String protocol, required int port}) {
    final path = switch (protocol) {
      'vless' => 'vless.cleanIps',
      'warp' => 'warp.endpoints',
      'masque' => 'masque.endpoints',
      _ => throw ArgumentError.value(protocol, 'protocol'),
    };
    final current = readList(path);
    final values = ips.map((ip) {
      if (protocol == 'vless') return ip;
      return ip.contains(':') ? '[$ip]:$port' : '$ip:$port';
    });
    final added = values.where((value) => !current.contains(value)).toSet().toList();
    if (added.isNotEmpty) write(path, [...current, ...added]);
    return added.length;
  }

  Future<void> testPing() async {
    if (!isConnected || pinging) return;
    pinging = true;
    notifyListeners();
    try {
      pingMs = await VpnChannel.measureDelay();
    } catch (_) {
      pingMs = -1;
    }
    pinging = false;
    notifyListeners();
  }

  /// Looks up the exit IPs through the tunnel (panel's "My IP").
  Future<void> refreshMyIps() async {
    if (!isConnected || loadingIps) return;
    loadingIps = true;
    notifyListeners();
    try {
      myIps = await fetchMyIps(proxyPort: LocalProxy.port);
    } finally {
      loadingIps = false;
      if (!isConnected) myIps = null;
      notifyListeners();
    }
  }

  /// The LAN address can change (Wi-Fi switch, hotspot on/off), so it's re-checked often.
  Future<void> refreshLanIp() async {
    final ip = await lanIPv4();
    if (ip == lanIp) return;
    lanIp = ip;
    notifyListeners();
  }

  // endregion

  // region Cloudflare API access

  /// Runs [action] with the API (routing and fallbacks are [CloudflareClient]'s).
  Future<T> _withApi<T>(
    String token,
    Future<T> Function(CloudflareApi api) action,
  ) async {
    final api = CloudflareApi(token);
    try {
      return await action(api);
    } finally {
      api.close();
    }
  }

  /// [_withApi], with Cloudflare's errors as [StateError]s for the UI.
  Future<T> _cf<T>(
    String token,
    Future<T> Function(CloudflareApi api) action,
  ) async {
    try {
      return await _withApi(token, action);
    } on CloudflareException catch (e) {
      throw StateError(e.message);
    }
  }

  // endregion

  // region deployments

  final _deploying = <String>{};
  final _deployAgain = <String>{};

  /// Why a deployment's last redeploy failed, by [deploymentKey].
  final deployErrors = <String, String>{};

  bool isDeploying(SavedCfAccount a, Deployment d) =>
      _deploying.contains(deploymentKey(a, d));

  /// A newer worker script than [d]'s is bundled.
  static bool updateAvailable(Deployment d) =>
      d.version < CloudflareApi.workerVersion;

  ({SavedCfAccount account, Deployment deployment})? _find(
    String accountId,
    WorkerType type,
  ) {
    final a = cfAccounts.where((a) => a.id == accountId).firstOrNull;
    final d = a?.deployment(type);
    return a == null || d == null ? null : (account: a, deployment: d);
  }

  /// Replaces [d] (by type) in [account] and saves.
  void _putDeployment(SavedCfAccount account, Deployment d) {
    final current = cfAccounts.where((a) => a.id == account.id).firstOrNull;
    if (current == null) return;
    unawaited(
      _saveAccounts([
        for (final a in cfAccounts)
          a.id == account.id ? current.withDeployment(d) : a,
      ]),
    );
  }

  /// Deploys the bundled script with the deployment's current ENV (also the script update).
  /// One at a time per deployment: a change while one runs deploys again after it.
  Future<void> redeploy(SavedCfAccount account, WorkerType type) async {
    final key = '${account.id}/${type.name}';
    if (!_deploying.add(key)) {
      _deployAgain.add(key);
      return;
    }
    deployErrors.remove(key);
    notifyListeners();
    try {
      do {
        _deployAgain.remove(key);
        final e = _find(account.id, type);
        if (e == null) break;
        final d = e.deployment;
        final env = CloudflareApi.encodeEnv(
          uuid: e.account.uuid,
          proxyIps: d.vless.proxyIps,
          fallbackUrl: d.vless.fallbackUrl ?? '',
        );
        final host = await _withApi(
          e.account.token,
          (api) => type == WorkerType.pages
              ? api.deployPages(e.account.id, d.name, env, create: false)
              : api.deployWorker(e.account.id, d.name, env),
        );
        final now = _find(account.id, type);
        if (now != null) {
          _putDeployment(
            now.account,
            now.deployment.copyWith(
              host: host,
              version: CloudflareApi.workerVersion,
              pending: _deployAgain.contains(key),
            ),
          );
        }
      } while (_deployAgain.contains(key));
    } catch (e) {
      _deployAgain.remove(key);
      deployErrors[key] = e is CloudflareException ? e.message : '$e';
    } finally {
      _deploying.remove(key);
      notifyListeners();
    }
  }

  /// Redeploys what's due: changes that didn't deploy, and scripts older than
  /// [CloudflareApi.minWorkerVersion] (e.g. the app installed again after a long while).
  void _redeployDue() {
    for (final e in deployments) {
      final d = e.deployment;
      if (d.pending || d.version < CloudflareApi.minWorkerVersion) {
        unawaited(redeploy(e.account, d.type));
      }
    }
  }

  // endregion

  // region usage

  /// Refreshes the 24-hour Workers request usage for the selected deployment's account.
  Future<void> refreshUsage() async {
    final s = selected, w = worker;
    if (s == null || w == null || loadingUsage) return;
    loadingUsage = true;
    usageError = null;
    notifyListeners();
    try {
      // Pages Functions are reported under the project name, like Workers scripts.
      usage = await _withApi(
        s.account.token,
        (api) => api.workerUsage(w.accountId, w.name),
      );
    } catch (e) {
      usageError = e is CloudflareException
          ? e.message
          : 'Could not load usage';
    } finally {
      loadingUsage = false;
      notifyListeners();
    }
  }

  /// Loads usage for a specific saved account without changing the active VPN deployment.
  Future<void> refreshUsageForAccount(SavedCfAccount account) async {
    if (loadingUsageAccounts.contains(account.id)) return;
    final type = selected?.deployment.type ?? WorkerType.workers;
    final deployment = account.deployment(type) ?? account.deployments.firstOrNull;
    if (deployment == null) return;
    loadingUsageAccounts.add(account.id);
    usageErrorsByAccount.remove(account.id);
    notifyListeners();
    try {
      usageByAccount[account.id] = await _withApi(
        account.token,
        (api) => api.workerUsage(account.id, deployment.name),
      );
    } catch (e) {
      usageErrorsByAccount[account.id] = e is CloudflareException
          ? e.message
          : 'Could not load usage';
    } finally {
      loadingUsageAccounts.remove(account.id);
      notifyListeners();
    }
  }

  // endregion

  // region worker

  /// Waits for the selected deployment to come online: a WebSocket handshake, as a VPN client
  /// would start one. New workers.dev / pages.dev hosts take a little while to go live.
  /// Returns false if it's still unreachable (~2 minutes).
  Future<bool> waitForWorkerOnline() async {
    final w = worker;
    if (w == null) return false;
    for (var i = 0; i < 40; i++) {
      try {
        final socket = await WebSocket.connect('wss://${w.host}/')
            .timeout(const Duration(seconds: 10));
        await socket.close();
        return true;
      } catch (_) {
        await Future<void>.delayed(const Duration(seconds: 3));
      }
    }
    return false;
  }

  ({SavedCfAccount account, Deployment deployment}) _manageable() =>
      selected ??
      (throw StateError('No VPN worker yet. Add a Cloudflare account first.'));

  /// Routes [hostname] to the selected deployment in Cloudflare (replacing its previous one).
  Future<void> setCustomDomain(String hostname) async {
    final s = _manageable();
    final w = worker!;
    if (hostname == w.customDomain) return;
    await _cf(s.account.token, (api) async {
      if (w.customDomain != null) {
        await api.detachCustomDomain(w, w.customDomain!);
      }
      await api.attachCustomDomain(w, hostname);
    });
    _putDeployment(
      s.account,
      s.deployment.copyWith(customDomain: () => hostname),
    );
    _markChangedWhileConnected();
  }

  /// Detaches the selected deployment's custom domain in Cloudflare.
  Future<void> removeCustomDomain() async {
    final s = _manageable();
    final w = worker!;
    final domain = w.customDomain;
    if (domain == null) return;
    await _cf(s.account.token, (api) => api.detachCustomDomain(w, domain));
    _putDeployment(s.account, s.deployment.copyWith(customDomain: () => null));
    _markChangedWhileConnected();
  }

  // endregion

  // region Cloudflare accounts

  Future<void> _saveAccounts(List<SavedCfAccount> accounts) async {
    cfAccounts = accounts;
    _profile = null;
    notifyListeners();
    await _secrets.write(
      key: _secretAccountsKey,
      value: jsonEncode(cfAccounts.map((a) => a.toJson()).toList()),
    );
  }

  /// Checks [token]; returns it cleaned up, its user's email and the accounts it can access.
  Future<({String token, String email, List<CfAccount> accounts})> checkCfToken(
    String token,
  ) async {
    final CloudflareApi api;
    try {
      api = CloudflareApi(token);
    } on CloudflareException catch (e) {
      throw StateError(e.message);
    }
    try {
      final accounts = await api.accounts();
      if (accounts.isEmpty) {
        throw StateError('This token has no account access');
      }
      return (
        token: api.token,
        email: await api.userEmail(),
        accounts: accounts,
      );
    } on CloudflareException catch (e) {
      throw StateError(e.message);
    } finally {
      api.close();
    }
  }

  /// Deploys a fresh [type] worker in [accountId] with [uuid] in its ENV; nothing is saved (see
  /// [addCfAccount]). Through Network failures throw [NetworkStateError].
  Future<Deployment> deployFresh({
    required String token,
    required String accountId,
    required WorkerType type,
    required String uuid,
  }) async {
    final env = CloudflareApi.encodeEnv(
      uuid: uuid,
      proxyIps: const [],
      fallbackUrl: '',
    );
    final api = CloudflareApi(token);
    try {
      final name = await api.freeName(accountId, type);
      final host = type == WorkerType.pages
          ? await api.deployPages(accountId, name, env, create: true)
          : await api.deployWorker(accountId, name, env);
      return Deployment(
        type: type,
        name: name,
        host: host,
        version: CloudflareApi.workerVersion,
      );
    } on CloudflareException catch (e) {
      throw StateError(e.message);
    } catch (e) {
      if (isNetworkError(e)) {
        throw NetworkStateError("Can't reach Cloudflare: $e");
      }
      rethrow;
    } finally {
      api.close();
    }
  }

  /// Saves [account] once its Workers and Pages are both deployed, and selects it unless a usable
  /// deployment already is. Adding an account again replaces it: its earlier workers are deleted
  /// from Cloudflare (best effort).
  Future<void> addCfAccount({
    required String token,
    required String email,
    required CfAccount account,
    required String uuid,
    required List<Deployment> deployments,
  }) async {
    final earlier = cfAccounts.where((a) => a.id == account.id).firstOrNull;
    if (earlier != null) {
      await _deleteDeployments(earlier).catchError((_) {});
    }
    final saved = SavedCfAccount(
      id: account.id,
      name: account.name,
      token: token,
      email: email,
      uuid: uuid,
      deployments: [...deployments]
        ..sort((a, b) => a.type.index.compareTo(b.type.index)),
    );
    final wasUsable = selected != null && selected!.account.id != account.id;
    await _saveAccounts([
      ...cfAccounts.where((a) => a.id != account.id),
      saved,
    ]);
    if (!wasUsable) selectDeployment(saved, saved.deployments.first);
  }

  /// Deletes [deployments] of [accountId] from Cloudflare, custom domains first (see
  /// CloudflareApi.deleteDeployment). The setup wizard uses it for a half-deployed account it
  /// skips.
  Future<void> deleteFresh({
    required String token,
    required String accountId,
    required List<Deployment> deployments,
  }) async {
    final api = CloudflareApi(token);
    try {
      for (final d in deployments) {
        await api.deleteDeployment(
          ActiveWorker(
            accountId: accountId,
            name: d.name,
            type: d.type,
            host: d.host,
            customDomain: d.customDomain,
          ),
        );
      }
    } finally {
      api.close();
    }
  }

  Future<void> _deleteDeployments(SavedCfAccount account) =>
      _cf(account.token, (api) async {
        for (final d in account.deployments) {
          await api.deleteDeployment(
            ActiveWorker(
              accountId: account.id,
              name: d.name,
              type: d.type,
              host: d.host,
              customDomain: d.customDomain,
            ),
          );
        }
      });

  /// Removes the account: its custom domains and workers from Cloudflare, then the account from
  /// this device. With [cleanUp] false (Cloudflare couldn't be reached or refused), only the
  /// latter. Network failures throw [NetworkStateError].
  Future<void> removeCfAccount(
    SavedCfAccount account, {
    bool cleanUp = true,
  }) async {
    if (selected?.account.id == account.id &&
        status != VpnStatus.disconnected) {
      await disconnect();
    }
    if (cleanUp) {
      try {
        await _deleteDeployments(account);
      } on StateError {
        rethrow;
      } catch (e) {
        if (isNetworkError(e)) {
          throw NetworkStateError("Can't reach Cloudflare: $e");
        }
        rethrow;
      }
    }
    await _saveAccounts(cfAccounts.where((a) => a.id != account.id).toList());
  }

  // endregion
}

/// Makes [AppState] available to the widget tree.
class AppScope extends InheritedNotifier<AppState> {
  const AppScope({super.key, required AppState state, required super.child})
    : super(notifier: state);

  static AppState of(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<AppScope>()!.notifier!;

  /// Access without subscribing to rebuilds (for callbacks).
  static AppState read(BuildContext context) =>
      context.getInheritedWidgetOfExactType<AppScope>()!.notifier!;
}

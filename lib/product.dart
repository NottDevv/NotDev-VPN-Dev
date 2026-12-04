/// Compile-time product selection shared by UI, storage and update handling.
///
/// Build with --dart-define=NOTDEV_PRODUCT=standard or NOTDEV_PRODUCT=firefox.
const String appProduct = String.fromEnvironment('NOTDEV_PRODUCT', defaultValue: 'standard');

const bool isFirefoxProduct = appProduct == 'firefox';

const String appProductName = 'NotDev VPN';

/// Keep each installed product's mutable files separate.
const String appDataDirectoryName = isFirefoxProduct ? 'NotDev VPN Edition 2' : 'NotDev VPN';

// CI passes the product-specific upstream + NotDev development label; 0.0.0 is a local-build sentinel.
const String appVersion = String.fromEnvironment('NOTDEV_APP_VERSION', defaultValue: '0.0.0');
const String appBuildNumber = String.fromEnvironment('NOTDEV_BUILD_NUMBER', defaultValue: '0');

/// Version used for update comparison. The Firefox marker is not part of version ordering.
String get appVersionLabel => appVersion.replaceFirst(RegExp(r'\s+F$'), '');

/// Preserve the complete product label for About and the Windows title bar.
String productVersionLabel(String version) {
  final match = RegExp(
    r'^v?(\d+\.\d+\.\d+(?:-ND\d+)?(?:\s+F)?)',
    caseSensitive: false,
  ).firstMatch(version.trim());
  return match?.group(1) ?? version;
}

/// Both products use one release tag; installer asset names must remain distinct without a product marker.
String desktopInstallerAssetName(String version) => isFirefoxProduct
    ? 'notdev-vpn-windows-x64-edition2-v.$version.exe'
    : 'notdev-vpn-windows-x64-v.$version.exe';

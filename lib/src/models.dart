/// Installed or remote version metadata for an updatable package.
class AppVersionDetails {
  final String versionName;
  final String buildNumber;
  final String? gitCommit;
  final String formattedBuildTime;

  const AppVersionDetails({
    required this.versionName,
    required this.buildNumber,
    this.gitCommit,
    required this.formattedBuildTime,
  });

  String get displayString {
    final commitPart = (gitCommit != null && gitCommit!.isNotEmpty)
        ? ' • #$gitCommit'
        : '';
    if (formattedBuildTime.isNotEmpty) {
      return 'v$versionName (Built $formattedBuildTime$commitPart)';
    }
    return 'v$versionName+$buildNumber$commitPart';
  }

  /// Formats a Unix epoch timestamp in seconds into `MMM d, HH:mm` local time.
  /// Returns an empty string if [timestampStr] is not a Unix epoch timestamp.
  static String formatEpochTimestamp(String timestampStr) {
    final epoch = int.tryParse(timestampStr);
    if (epoch == null || epoch <= 1000000000) return '';
    final dt = DateTime.fromMillisecondsSinceEpoch(epoch * 1000).toLocal();
    const monthNames = [
      'Jan',
      'Feb',
      'Mar',
      'Apr',
      'May',
      'Jun',
      'Jul',
      'Aug',
      'Sep',
      'Oct',
      'Nov',
      'Dec',
    ];
    final month = monthNames[dt.month - 1];
    final day = dt.day;
    final hour = dt.hour.toString().padLeft(2, '0');
    final minute = dt.minute.toString().padLeft(2, '0');
    return '$month $day, $hour:$minute';
  }
}

/// Hardware target sent to LAN update servers to select a compatible APK.
class UpdateDeviceTarget {
  final bool isTv;
  final String abi;

  const UpdateDeviceTarget({this.isTv = false, this.abi = ''});
}

/// Single downloadable asset entry from a GitHub Releases JSON payload.
class GithubReleaseAsset {
  final String name;
  final String downloadUrl;
  final int sizeBytes;
  final DateTime? updatedAt;

  const GithubReleaseAsset({
    required this.name,
    required this.downloadUrl,
    this.sizeBytes = 0,
    this.updatedAt,
  });
}

/// Parsed package entry returned by a LAN proxy `/api/updates/latest` endpoint.
class ProxyPackageRelease {
  final String versionName;
  final String buildNumber;
  final String? gitCommit;
  final String apkName;
  final int sizeBytes;
  final String downloadUrl;
  final String? notes;
  final String? latestVersionDisplay;

  const ProxyPackageRelease({
    required this.versionName,
    required this.buildNumber,
    this.gitCommit,
    required this.apkName,
    this.sizeBytes = 0,
    required this.downloadUrl,
    this.notes,
    this.latestVersionDisplay,
  });
}

/// Declarative spec describing one updatable package (e.g. client app or companion server).
class UpdatePackageSpec {
  final String id;
  final String title;
  final String? subtitle;
  final bool isPrimary;
  final String targetApkName;
  final String installActionLabel;
  final String notInstalledActionLabel;
  final String notInstalledStatusText;
  final bool isPlayStoreRedirectOnly;
  final Future<AppVersionDetails?> Function() loadInstalledVersion;
  final GithubReleaseAsset? Function(
    List<GithubReleaseAsset> assets,
    UpdateDeviceTarget target,
  )
  selectGithubAsset;
  final ProxyPackageRelease? Function(
    Map<String, dynamic> payload,
    String proxyBaseUrl,
  )
  extractProxyPackage;

  const UpdatePackageSpec({
    required this.id,
    required this.title,
    this.subtitle,
    this.isPrimary = false,
    required this.targetApkName,
    required this.installActionLabel,
    this.notInstalledActionLabel = 'Install',
    this.notInstalledStatusText = 'Status: Not installed on this device',
    this.isPlayStoreRedirectOnly = false,
    required this.loadInstalledVersion,
    required this.selectGithubAsset,
    required this.extractProxyPackage,
  });
}

/// Resolved update status for a single [UpdatePackageSpec].
class PackageUpdateStatus {
  final UpdatePackageSpec spec;
  final AppVersionDetails? installedVersion;
  final String latestVersionDisplay;
  final String latestBuildNumber;
  final String? latestCommit;
  final String versionName;
  final String apkName;
  final int sizeBytes;
  final bool hasUpdate;
  final String? downloadUrl;
  final String? notes;
  final String source;

  const PackageUpdateStatus({
    required this.spec,
    required this.installedVersion,
    required this.latestVersionDisplay,
    required this.latestBuildNumber,
    this.latestCommit,
    required this.versionName,
    required this.apkName,
    this.sizeBytes = 0,
    required this.hasUpdate,
    this.downloadUrl,
    this.notes,
    required this.source,
  });

  bool get isInstalled => installedVersion != null;
}

/// Aggregated result from checking GitHub Releases and the local LAN proxy in parallel.
class UpdateCheckResult {
  final List<PackageUpdateStatus> packages;
  final String? checkedProxyBaseUrl;
  final String? githubError;
  final String? proxyError;
  final String? flatpakDownloadUrl;

  const UpdateCheckResult({
    required this.packages,
    this.checkedProxyBaseUrl,
    this.githubError,
    this.proxyError,
    this.flatpakDownloadUrl,
  });

  PackageUpdateStatus get primaryPackage {
    for (final pkg in packages) {
      if (pkg.spec.isPrimary) return pkg;
    }
    return packages.first;
  }
}

/// Enables Flatpak update mode inside [AppUpdatesDialog] with a copyable install command.
class FlatpakUpdateConfig {
  final String defaultDownloadUrl;
  final String Function(String downloadUrl)? installCommandBuilder;

  const FlatpakUpdateConfig({
    required this.defaultDownloadUrl,
    this.installCommandBuilder,
  });
}

/// HTTP status error surfaced when a remote update feed or download fails.
class UpdateHttpException implements Exception {
  final int statusCode;
  final String message;

  const UpdateHttpException(this.statusCode, this.message);

  @override
  String toString() => message.isNotEmpty
      ? 'Server returned HTTP $statusCode: $message'
      : 'Server returned HTTP $statusCode';
}

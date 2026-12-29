import 'models.dart';

/// Host-app platform abstraction for device targeting, APK installation, and external links.
abstract interface class UpdatePlatformBridge {
  Future<UpdateDeviceTarget> getDeviceTarget();
  Future<String> getFilesDir();
  Future<bool> canInstallPackages();
  Future<void> openInstallSettings();
  Future<String> installApk(String filePath);
  Future<bool> launchExternalUrl(String url);
}

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'app_updater_service.dart';
import 'models.dart';

/// Shared dark-mode update dialog with zero URL inputs and zero track tabs.
/// Automatically checks GitHub Releases and the local LAN proxy in parallel,
/// renders one card per configured package, and supports optional Flatpak mode.
class AppUpdatesDialog extends StatefulWidget {
  final AppUpdaterService updaterService;
  final String title;
  final FlatpakUpdateConfig? flatpakConfig;
  final Widget Function(Future<AppVersionDetails?> versionFuture)?
  versionBannerBuilder;

  const AppUpdatesDialog({
    super.key,
    required this.updaterService,
    this.title = 'App Updates & Releases',
    this.flatpakConfig,
    this.versionBannerBuilder,
  });

  @override
  State<AppUpdatesDialog> createState() => _AppUpdatesDialogState();
}

class _AppUpdatesDialogState extends State<AppUpdatesDialog> {
  static const Color _dialogBg = Color(0xFF1E293B);
  static const Color _cardBg = Color(0xFF0F172A);
  static const Color _progressBg = Color(0xFF020617);
  static const Color _primaryBlue = Color(0xFF0D7FF2);
  static const Color _accentSky = Color(0xFF38BDF8);
  static const Color _accentSkyLight = Color(0xFF4FC3F7);
  static const Color _successGreen = Color(0xFF4ADE80);
  static const Color _successBorder = Color(0xFF22C55E);
  static const Color _warningAmber = Color(0xFFFBBF24);
  static const Color _warningFill = Color(0xFFF59E0B);
  static const Color _mutedText = Color(0xFF94A3B8);
  static const Color _dividerBorder = Color(0xFF334155);
  static const Color _errorText = Color(0xFFFCA5A5);

  final FocusNode _checkButtonFocusNode = FocusNode(
    debugLabel: 'updater_check_button',
  );
  final FocusNode _primaryUpdateFocusNode = FocusNode(
    debugLabel: 'updater_primary_action_button',
  );

  late final Future<AppVersionDetails?> _primaryInstalledFuture;
  bool _isChecking = false;
  bool _copiedCommand = false;
  UpdateCheckResult? _result;
  String? _errorMessage;

  final Map<String, bool> _installingById = {};
  final Map<String, double> _progressById = {};
  final Map<String, String> _statusById = {};

  static final ButtonStyle _primaryButtonStyle = ButtonStyle(
    backgroundColor: WidgetStateProperty.resolveWith<Color>(
      (states) => states.contains(WidgetState.disabled)
          ? _primaryBlue.withValues(alpha: 0.45)
          : _primaryBlue,
    ),
    foregroundColor: WidgetStateProperty.resolveWith<Color>(
      (states) => states.contains(WidgetState.disabled)
          ? Colors.white.withValues(alpha: 0.45)
          : Colors.white,
    ),
    padding: const WidgetStatePropertyAll<EdgeInsetsGeometry>(
      EdgeInsets.symmetric(horizontal: 18, vertical: 12),
    ),
    shape: WidgetStatePropertyAll<OutlinedBorder>(
      RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
    ),
    side: WidgetStateProperty.resolveWith<BorderSide>(
      (states) => states.contains(WidgetState.focused)
          ? const BorderSide(color: Colors.white, width: 2)
          : BorderSide.none,
    ),
  );

  static final ButtonStyle _secondaryOutlinedStyle = ButtonStyle(
    foregroundColor: WidgetStateProperty.resolveWith<Color>(
      (states) => states.contains(WidgetState.disabled)
          ? _accentSkyLight.withValues(alpha: 0.45)
          : _accentSkyLight,
    ),
    padding: const WidgetStatePropertyAll<EdgeInsetsGeometry>(
      EdgeInsets.symmetric(horizontal: 16, vertical: 12),
    ),
    shape: WidgetStatePropertyAll<OutlinedBorder>(
      RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
    ),
    side: WidgetStateProperty.resolveWith<BorderSide>((states) {
      if (states.contains(WidgetState.focused)) {
        return const BorderSide(color: Colors.white, width: 2);
      }
      if (states.contains(WidgetState.disabled)) {
        return BorderSide(color: _accentSky.withValues(alpha: 0.45));
      }
      return const BorderSide(color: _accentSky);
    }),
  );

  static final ButtonStyle _closeButtonStyle = ButtonStyle(
    foregroundColor: WidgetStateProperty.resolveWith<Color>(
      (states) => states.contains(WidgetState.focused)
          ? Colors.white
          : const Color(0xFFCBD5E1),
    ),
    shape: WidgetStatePropertyAll<OutlinedBorder>(
      RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
    ),
    side: WidgetStateProperty.resolveWith<BorderSide>(
      (states) => states.contains(WidgetState.focused)
          ? const BorderSide(color: Colors.white, width: 2)
          : BorderSide.none,
    ),
  );

  static String _formatError(Object error) {
    final text = error.toString().trim();
    const prefix = 'Exception: ';
    return text.startsWith(prefix) ? text.substring(prefix.length) : text;
  }

  UpdatePackageSpec get _primarySpec {
    for (final spec in widget.updaterService.packages) {
      if (spec.isPrimary) return spec;
    }
    return widget.updaterService.packages.first;
  }

  @override
  void initState() {
    super.initState();
    _primaryInstalledFuture = _primarySpec.loadInstalledVersion();
    unawaited(_performCheck());
  }

  @override
  void dispose() {
    _checkButtonFocusNode.dispose();
    _primaryUpdateFocusNode.dispose();
    super.dispose();
  }

  bool get _anyInstalling => _installingById.values.any((v) => v);

  void _restoreActionFocus() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final primary = _result?.primaryPackage;
      final canFocusPrimaryUpdate =
          widget.flatpakConfig == null &&
          _errorMessage == null &&
          primary != null &&
          primary.hasUpdate &&
          primary.downloadUrl != null &&
          !primary.spec.isPlayStoreRedirectOnly &&
          !(_installingById[primary.spec.id] ?? false);
      if (canFocusPrimaryUpdate) {
        _primaryUpdateFocusNode.requestFocus();
      } else {
        _checkButtonFocusNode.requestFocus();
      }
    });
  }

  Future<void> _performCheck() async {
    if (_isChecking || _anyInstalling) return;
    setState(() {
      _isChecking = true;
      _errorMessage = null;
      _copiedCommand = false;
    });

    try {
      final result = await widget.updaterService.checkForUpdates(
        includeLocalProxy: widget.flatpakConfig == null,
      );
      if (!mounted) return;
      setState(() {
        _isChecking = false;
        _result = result;
      });
      _restoreActionFocus();
    } catch (e) {
      if (!mounted) return;
      widget.updaterService.logger?.call('[UPDATER] Update check failed: $e');
      setState(() {
        _isChecking = false;
        _result = null;
        _errorMessage = _formatError(e);
      });
      _restoreActionFocus();
    }
  }

  Future<void> _installPackage(PackageUpdateStatus status) async {
    final pkgId = status.spec.id;
    if (_installingById[pkgId] == true) return;
    if (status.downloadUrl == null) return;

    setState(() {
      _errorMessage = null;
      _installingById[pkgId] = true;
      _progressById[pkgId] = 0.0;
      _statusById[pkgId] = 'Starting ${status.spec.title} download...';
    });

    try {
      await widget.updaterService.downloadAndInstallUpdate(
        status,
        proxyBaseUrl: _result?.checkedProxyBaseUrl,
        onProgress: (progress, message) {
          if (!mounted) return;
          setState(() {
            _progressById[pkgId] = progress;
            _statusById[pkgId] = message;
          });
        },
      );
      if (!mounted) return;
      setState(() {
        _installingById[pkgId] = false;
      });
    } catch (e) {
      if (!mounted) return;
      widget.updaterService.logger?.call(
        '[UPDATER] Package install failed ($pkgId): $e',
      );
      setState(() {
        _installingById[pkgId] = false;
        _errorMessage = '${status.spec.title} update error: ${_formatError(e)}';
      });
      _restoreActionFocus();
    }
  }

  Widget _buildDefaultBanner(Future<AppVersionDetails?> versionFuture) {
    return FutureBuilder<AppVersionDetails?>(
      future: versionFuture,
      builder: (context, snapshot) {
        final label = snapshot.data?.displayString ?? 'v1.0.0';
        return Container(
          margin: const EdgeInsets.only(bottom: 14),
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
          decoration: BoxDecoration(
            color: _cardBg,
            borderRadius: BorderRadius.circular(8),
            border: Border.all(color: _dividerBorder),
          ),
          child: Row(
            children: [
              const Icon(
                Icons.info_outline_rounded,
                size: 16,
                color: _accentSky,
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  'Installed: $label',
                  style: const TextStyle(
                    color: Colors.white,
                    fontSize: 12,
                    fontWeight: FontWeight.w500,
                  ),
                ),
              ),
            ],
          ),
        );
      },
    );
  }

  Widget _buildFlatpakSection(FlatpakUpdateConfig config) {
    final primary = _result?.primaryPackage;
    final hasUpdate = primary?.hasUpdate ?? false;
    final downloadUrl =
        _result?.flatpakDownloadUrl ?? config.defaultDownloadUrl;
    final command =
        config.installCommandBuilder?.call(downloadUrl) ??
        AppUpdaterService.buildFlatpakInstallCommand(
          downloadUrl: downloadUrl,
          defaultDownloadUrl: config.defaultDownloadUrl,
        );

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (primary != null) ...[
          Container(
            margin: const EdgeInsets.only(bottom: 14),
            padding: const EdgeInsets.all(14),
            decoration: BoxDecoration(
              color: _cardBg,
              borderRadius: BorderRadius.circular(12),
              border: Border.all(
                color: hasUpdate
                    ? _primaryBlue
                    : _successBorder.withValues(alpha: 0.4),
                width: 1.5,
              ),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Row(
                  children: [
                    Icon(
                      hasUpdate
                          ? Icons.new_releases_rounded
                          : Icons.check_circle_rounded,
                      color: hasUpdate ? _accentSky : _successGreen,
                      size: 20,
                    ),
                    const SizedBox(width: 8),
                    const Expanded(
                      child: Text(
                        'GitHub Release Status',
                        style: TextStyle(
                          fontWeight: FontWeight.bold,
                          color: Colors.white,
                          fontSize: 14,
                        ),
                      ),
                    ),
                    _buildStatusBadge(
                      label: hasUpdate ? 'Update Available' : 'Up to date',
                      color: hasUpdate ? _accentSky : _successGreen,
                    ),
                  ],
                ),
                const SizedBox(height: 8),
                Text(
                  'Latest: ${primary.latestVersionDisplay}',
                  style: TextStyle(
                    color: hasUpdate ? _accentSky : _mutedText,
                    fontSize: 12,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ],
            ),
          ),
        ],
        Container(
          padding: const EdgeInsets.all(12),
          decoration: BoxDecoration(
            color: _cardBg,
            borderRadius: BorderRadius.circular(10),
            border: Border.all(color: _dividerBorder),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              const Text(
                'Flatpak Install / Update Command:',
                style: TextStyle(
                  color: Colors.white,
                  fontSize: 12,
                  fontWeight: FontWeight.bold,
                ),
              ),
              const SizedBox(height: 8),
              SelectableText(
                command,
                key: const Key('flatpak_install_command'),
                style: const TextStyle(
                  color: Color(0xFFE2E8F0),
                  fontSize: 11,
                  fontFamily: 'monospace',
                ),
              ),
              const SizedBox(height: 10),
              OutlinedButton.icon(
                key: const Key('copy_flatpak_command_button'),
                style: _secondaryOutlinedStyle,
                icon: Icon(
                  _copiedCommand ? Icons.check_rounded : Icons.copy_rounded,
                  size: 16,
                ),
                label: Text(_copiedCommand ? 'Copied!' : 'Copy Command'),
                onPressed: () async {
                  await Clipboard.setData(ClipboardData(text: command));
                  if (!mounted) return;
                  setState(() => _copiedCommand = true);
                },
              ),
            ],
          ),
        ),
      ],
    );
  }

  Widget _buildStatusBadge({required String label, required Color color}) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.2),
        borderRadius: BorderRadius.circular(12),
      ),
      child: Text(
        label,
        style: TextStyle(
          fontSize: 11,
          fontWeight: FontWeight.bold,
          color: color,
        ),
      ),
    );
  }

  Widget _buildPackageCard(PackageUpdateStatus pkg, int index) {
    final isInstalled = pkg.isInstalled;
    final hasUpdate = pkg.hasUpdate;
    final isInstalling = _installingById[pkg.spec.id] ?? false;
    final progress = _progressById[pkg.spec.id] ?? 0.0;
    final statusText = _statusById[pkg.spec.id] ?? '';

    final Color borderColor;
    final Color badgeColor;
    final String badgeLabel;
    final IconData statusIcon;

    if (!isInstalled) {
      borderColor = hasUpdate ? _primaryBlue : _dividerBorder;
      badgeColor = _warningAmber;
      badgeLabel = 'Not Installed';
      statusIcon = Icons.dns_rounded;
    } else if (hasUpdate) {
      borderColor = _primaryBlue;
      badgeColor = _accentSky;
      badgeLabel = 'Update Available';
      statusIcon = Icons.new_releases_rounded;
    } else {
      borderColor = _successBorder.withValues(alpha: 0.4);
      badgeColor = _successGreen;
      badgeLabel = 'Up to date';
      statusIcon = Icons.check_circle_rounded;
    }

    final actionLabel = isInstalled
        ? pkg.spec.installActionLabel
        : pkg.spec.notInstalledActionLabel;
    final showAction =
        pkg.downloadUrl != null && (hasUpdate || !isInstalled || isInstalling);

    final sizeText = pkg.sizeBytes > 0
        ? ' • ${(pkg.sizeBytes / (1024 * 1024)).toStringAsFixed(1)} MB'
        : '';

    return Container(
      key: Key('updater_package_card_${pkg.spec.id}'),
      margin: EdgeInsets.only(top: index == 0 ? 0 : 12),
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: _cardBg,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: borderColor, width: 1.5),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Icon(
                statusIcon,
                color: !isInstalled
                    ? _accentSky
                    : (hasUpdate ? _accentSky : _successGreen),
                size: 20,
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  pkg.spec.title,
                  style: const TextStyle(
                    fontWeight: FontWeight.bold,
                    color: Colors.white,
                    fontSize: 15,
                  ),
                ),
              ),
              _buildStatusBadge(
                label: badgeLabel,
                color: !isInstalled && !hasUpdate ? _warningFill : badgeColor,
              ),
            ],
          ),
          const SizedBox(height: 10),
          Text(
            isInstalled
                ? 'Installed: ${pkg.installedVersion!.displayString}'
                : pkg.spec.notInstalledStatusText,
            style: const TextStyle(
              color: _mutedText,
              fontSize: 11,
              fontFamily: 'monospace',
            ),
          ),
          if (pkg.latestVersionDisplay.isNotEmpty) ...[
            const SizedBox(height: 4),
            Text(
              'Latest (${pkg.source}): ${pkg.latestVersionDisplay}$sizeText',
              style: TextStyle(
                color: hasUpdate ? _accentSky : _mutedText,
                fontSize: 12,
                fontWeight: hasUpdate ? FontWeight.w600 : FontWeight.normal,
              ),
            ),
          ],
          if (pkg.spec.subtitle != null && pkg.spec.subtitle!.isNotEmpty) ...[
            const SizedBox(height: 6),
            Text(
              pkg.spec.subtitle!,
              style: const TextStyle(
                color: _mutedText,
                fontSize: 11,
                height: 1.3,
              ),
            ),
          ],
          if (showAction) ...[
            const SizedBox(height: 12),
            if (pkg.spec.isPlayStoreRedirectOnly)
              SizedBox(
                width: double.infinity,
                child: OutlinedButton.icon(
                  key: Key('updater_redirect_button_${pkg.spec.id}'),
                  icon: const Icon(Icons.open_in_browser_rounded, size: 18),
                  label: Text('$actionLabel on GitHub'),
                  style: _secondaryOutlinedStyle,
                  onPressed: () {
                    unawaited(
                      widget.updaterService.platformBridge.launchExternalUrl(
                        widget.updaterService.githubReleasesPageUrl,
                      ),
                    );
                  },
                ),
              )
            else if (isInstalling)
              Container(
                padding: const EdgeInsets.all(10),
                decoration: BoxDecoration(
                  color: _progressBg,
                  borderRadius: BorderRadius.circular(8),
                  border: Border.all(
                    color: pkg.spec.isPrimary ? _primaryBlue : _accentSky,
                  ),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    LinearProgressIndicator(
                      value: progress > 0 ? progress : null,
                      backgroundColor: _dialogBg,
                      valueColor: AlwaysStoppedAnimation<Color>(
                        pkg.spec.isPrimary ? _primaryBlue : _accentSky,
                      ),
                    ),
                    const SizedBox(height: 6),
                    Text(
                      statusText.isNotEmpty
                          ? statusText
                          : 'Updating ${pkg.spec.title}...',
                      textAlign: TextAlign.center,
                      style: const TextStyle(
                        color: Colors.white,
                        fontSize: 11,
                        fontWeight: FontWeight.bold,
                      ),
                    ),
                  ],
                ),
              )
            else if (pkg.spec.isPrimary)
              SizedBox(
                width: double.infinity,
                child: ElevatedButton.icon(
                  key: const Key('updater_primary_action_button'),
                  focusNode: _primaryUpdateFocusNode,
                  icon: const Icon(Icons.system_update_rounded, size: 18),
                  label: Text(actionLabel),
                  style: _primaryButtonStyle,
                  onPressed: () => unawaited(_installPackage(pkg)),
                ),
              )
            else
              SizedBox(
                width: double.infinity,
                child: OutlinedButton.icon(
                  key: Key('updater_action_button_${pkg.spec.id}'),
                  icon: Icon(
                    isInstalled
                        ? Icons.system_update_rounded
                        : Icons.download_rounded,
                    size: 18,
                  ),
                  label: Text(actionLabel),
                  style: _secondaryOutlinedStyle,
                  onPressed: () => unawaited(_installPackage(pkg)),
                ),
              ),
          ],
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final flatpak = widget.flatpakConfig;
    final banner =
        widget.versionBannerBuilder?.call(_primaryInstalledFuture) ??
        _buildDefaultBanner(_primaryInstalledFuture);

    return AlertDialog(
      backgroundColor: _dialogBg,
      title: Row(
        children: [
          const Icon(Icons.system_update_rounded, color: _primaryBlue),
          const SizedBox(width: 10),
          Expanded(
            child: Text(
              widget.title,
              style: const TextStyle(
                color: Colors.white,
                fontSize: 18,
                fontWeight: FontWeight.bold,
              ),
            ),
          ),
        ],
      ),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            banner,
            if (_isChecking) ...[
              Container(
                margin: const EdgeInsets.only(bottom: 12),
                padding: const EdgeInsets.all(14),
                decoration: BoxDecoration(
                  color: _cardBg,
                  borderRadius: BorderRadius.circular(12),
                  border: Border.all(color: _dividerBorder),
                ),
                child: Row(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    const SizedBox(
                      width: 18,
                      height: 18,
                      child: CircularProgressIndicator(
                        strokeWidth: 2,
                        color: _accentSky,
                      ),
                    ),
                    const SizedBox(width: 12),
                    Flexible(
                      child: Text(
                        flatpak != null
                            ? 'Checking GitHub Releases...'
                            : 'Checking GitHub Releases & local server...',
                        style: const TextStyle(
                          color: Colors.white,
                          fontSize: 13,
                          fontWeight: FontWeight.w500,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ],
            if (_errorMessage != null) ...[
              Container(
                margin: const EdgeInsets.only(bottom: 12),
                padding: const EdgeInsets.all(12),
                decoration: BoxDecoration(
                  color: Colors.red.withValues(alpha: 0.15),
                  borderRadius: BorderRadius.circular(8),
                  border: Border.all(color: Colors.red[400]!),
                ),
                child: SelectableText(
                  flatpak != null
                      ? 'Could not check GitHub Releases: $_errorMessage'
                      : _errorMessage!,
                  style: const TextStyle(color: _errorText, fontSize: 12),
                ),
              ),
            ],
            if (!_isChecking && flatpak != null) ...[
              _buildFlatpakSection(flatpak),
            ] else if (!_isChecking && _result != null) ...[
              for (var i = 0; i < _result!.packages.length; i++)
                _buildPackageCard(_result!.packages[i], i),
            ],
          ],
        ),
      ),
      actions: [
        TextButton(
          style: _closeButtonStyle,
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('Close'),
        ),
        ElevatedButton.icon(
          key: const Key('updater_check_button'),
          focusNode: _checkButtonFocusNode,
          autofocus: true,
          icon: const Icon(Icons.refresh_rounded, size: 18),
          label: Text(
            flatpak != null && _errorMessage != null
                ? 'Check Again'
                : 'Check for Updates',
          ),
          style: _primaryButtonStyle,
          onPressed: (_isChecking || _anyInstalling) ? null : _performCheck,
        ),
      ],
    );
  }
}

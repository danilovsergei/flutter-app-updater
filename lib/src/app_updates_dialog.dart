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
  // #0B6DD6 gives 5.03:1 contrast against #FFFFFF (passes WCAG 2.1 AA).
  static const Color _primaryBlue = Color(0xFF0B6DD6);
  static const Color _accentSky = Color(0xFF38BDF8);
  static const Color _accentSkyLight = Color(0xFF4FC3F7);
  static const Color _successGreen = Color(0xFF4ADE80);
  static const Color _successBorder = Color(0xFF22C55E);
  static const Color _warningAmber = Color(0xFFFBBF24);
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
          ? Colors.white.withValues(alpha: 0.65)
          : Colors.white,
    ),
    overlayColor: WidgetStateProperty.resolveWith<Color?>((states) {
      if (states.contains(WidgetState.pressed)) {
        return Colors.white.withValues(alpha: 0.16);
      }
      if (states.contains(WidgetState.hovered)) {
        return Colors.white.withValues(alpha: 0.08);
      }
      return null;
    }),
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
          ? _accentSkyLight.withValues(alpha: 0.5)
          : _accentSkyLight,
    ),
    overlayColor: WidgetStateProperty.resolveWith<Color?>((states) {
      if (states.contains(WidgetState.pressed)) {
        return _accentSky.withValues(alpha: 0.18);
      }
      if (states.contains(WidgetState.hovered)) {
        return _accentSky.withValues(alpha: 0.1);
      }
      return null;
    }),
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
    overlayColor: WidgetStateProperty.resolveWith<Color?>((states) {
      if (states.contains(WidgetState.pressed)) {
        return Colors.white.withValues(alpha: 0.14);
      }
      if (states.contains(WidgetState.hovered)) {
        return Colors.white.withValues(alpha: 0.08);
      }
      return null;
    }),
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

  bool get _anyInstalling => _installingById.values.any((v) => v);

  bool get _hasActionablePrimaryUpdate {
    final primary = _result?.primaryPackage;
    return widget.flatpakConfig == null &&
        _errorMessage == null &&
        primary != null &&
        primary.hasUpdate &&
        primary.downloadUrl != null &&
        !(_installingById[primary.spec.id] ?? false);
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

  void _restoreActionFocus() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      if (_hasActionablePrimaryUpdate) {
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
    if (_anyInstalling) return;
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
      _restoreActionFocus();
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
        final label = snapshot.connectionState == ConnectionState.waiting
            ? 'Checking installed version...'
            : (snapshot.data?.displayString ?? 'Unknown');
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

  Widget _buildPartialFailureNotice(UpdateCheckResult result) {
    final parts = <String>[];
    if (result.githubError != null && result.githubError!.isNotEmpty) {
      parts.add('GitHub unreachable (${_formatError(result.githubError!)})');
    }
    if (result.proxyError != null && result.proxyError!.isNotEmpty) {
      parts.add(
        'Local server unreachable (${_formatError(result.proxyError!)})',
      );
    }
    if (parts.isEmpty) return const SizedBox.shrink();

    return Container(
      margin: const EdgeInsets.only(bottom: 12),
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
      decoration: BoxDecoration(
        color: _warningAmber.withValues(alpha: 0.12),
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: _warningAmber.withValues(alpha: 0.45)),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Icon(
            Icons.warning_amber_rounded,
            size: 16,
            color: _warningAmber,
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              parts.join(' • '),
              style: const TextStyle(color: _warningAmber, fontSize: 11),
            ),
          ),
        ],
      ),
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
            padding: const EdgeInsets.all(16),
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
                Wrap(
                  spacing: 8,
                  runSpacing: 6,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    Icon(
                      hasUpdate
                          ? Icons.new_releases_rounded
                          : Icons.check_circle_rounded,
                      color: hasUpdate ? _accentSky : _successGreen,
                      size: 20,
                    ),
                    const Text(
                      'GitHub Release Status',
                      style: TextStyle(
                        fontWeight: FontWeight.bold,
                        color: Colors.white,
                        fontSize: 15,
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
              Container(
                padding: const EdgeInsets.all(10),
                decoration: BoxDecoration(
                  color: _progressBg,
                  borderRadius: BorderRadius.circular(8),
                  border: Border.all(color: _dividerBorder),
                ),
                child: SelectableText(
                  command,
                  key: const Key('flatpak_install_command'),
                  style: const TextStyle(
                    color: Color(0xFFE2E8F0),
                    fontSize: 11,
                    fontFamily: 'monospace',
                  ),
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
    final isUnavailable =
        !hasUpdate &&
        pkg.downloadUrl == null &&
        pkg.latestVersionDisplay == 'Unknown';
    final isInstalling = _installingById[pkg.spec.id] ?? false;
    final progress = _progressById[pkg.spec.id] ?? 0.0;
    final statusText = _statusById[pkg.spec.id] ?? '';

    final Color borderColor;
    final Color badgeColor;
    final String badgeLabel;
    final IconData statusIcon;

    if (isUnavailable) {
      borderColor = _dividerBorder;
      badgeColor = _mutedText;
      badgeLabel = 'Unavailable';
      statusIcon = Icons.help_outline_rounded;
    } else if (!isInstalled) {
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
          Wrap(
            spacing: 8,
            runSpacing: 6,
            alignment: WrapAlignment.spaceBetween,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(statusIcon, color: badgeColor, size: 20),
                  const SizedBox(width: 8),
                  Flexible(
                    child: Text(
                      pkg.spec.title,
                      style: const TextStyle(
                        fontWeight: FontWeight.bold,
                        color: Colors.white,
                        fontSize: 15,
                      ),
                    ),
                  ),
                ],
              ),
              _buildStatusBadge(label: badgeLabel, color: badgeColor),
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
          if (isUnavailable) ...[
            const SizedBox(height: 4),
            const Text(
              'No update metadata available from reachable sources.',
              style: TextStyle(color: _mutedText, fontSize: 12),
            ),
          ] else if (pkg.latestVersionDisplay.isNotEmpty) ...[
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
          if (!isInstalled && !isUnavailable && pkg.downloadUrl == null) ...[
            const SizedBox(height: 4),
            const Text(
              'No downloadable package found in this release.',
              style: TextStyle(color: _mutedText, fontSize: 11),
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
                  focusNode: pkg.spec.isPrimary
                      ? _primaryUpdateFocusNode
                      : null,
                  icon: const Icon(Icons.open_in_browser_rounded, size: 18),
                  label: Text('$actionLabel on GitHub'),
                  style: _secondaryOutlinedStyle,
                  onPressed: _anyInstalling
                      ? null
                      : () {
                          unawaited(
                            widget.updaterService.platformBridge
                                .launchExternalUrl(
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
                  onPressed: _anyInstalling
                      ? null
                      : () => unawaited(_installPackage(pkg)),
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
                  onPressed: _anyInstalling
                      ? null
                      : () => unawaited(_installPackage(pkg)),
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
    final showBanner = flatpak != null || _result == null;
    final banner = showBanner
        ? (widget.versionBannerBuilder?.call(_primaryInstalledFuture) ??
              _buildDefaultBanner(_primaryInstalledFuture))
        : const SizedBox.shrink();
    final checkButtonStyle = _hasActionablePrimaryUpdate
        ? _secondaryOutlinedStyle
        : _primaryButtonStyle;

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
      content: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 540),
        child: SingleChildScrollView(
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
              if (!_isChecking && _result != null && flatpak == null)
                _buildPartialFailureNotice(_result!),
              if (!_isChecking && flatpak != null) ...[
                _buildFlatpakSection(flatpak),
              ] else if (!_isChecking && _result != null) ...[
                for (var i = 0; i < _result!.packages.length; i++)
                  _buildPackageCard(_result!.packages[i], i),
              ],
            ],
          ),
        ),
      ),
      actions: [
        TextButton(
          style: _closeButtonStyle,
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('Close'),
        ),
        if (_hasActionablePrimaryUpdate)
          OutlinedButton.icon(
            key: const Key('updater_check_button'),
            focusNode: _checkButtonFocusNode,
            icon: const Icon(Icons.refresh_rounded, size: 18),
            label: const Text('Check for Updates'),
            style: checkButtonStyle,
            onPressed: (_isChecking || _anyInstalling) ? null : _performCheck,
          )
        else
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
            style: checkButtonStyle,
            onPressed: (_isChecking || _anyInstalling) ? null : _performCheck,
          ),
      ],
    );
  }
}

import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/foundation.dart' show defaultTargetPlatform, TargetPlatform;
import 'package:material_symbols_icons/symbols.dart';

import '../models/settings.dart';
import '../services/my_ip.dart';
import '../services/xray_config.dart';
import '../services/vpn_channel.dart';
import '../state/app_state.dart';
import 'format.dart';
import 'theme.dart';
import 'flag_text.dart';

/// First-use SSH trust prompt. The card drops in from above and is centered over the app.
Future<bool> showSshHostKeyDialog(BuildContext context, String fingerprint) async {
  final accepted = await showGeneralDialog<bool>(
    context: context,
    barrierDismissible: false,
    barrierLabel: 'SSH host key verification',
    barrierColor: Colors.black54,
    transitionDuration: const Duration(milliseconds: 460),
    pageBuilder: (dialogContext, animation, secondaryAnimation) {
      final size = MediaQuery.sizeOf(dialogContext);
      final width = size.width * 0.8;
      return Align(
        alignment: Alignment.topCenter,
        child: Padding(
          padding: const EdgeInsets.only(top: 28),
          child: SizedBox(
            width: width,
            child: Dialog(
              alignment: Alignment.topCenter,
              constraints: BoxConstraints.tightFor(width: width),
              insetPadding: EdgeInsets.zero,
              child: Padding(
              padding: const EdgeInsets.fromLTRB(24, 22, 24, 18),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text('Verify SSH Server Host Key', style: Theme.of(dialogContext).textTheme.titleLarge?.copyWith(fontWeight: FontWeight.w700)),
                  const SizedBox(height: 10),
                  Text('This is the first connection to this SSH server. Verify its fingerprint with your hosting provider before trusting it.', style: Theme.of(dialogContext).textTheme.bodyMedium),
                  const SizedBox(height: 18),
                  Text('SHA256 Fingerprint', style: Theme.of(dialogContext).textTheme.labelLarge),
                  const SizedBox(height: 7),
                  Container(
                    width: double.infinity,
                    padding: const EdgeInsets.all(12),
                    decoration: BoxDecoration(
                      color: Theme.of(dialogContext).colorScheme.surfaceContainerHighest,
                      borderRadius: BorderRadius.circular(10),
                    ),
                    child: SelectableText(fingerprint, style: const TextStyle(fontFamily: 'Consolas')),
                  ),
                  const SizedBox(height: 22),
                  Row(
                    mainAxisAlignment: MainAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      FilledButton(
                        style: FilledButton.styleFrom(backgroundColor: const Color(0xFF16A36A), foregroundColor: Colors.white, visualDensity: VisualDensity.compact, padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 9)),
                        onPressed: () => Navigator.of(dialogContext).pop(true),
                        child: const Text('Accept & Save'),
                      ),
                      const SizedBox(width: 8),
                      TextButton(
                        style: TextButton.styleFrom(backgroundColor: Colors.red.shade700, foregroundColor: Colors.white, visualDensity: VisualDensity.compact, padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 9)),
                        onPressed: () => Navigator.of(dialogContext).pop(false),
                        child: const Text('Cancel'),
                      ),
                    ],
                  ),
                ],
              ),
            ),
          ),
          ),
        ),
      );
    },
    transitionBuilder: (context, animation, secondaryAnimation, child) {
      final curved = CurvedAnimation(parent: animation, curve: Curves.easeOutCubic);
      return FadeTransition(
        opacity: curved,
        child: SlideTransition(
          position: Tween<Offset>(begin: const Offset(0, -0.9), end: Offset.zero).animate(curved),
          child: child,
        ),
      );
    },
  );
  return accepted == true;
}

/// Connected colour; stays green whatever theme colour is picked.
const _green = Color(0xFF39FF75);
const _red = Color(0xFFFF4D5A);
const _connecting = Color(0xFF8293A8);
const _tabular = TextStyle(fontFeatures: [FontFeature.tabularFigures()]);
const _button = 116.0;


/// Home status card: state, power button, duration, ping and exit IPs (the connection's
/// settings are on the ConnectionCard above it).
class StatusCard extends StatefulWidget {
  const StatusCard({super.key});

  @override
  State<StatusCard> createState() => _StatusCardState();
}

class _StatusCardState extends State<StatusCard> {
  /// Ticks the connection duration.
  Timer? _ticker;

  @override
  void initState() {
    super.initState();
    _ticker = Timer.periodic(const Duration(seconds: 1), (_) {
      if (mounted && AppScope.read(context).isConnected) setState(() {});
    });
  }

  @override
  void dispose() {
    _ticker?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final state = AppScope.of(context);
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final compact = defaultTargetPlatform == TargetPlatform.windows;
    final buttonSize = compact ? 104.0 : 116.0;
    final (title, subtitle) = switch (state.status) {
      VpnStatus.connected => ('CONNECTED', 'Tap to disconnect'),
      VpnStatus.connecting => ('CONNECTING', 'Establishing secure connection…'),
      VpnStatus.disconnecting => ('DISCONNECTING', 'Stopping connection…'),
      VpnStatus.disconnected => ('DISCONNECTED', 'Tap to connect'),
    };
    final titleColor = state.isConnected
        ? _green
        : state.status == VpnStatus.disconnected
            ? scheme.onSurface
            : scheme.primary;

    return Card(
      margin: const EdgeInsets.symmetric(horizontal: 12),
      color: Colors.transparent,
      surfaceTintColor: Colors.transparent,
      elevation: 0,
      shape: roundedShape(kHeroRadius, side: BorderSide.none),
      child: Padding(
        padding: EdgeInsets.symmetric(
          horizontal: compact ? 16 : 24,
          vertical: compact ? 16 : 24,
        ),
        child: Column(
          children: [
            const SizedBox(height: 4),
            TapRegion(
              groupId: kConnectionMenuTapRegionGroup,
              child: _PowerButton(size: buttonSize),
            ),
            const SizedBox(height: 4),
            Text(
              title,
              textAlign: TextAlign.center,
              style: theme.textTheme.headlineSmall?.copyWith(
                fontWeight: FontWeight.w800,
                letterSpacing: 0.5,
                color: titleColor,
              ),
            ),
            const SizedBox(height: 4),
            Text(
              subtitle,
              textAlign: TextAlign.center,
              style: theme.textTheme.bodyMedium?.copyWith(
                color: scheme.onSurfaceVariant,
              ),
            ),
            const SizedBox(height: 26),
            ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 560),
              child: TapRegion(
                groupId: kConnectionMenuTapRegionGroup,
                child: SegmentedButton<AppMode>(
                segments: [
                  ButtonSegment<AppMode>(
                    value: AppMode.proxy,
                    label: const Text('Proxy'),
                    icon: const Icon(Symbols.swap_horiz_rounded),
                  ),
                  if (defaultTargetPlatform == TargetPlatform.windows)
                    const ButtonSegment<AppMode>(
                      value: AppMode.systemProxy,
                      label: Text('System Proxy'),
                      icon: Icon(Symbols.desktop_windows_rounded),
                    )
                  else
                    const ButtonSegment<AppMode>(
                      value: AppMode.vpn,
                      label: Text('VPN mode'),
                      icon: Icon(Symbols.shield_rounded),
                    ),
                  if (defaultTargetPlatform == TargetPlatform.windows)
                    const ButtonSegment<AppMode>(
                      value: AppMode.vpn,
                      label: Text('TUN'),
                      icon: Icon(Symbols.language_rounded),
                    ),
                ],
                selected: {state.device.appMode},
                onSelectionChanged: state.isBusy
                    ? null
                    : (selection) => state.setAppMode(selection.first),
                showSelectedIcon: false,
                style: ButtonStyle(
                  visualDensity: VisualDensity.compact,
                  padding: WidgetStateProperty.all(
                    const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
                  ),
                  shape: WidgetStateProperty.all(
                    const StadiumBorder(),
                  ),
                ),
                ),
              ),
            ),
            const SizedBox(height: 18),
            _Metrics(),
          ],
        ),
      ),
    );
  }
}

/// Connection metrics with compact download/upload cards aligned to My IP and Duration.
class _Metrics extends StatelessWidget {
  @override
  Widget build(BuildContext context) {
    final state = AppScope.of(context);
    final since = state.connectedAt;
    final ips = state.myIps;
    Widget ip(IpInfo? info, {bool cloudflare = false}) {
      if (!state.isConnected) {
        return const Text('—', textAlign: TextAlign.center);
      }
      if (ips == null) {
        return Text(state.loadingIps ? '…' : '—', textAlign: TextAlign.center);
      }
      if (info == null && !cloudflare) {
        return const Text('Unavailable', textAlign: TextAlign.center);
      }

      final ipText = info?.ip ?? '—';
      final flag = info?.country;
      final ipTextPainter = TextPainter(
        text: TextSpan(text: ipText, style: DefaultTextStyle.of(context).style),
        textDirection: Directionality.of(context),
        maxLines: 1,
      )..layout();
      final ipTextWidth = ipTextPainter.width;
      final flagLift = (ipTextPainter.height -
              ipTextPainter.computeDistanceToActualBaseline(TextBaseline.alphabetic))
          .clamp(0.0, 24.0)
          .toDouble();
      ipTextPainter.dispose();
      const yellow = Color(0xFFFFD54F);
      return SizedBox(
        height: 24,
        width: double.infinity,
        child: LayoutBuilder(
          builder: (context, constraints) {
            return Stack(
              alignment: Alignment.center,
              children: [
                // Center only the IP text; the flag is positioned independently.
                Positioned.fill(
                  child: Text(
                    ipText,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    textAlign: TextAlign.center,
                  ),
                ),
                if (flag != null)
                  Positioned(
                    left: constraints.maxWidth / 2 + ipTextWidth / 2 + 16,
                    child: Transform.translate(
                      offset: Offset(0, -flagLift),
                      child: _WavingCountryFlag(countryCode: flag, height: 14, width: 21),
                    ),
                  ),
            if (cloudflare)
              Positioned(
                left: 0,
                child: Text(
                  'CF',
                  style: Theme.of(context).textTheme.labelSmall?.copyWith(
                    color: yellow,
                    fontWeight: FontWeight.w700,
                  ),
                ),
              ),
              ],
            );
          },
        ),
      );
    }

    final refreshIps = state.isConnected ? state.refreshMyIps : null;
    final twoIps = state.mode.needsWorker &&
        state.mode != ConnectionMode.worker &&
        state.exitNode == ExitNode.worker;
    final myIpValue = twoIps
        ? Column(mainAxisSize: MainAxisSize.min, children: [
            ip(ips?.other),
            if (state.isConnected) ...[
              const SizedBox(height: 2),
              ip(ips?.cloudflare, cloudflare: true),
            ],
          ])
        : ip(ips?.other);
    return Column(
      children: [
        Row(textDirection: TextDirection.ltr, children: [
          Expanded(child: _Metric(icon: Symbols.location_on_rounded, iconColor: const Color(0xFFFFA34D), label: 'Public IP', value: myIpValue, onTap: refreshIps)),
          const SizedBox(width: 8),
          Expanded(child: _Metric(icon: Symbols.speed_rounded, iconColor: _green, label: 'Ping', value: const _PingButton(), valueWeight: FontWeight.normal)),
          const SizedBox(width: 8),
          Expanded(child: _Metric(icon: Symbols.timer_rounded, iconColor: _red, label: 'Duration',
            value: Text(state.isConnected && since != null
              ? formatDuration(DateTime.now().difference(since)) : '—', textAlign: TextAlign.center))),
        ]),
        const SizedBox(height: 8),
        Row(textDirection: TextDirection.ltr, children: [
          Expanded(child: _SpeedMetric(icon: Symbols.download_rounded, value: state.downSpeed, color: const Color(0xFF20D6A0))),
          const SizedBox(width: 8),
          Expanded(child: _ConnectionTypeMetric()),
          const SizedBox(width: 8),
          Expanded(child: _SpeedMetric(icon: Symbols.upload_rounded, value: state.upSpeed, color: const Color(0xFFFF4D5A))),
        ]),
      ],
    );
  }
}


/// Subtle waving effect used only for the country flag in the home Public IP metric.
class _WavingCountryFlag extends StatefulWidget {
  final String countryCode;
  final double height;
  final double width;

  const _WavingCountryFlag({
    required this.countryCode,
    required this.height,
    required this.width,
  });

  @override
  State<_WavingCountryFlag> createState() => _WavingCountryFlagState();
}

class _WavingCountryFlagState extends State<_WavingCountryFlag>
    with SingleTickerProviderStateMixin {
  late final AnimationController _wave = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 1800),
  )..repeat();

  @override
  void dispose() {
    _wave.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => AnimatedBuilder(
    animation: _wave,
    builder: (context, child) {
      final phase = _wave.value * 2 * math.pi;
      final transform = Matrix4.identity()
        ..setEntry(3, 2, 0.001)
        ..rotateY(math.sin(phase) * 0.13)
        ..rotateZ(math.sin(phase + 0.7) * 0.025);
      return Transform(
        alignment: Alignment.centerLeft,
        transform: transform,
        child: ClipRRect(
          borderRadius: BorderRadius.circular(1.5),
          child: CountryFlagImage(
            countryCode: widget.countryCode,
            height: widget.height,
            width: widget.width,
          ),
        ),
      );
    },
  );
}

// Places the icon at the midpoint between the card's left edge and the
// beginning of the reserved widest-number area.
double _centeredIconLeft({
  required double cardLeft,
  required double numberStart,
  required double iconWidth,
}) => (cardLeft + numberStart) / 2 - iconWidth / 2;

class _SpeedMetric extends StatelessWidget {
  final IconData icon;
  final int value;
  final Color color;
  const _SpeedMetric({required this.icon, required this.value, required this.color});

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final kbps = value / 1024.0;
    final isMegabytes = kbps >= 1024.0;
    final displayedSpeed = isMegabytes ? kbps / 1024.0 : kbps;
    final roundedSpeed = (displayedSpeed * 10).round() / 10.0;
    final speedText = (value > 0 && roundedSpeed == 0 ? 0.1 : roundedSpeed).toStringAsFixed(1);
    final speedUnit = isMegabytes ? 'MB/s' : 'KB/s';
    final valueStyle = theme.textTheme.titleSmall?.copyWith(
      color: color,
      fontSize: 13,
      fontWeight: FontWeight.w400,
      fontFeatures: const [FontFeature.tabularFigures()],
    );

    const iconSize = 16.0;
    const cardHorizontalPadding = 8.0;
    const unitGap = 4.0;
    const unitWidth = 34.0;

    // Reserve exactly the width needed by the longest displayed value (555/55).
    // The value itself is centered in this area; the unit never affects its center.
    final numberPainter = TextPainter(
      text: TextSpan(text: '555/55', style: valueStyle),
      textDirection: TextDirection.ltr,
      maxLines: 1,
    )..layout();
    final numberWidth = numberPainter.width;

    return Container(
      height: 58,
      padding: const EdgeInsets.symmetric(horizontal: cardHorizontalPadding),
      decoration: BoxDecoration(
        color: theme.colorScheme.surfaceContainerHighest.withValues(alpha: 0.48),
        borderRadius: BorderRadius.circular(14),
        border: Border.all(
          color: theme.colorScheme.outlineVariant.withValues(alpha: 0.48),
          width: 0.7,
        ),
      ),
      alignment: Alignment.center,
      child: LayoutBuilder(
        builder: (context, constraints) {
          final centerX = constraints.maxWidth / 2;
          return SizedBox.expand(
            child: Stack(
              textDirection: TextDirection.ltr,
              children: [
                // The numeric value is centered on the center of the whole card.
                Positioned(
                  left: centerX - numberWidth / 2,
                  top: 0,
                  bottom: 0,
                  width: numberWidth,
                  child: Center(
                    child: Text(
                      speedText,
                      textDirection: TextDirection.ltr,
                      maxLines: 1,
                      softWrap: false,
                      overflow: TextOverflow.ellipsis,
                      textAlign: TextAlign.center,
                      style: valueStyle,
                    ),
                  ),
                ),
                // Fixed unit position: one constant gap after the widest number.
                Positioned(
                  left: centerX + numberWidth / 2 + unitGap,
                  top: 0,
                  bottom: 0,
                  width: unitWidth,
                  child: Align(
                    alignment: Alignment.centerLeft,
                    child: Text(
                      speedUnit,
                      maxLines: 1,
                      softWrap: false,
                      style: valueStyle,
                    ),
                  ),
                ),
                // Fixed icon position, measured from the widest number's left edge.
                Positioned(
                  left: _centeredIconLeft(
                    cardLeft: -cardHorizontalPadding,
                    numberStart: centerX - numberWidth / 2,
                    iconWidth: iconSize,
                  ),
                  top: 0,
                  bottom: 0,
                  width: iconSize,
                  child: Center(child: Icon(icon, size: iconSize, color: color)),
                ),
              ],
            ),
          );
        },
      ),
    );
  }
}

class _ConnectionTypeMetric extends StatelessWidget {
  @override
  Widget build(BuildContext context) {
    final state = AppScope.of(context);
    final theme = Theme.of(context);
    final connected = state.isConnected;
    final (type, badge) = switch (state.mode) {
      ConnectionMode.worker => ('Worker', 'VLESS'),
      ConnectionMode.warp => ('WARP', state.core.label),
      ConnectionMode.masque => ('MASQUE', state.core.label),
      ConnectionMode.ssh => ('SSH', 'TCP'),
      ConnectionMode.psiphon => ('Psiphon', 'SSH'),
      ConnectionMode.tor => ('Tor', 'Onion'),
      ConnectionMode.serverless => ('Serverless', 'Direct'),
      ConnectionMode.aether => ('Aether', 'Aether'),
      ConnectionMode.firefox => ('Firefox VPN', 'Mozilla'),
    };
    final muted = theme.colorScheme.onSurfaceVariant;
    final routeBadges = <String>[
      if (state.exitNode == ExitNode.chain) 'Chain',
      if (state.mode != ConnectionMode.tor && state.exitNode == ExitNode.tor) 'Tor',
      if (state.mode != ConnectionMode.psiphon && state.exitNode == ExitNode.psiphon) 'Psiphon',
    ];

    Widget badgeChip(String label, Color color) => Container(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 3),
      decoration: BoxDecoration(
        color: connected ? color : muted.withValues(alpha: 0.22),
        borderRadius: BorderRadius.circular(5),
      ),
      child: Text(label, maxLines: 1,
        style: const TextStyle(color: Colors.white,
          fontSize: 10, height: 1.05, fontWeight: FontWeight.w700)),
    );

    return Container(
      height: 58,
      padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 5),
      decoration: BoxDecoration(
        color: theme.colorScheme.surfaceContainerHighest.withValues(alpha: 0.48),
        borderRadius: BorderRadius.circular(14),
        border: Border.all(
          color: theme.colorScheme.outlineVariant.withValues(alpha: 0.48),
          width: 0.7,
        ),
      ),
      alignment: Alignment.center,
      child: FittedBox(
        fit: BoxFit.scaleDown,
        child: Row(
          mainAxisSize: MainAxisSize.min,
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Text(type, maxLines: 1, overflow: TextOverflow.ellipsis,
              style: theme.textTheme.titleSmall?.copyWith(
                color: connected ? theme.colorScheme.onSurface : muted,
                fontWeight: FontWeight.w700, fontSize: 14.5)),
            const SizedBox(width: 6),
            badgeChip(badge, const Color(0xFF2563EB)),
            for (final route in routeBadges) ...[
              const SizedBox(width: 4),
              badgeChip(route, const Color(0xFFDC3545)),
            ],
          ],
        ),
      ),
    );
  }
}

class _Metric extends StatelessWidget {
  final IconData icon;
  final String label;
  final Widget value;
  final Color? iconColor;

  /// Tap action to refresh the displayed exit IP.
  final VoidCallback? onTap;
  final FontWeight valueWeight;

  const _Metric({
    required this.icon,
    required this.label,
    required this.value,
    this.iconColor,
    this.onTap,
    this.valueWeight = FontWeight.w400,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final content = Container(
      padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 9),
      decoration: BoxDecoration(
        color: theme.colorScheme.surfaceContainerHighest.withValues(alpha: 0.48),
        borderRadius: BorderRadius.circular(14),
        border: Border.all(
          color: theme.colorScheme.outlineVariant.withValues(alpha: 0.48),
          width: 0.7,
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.center,
        children: [
          Row(
            mainAxisAlignment: MainAxisAlignment.center,
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(
                icon,
                size: 17,
                color: iconColor ?? theme.colorScheme.onSurfaceVariant,
                weight: 500,
              ),
              const SizedBox(width: 4),
              Flexible(
                child: Text(
                  label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  textAlign: TextAlign.center,
                  style: theme.textTheme.labelMedium?.copyWith(
                    color: theme.colorScheme.onSurfaceVariant,
                    fontWeight: FontWeight.normal,
                    fontSize: 14.5,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 3),
          DefaultTextStyle.merge(
            style: theme.textTheme.titleMedium
                ?.copyWith(fontWeight: valueWeight, fontSize: 13)
                .merge(_tabular),
            child: SizedBox(
              height: 38,
              child: Align(
                alignment: Alignment.center,
                child: Center(child: value),
              ),
            ),
          ),
        ],
      ),
    );
    if (onTap == null) return content;
    return TapRegion(
      groupId: kConnectionMenuTapRegionGroup,
      child: Tooltip(
      message: 'Refresh IP address',
      child: InkWell(
        mouseCursor: WidgetStateMouseCursor.clickable,
        borderRadius: BorderRadius.circular(14),
        onTap: onTap,
        child: content,
      ),
      ),
    );
  }
}

/// Tests the tunnel ping and shows an image warning when no ping is available.
class _PingButton extends StatelessWidget {
  const _PingButton();

  @override
  Widget build(BuildContext context) {
    final state = AppScope.of(context);
    final theme = Theme.of(context);
    final ping = state.pingMs;
    if (!state.isConnected) return const Text('—');
    final noPing = ping == null || ping < 0;
    const color = _green;
    final pingColor = noPing
        ? theme.colorScheme.error
        : ping < 500
            ? _green
            : ping <= 1500
                ? const Color(0xFFFFA726)
                : _red;

    final content = Padding(
      padding: const EdgeInsets.symmetric(vertical: 2),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        textDirection: TextDirection.ltr,
        children: [
          if (state.pinging) ...[
            SizedBox(
              width: 22,
              height: 22,
              child: CircularProgressIndicator(
                strokeWidth: 2.5,
                color: color,
              ),
            ),
            const SizedBox(width: 6),
            const Text(
              'Testing',
              textDirection: TextDirection.ltr,
              style: TextStyle(color: color),
            ),
          ] else ...[
            if (noPing) ...[
              Image.asset(
                'images/icon/Warning.png',
                width: 18,
                height: 18,
                fit: BoxFit.contain,
              ),
              const SizedBox(width: 5),
            ],
            Text(
              noPing ? 'Timeout' : '$ping ms',
              textDirection: TextDirection.ltr,
              style: TextStyle(
                color: pingColor,
                fontSize: 14,
              ),
            ),
          ],
        ],
      ),
    );

    return TapRegion(
      groupId: kConnectionMenuTapRegionGroup,
      child: Tooltip(
      message: 'Test ping',
      child: InkWell(
        mouseCursor: WidgetStateMouseCursor.clickable,
        borderRadius: BorderRadius.circular(16),
        onTap: state.pinging ? null : state.testPing,
        child: content,
      ),
      ),
    );
  }
}

/// Big round power button. The icon points down while disconnected and flips up when
/// connecting/connected; it glows when connected and shows a spinning ring while busy.
class _PowerButton extends StatefulWidget {
  final double size;
  const _PowerButton({this.size = _button});

  @override
  State<_PowerButton> createState() => _PowerButtonState();
}

class _PowerButtonState extends State<_PowerButton> {
  bool _pressed = false;

  /// Icon rotation in turns. It only ever grows by half a turn, so the icon always
  /// spins clockwise: down → up on connect, up → down on disconnect.
  double? _turns;
  bool? _up;

  @override
  Widget build(BuildContext context) {
    final state = AppScope.of(context);
    final busy = state.isBusy;
    final fill = switch (state.status) {
      VpnStatus.connected => _green,
      VpnStatus.disconnected => _red,
      _ => _connecting,
    };
    final up =
        state.status == VpnStatus.connected ||
        state.status == VpnStatus.connecting;
    if (_up == null) {
      _turns = up ? 0 : 0.5;
    } else if (_up != up) {
      _turns = _turns! + 0.5;
    }
    _up = up;
    const duration = Duration(milliseconds: 500);

    return Semantics(
      button: true,
      label: state.status == VpnStatus.disconnected ? 'Connect' : 'Disconnect',
      child: Stack(
        clipBehavior: Clip.none,
        alignment: Alignment.center,
        children: [
          _PowerGlow(
            size: widget.size,
            color: fill,
          ),
          if (state.isConnected) _PowerPulse(size: widget.size),
          if (busy)
            Positioned.fill(
              child: CircularProgressIndicator(
                strokeWidth: 3,
                strokeCap: StrokeCap.round,
                color: fill,
              ),
            ),
          AnimatedScale(
            scale: _pressed ? 0.92 : 1,
            duration: const Duration(milliseconds: 150),
            curve: Curves.easeOut,
            child: AnimatedContainer(
              duration: duration,
              curve: Curves.easeOutCubic,
              width: widget.size,
              height: widget.size,
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                // A slightly lighter top-left gives the button some depth.
                gradient: LinearGradient(
                  begin: Alignment.topLeft,
                  end: Alignment.bottomRight,
                  colors: [Color.lerp(fill, Colors.white, 0.18)!, fill],
                ),
                boxShadow: [
                  // Coloured glow, stronger when connected.
                  BoxShadow(
                    color: fill.withValues(
                      alpha: state.isConnected ? 0.55 : 0.35,
                    ),
                    blurRadius: state.isConnected ? 96 : 72,
                    spreadRadius: 3,
                    offset: const Offset(0, 10),
                  ),
                  // Tight contact shadow under the button.
                  BoxShadow(
                    color: Colors.black.withValues(alpha: 0.25),
                    blurRadius: 8,
                    offset: const Offset(0, 4),
                  ),
                ],
              ),
              child: Material(
                type: MaterialType.transparency,
                shape: const CircleBorder(),
                clipBehavior: Clip.antiAlias,
                child: InkWell(
                  mouseCursor: WidgetStateMouseCursor.clickable,
                  // Always tappable: while connecting (Psiphon may search for a long time) it cancels.
                  onTap: () {
                    if (state.status == VpnStatus.disconnected &&
                        state.mode == ConnectionMode.worker &&
                        state.variant == ConnectionVariant.browserDialer &&
                        state.tunMode) {
                      ScaffoldMessenger.of(context)
                        ..hideCurrentSnackBar()
                        ..showSnackBar(
                          const SnackBar(
                            content: Text(
                              'Browser Dialer is not supported in TUN mode. Switch to Proxy or System Proxy.',
                            ),
                          ),
                        );
                      return;
                    }
                    state.toggle(
                      onSshHostKey: (fingerprint) =>
                          showSshHostKeyDialog(context, fingerprint),
                    );
                  },
                  onHighlightChanged: (v) => setState(() => _pressed = v),
                  child: Center(
                    child: AnimatedRotation(
                      turns: _turns!,
                      duration: const Duration(milliseconds: 700),
                      curve: Curves.easeOutBack,
                      child: busy
                          ? _SpinningArtwork(
                              asset: 'images/icon/Connecting.png',
                              size: widget.size,
                            )
                          : Image.asset(
                              state.status == VpnStatus.connected
                                  ? 'images/icon/Connected.png'
                                  : 'images/icon/Disconnected.png',
                              width: widget.size,
                              height: widget.size,
                              fit: BoxFit.contain,
                              frameBuilder: (context, child, frame, wasSynchronouslyLoaded) {
                                if (wasSynchronouslyLoaded || frame != null) return child;
                                return Icon(
                                  Icons.power_settings_new_rounded,
                                  size: widget.size * 0.42,
                                  color: Colors.white,
                                );
                              },
                              errorBuilder: (_, _, _) => Icon(
                                Icons.power_settings_new_rounded,
                                size: widget.size * 0.42,
                                color: Colors.white,
                              ),
                            ),
                    ),
                  ),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}


/// Soft, colour-matched glow kept visible for every button state.
class _PowerGlow extends StatelessWidget {
  final double size;
  final Color color;

  const _PowerGlow({required this.size, required this.color});

  @override
  Widget build(BuildContext context) => SizedBox(
    width: size + 60,
    height: size + 60,
    child: DecoratedBox(
      decoration: BoxDecoration(
        shape: BoxShape.circle,
        boxShadow: [
          BoxShadow(
            color: color.withValues(alpha: 0.30),
            blurRadius: 84,
            spreadRadius: 6,
          ),
          BoxShadow(
            color: color.withValues(alpha: 0.15),
            blurRadius: 36,
            spreadRadius: 3,
          ),
        ],
      ),
    ),
  );
}

/// A restrained green pulse that expands a little, then fades completely.
class _PowerPulse extends StatefulWidget {
  final double size;
  const _PowerPulse({required this.size});

  @override
  State<_PowerPulse> createState() => _PowerPulseState();
}

class _PowerPulseState extends State<_PowerPulse>
    with SingleTickerProviderStateMixin {
  late final AnimationController _pulse = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 1800),
  )..repeat();

  @override
  void dispose() {
    _pulse.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => IgnorePointer(
    child: SizedBox(
      width: widget.size + 48,
      height: widget.size + 48,
      child: AnimatedBuilder(
        animation: _pulse,
        builder: (context, _) {
          final t = Curves.easeOut.transform(_pulse.value);
          final diameter = widget.size * (1.025 + 0.30 * t);
          final opacity = 0.34 * (1 - t);
          return Center(
            child: Container(
              width: diameter,
              height: diameter,
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                border: Border.all(
                  color: _green.withValues(alpha: opacity),
                  width: 4.8,
                ),
                boxShadow: [
                  BoxShadow(
                    color: _green.withValues(alpha: opacity * 0.42),
                    blurRadius: 10 + 8 * t,
                    spreadRadius: 1 + 2 * t,
                  ),
                ],
              ),
            ),
          );
        },
      ),
    ),
  );
}

class _SpinningArtwork extends StatefulWidget {
  final String asset;
  final double size;

  const _SpinningArtwork({required this.asset, required this.size});

  @override
  State<_SpinningArtwork> createState() => _SpinningArtworkState();
}

class _SpinningArtworkState extends State<_SpinningArtwork>
    with SingleTickerProviderStateMixin {
  late final AnimationController _rotation = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 1250),
  )..repeat();

  @override
  void dispose() {
    _rotation.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => RotationTransition(
    turns: _rotation,
    child: Image.asset(
      widget.asset,
      width: widget.size,
      height: widget.size,
      fit: BoxFit.contain,
    ),
  );
}


import 'package:lucide_icons_flutter/lucide_icons.dart';

import '../theme/flutter_material.dart';
import '../state/workbench_controller.dart';
import '../theme/orbit_theme.dart';
import 'orbit_ui.dart';

class OrbitNavRail extends StatelessWidget {
  const OrbitNavRail({super.key, required this.controller});

  final WorkbenchController controller;

  @override
  Widget build(BuildContext context) {
    final c = context.orbit;
    final s = controller.strings;
    return Container(
      width: 52,
      decoration: BoxDecoration(
        color: c.surfaceRail,
        border: Border(right: BorderSide(color: c.border)),
      ),
      child: Column(
        children: [
          Expanded(
            child: SingleChildScrollView(
              padding: const EdgeInsets.only(top: 6, bottom: 4),
              child: Column(
                children: [
                  _NavItem(
                    icon: LucideIcons.terminal,
                    label: s.t('nav.workspace'),
                    active: controller.page == OrbitPage.workspace,
                    onTap: () => controller.setPage(OrbitPage.workspace),
                  ),
                  _NavItem(
                    icon: LucideIcons.server,
                    label: s.t('nav.hosts'),
                    active: controller.page == OrbitPage.hosts,
                    onTap: () => controller.setPage(OrbitPage.hosts),
                  ),
                  ValueListenableBuilder<int>(
                    valueListenable: controller.activeTransferCountListenable,
                    builder: (context, transfers, child) => _NavItem(
                      icon: LucideIcons.folderOpen,
                      label: s.t('nav.sftp'),
                      active: controller.page == OrbitPage.sftp,
                      badge: transfers > 0 ? '$transfers' : null,
                      onTap: () => controller.setPage(OrbitPage.sftp),
                    ),
                  ),
                  ValueListenableBuilder<int>(
                    valueListenable: controller.activeTunnelCountListenable,
                    builder: (context, activeTunnels, child) => _NavItem(
                      icon: LucideIcons.waypoints,
                      label: s.t('nav.tunnels'),
                      active: controller.page == OrbitPage.tunnels,
                      badge: activeTunnels > 0 ? '$activeTunnels' : null,
                      onTap: () => controller.setPage(OrbitPage.tunnels),
                    ),
                  ),
                  _NavItem(
                    icon: LucideIcons.bookOpen,
                    label: s.t('nav.handbook'),
                    active: controller.page == OrbitPage.handbook,
                    onTap: () => controller.setPage(OrbitPage.handbook),
                  ),
                  _NavItem(
                    icon: LucideIcons.clipboardList,
                    label: s.t('nav.clipboard'),
                    active: controller.page == OrbitPage.clipboard,
                    onTap: () => controller.setPage(OrbitPage.clipboard),
                  ),
                  _NavItem(
                    icon: LucideIcons.film,
                    label: s.t('nav.replay'),
                    active: controller.page == OrbitPage.replay,
                    onTap: () => controller.setPage(OrbitPage.replay),
                  ),
                  Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
                    child: Divider(height: 1, color: c.borderSubtle),
                  ),
                  _NavItem(
                    icon: LucideIcons.keyRound,
                    label: s.t('nav.identities'),
                    active: controller.page == OrbitPage.identities,
                    onTap: () => controller.setPage(OrbitPage.identities),
                  ),
                  _NavItem(
                    icon: LucideIcons.cloud,
                    label: s.t('nav.sync'),
                    active: controller.page == OrbitPage.sync,
                    badge: controller.syncStatus.conflicts.isNotEmpty
                        ? '!'
                        : (controller.syncStatus.phase == 'synced' &&
                                controller.syncStatus.syncPasswords
                            ? '🔐'
                            : null),
                    statusColor: _syncDotColor(c, controller.syncStatus.phase),
                    onTap: () {
                      controller.setPage(OrbitPage.sync);
                      if (controller.syncStatus.signedIn) {
                        controller.loadSyncManageData();
                      }
                    },
                  ),
                ],
              ),
            ),
          ),
          _NavItem(
            icon: controller.sidebarOpen ? LucideIcons.panelLeftClose : LucideIcons.panelLeftOpen,
            label: controller.sidebarOpen ? '收起主机侧栏' : '展开主机侧栏',
            active: false,
            onTap: controller.toggleSidebar,
          ),
          _NavItem(
            icon: LucideIcons.settings,
            label: s.t('nav.settings'),
            active: controller.page == OrbitPage.settings,
            statusColor: controller.hasUnignoredUpdate ? c.accentPrimary : null,
            onTap: () => controller.setPage(OrbitPage.settings),
          ),
          const SizedBox(height: 8),
        ],
      ),
    );
  }
}

class _NavItem extends StatelessWidget {
  const _NavItem({
    required this.icon,
    required this.label,
    required this.active,
    required this.onTap,
    this.badge,
    this.statusColor,
  });

  final IconData icon;
  final String label;
  final bool active;
  final VoidCallback onTap;
  final String? badge;
  final Color? statusColor;

  @override
  Widget build(BuildContext context) {
    final c = context.orbit;
    return Tooltip(
      message: label,
      waitDuration: const Duration(milliseconds: 280),
      child: OrbitPressable(
        pressScale: 0.90,
        haptic: OrbitHaptic.selection,
        onTap: onTap,
        builder: (context, hovered, press) {
          final lit = hovered || press > 0.12;
          return SizedBox(
            width: 52,
            height: 40,
            child: Stack(
              alignment: Alignment.center,
              children: [
                // Left active gold indicator bar
                Positioned(
                  left: 0,
                  child: AnimatedContainer(
                    duration: OrbitMotion.durationOf(context, OrbitMotion.normal),
                    curve: OrbitMotion.out,
                    width: 2.5,
                    height: active ? 20 : (lit ? 10 : 0),
                    decoration: BoxDecoration(
                      color: active ? c.accentPrimary : c.borderControl,
                      borderRadius:
                          const BorderRadius.horizontal(right: Radius.circular(2)),
                      boxShadow: active
                          ? [BoxShadow(color: c.accentPrimaryRing, blurRadius: 6)]
                          : const [],
                    ),
                  ),
                ),
                AnimatedContainer(
                  duration: OrbitMotion.durationOf(context, OrbitMotion.fast),
                  curve: OrbitMotion.out,
                  width: 36,
                  height: 36,
                  decoration: BoxDecoration(
                    color: active
                        ? c.accentPrimarySoft
                        : lit
                            ? Color.lerp(c.surface2, c.accentPrimarySoft, press * 0.6)!
                            : Colors.transparent,
                    borderRadius: BorderRadius.circular(6),
                    border: Border.all(
                      color: active
                          ? c.accentPrimaryRing
                          : (lit ? c.borderControl : Colors.transparent),
                    ),
                  ),
                  child: Stack(
                    alignment: Alignment.center,
                    children: [
                      AnimatedScale(
                        scale: active && !OrbitMotion.reduced(context) ? 1.06 : 1.0,
                        duration: OrbitMotion.durationOf(context, OrbitMotion.normal),
                        curve: OrbitMotion.spring,
                        child: Icon(
                          icon,
                          size: 19,
                          color: active
                              ? c.accentPrimaryHover
                              : (lit ? c.textPrimary : c.textSecondary),
                        ),
                      ),
                      if (badge != null)
                        Positioned(
                          right: 2,
                          top: 2,
                          child: Container(
                            padding:
                                const EdgeInsets.symmetric(horizontal: 4, vertical: 1),
                            decoration: BoxDecoration(
                              color: badge == '!' ? c.error : c.accentSecondary,
                              borderRadius: BorderRadius.circular(8),
                            ),
                            child: Text(
                              badge!,
                              style: TextStyle(
                                color: c.textOnAccent,
                                fontSize: 9,
                                fontWeight: FontWeight.w700,
                              ),
                            ),
                          ),
                        ),
                      if (badge == null && statusColor != null)
                        Positioned(
                          right: 5,
                          top: 5,
                          child: AnimatedContainer(
                            duration: OrbitMotion.durationOf(context, OrbitMotion.normal),
                            width: 7,
                            height: 7,
                            decoration: BoxDecoration(
                              color: statusColor,
                              shape: BoxShape.circle,
                              border: Border.all(color: c.surfaceRail, width: 1),
                            ),
                          ),
                        ),
                    ],
                  ),
                ),
              ],
            ),
          );
        },
      ),
    );
  }
}

Color? _syncDotColor(OrbitColorTokens c, String phase) {
  switch (phase) {
    case 'synced':
      return c.success;
    case 'syncing':
      return c.accentPrimary;
    case 'vault-locked':
    case 'offline':
    case 'read-only-schema':
      return c.warning;
    case 'conflict':
    case 'error':
      return c.error;
    default:
      return null;
  }
}

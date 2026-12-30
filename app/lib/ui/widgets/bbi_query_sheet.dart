import 'package:latlong2/latlong.dart';
import 'package:material_ui/material_ui.dart';

import '../../map/offline_map_manager.dart';
import '../../map/offline_ped_graph_manager.dart';
import '../../routing/bbi_engine.dart';
import '../../routing/bbi_query.dart';
import '../theme/hophk_theme.dart';
import 'operator_badge.dart';
import 'ui_state_views.dart';
import 'walk_leg_map_sheet.dart';

/// Direction of a transfer-discount (BBI) query relative to the current route.
enum BbiQueryDirection {
  /// 轉出（乘搭本路線後）
  outbound,

  /// 轉入（轉乘至本路線）
  inbound,
}

/// Immutable display entry for a single verified BBI rule inside [BbiQuerySheet].
///
/// Production builds pass live rows from verified storage (empty when `bbi_rule == 0`).
/// Test/preview callers may inject fixture entries via constructor — never hardcoded
/// inside production UI widgets.
class BbiQueryEntry {
  const BbiQueryEntry({
    required this.direction,
    required this.counterpartOperatorCode,
    required this.counterpartRouteCode,
    required this.counterpartDestZh,
    required this.transferStopNameZh,
    required this.isFreeSecondLeg,
    this.discountType,
    this.discountAmountCents,
    this.discountCents,
    this.discountedFareCents,
    this.windowMinutes,
    this.conditionLabels = const [],
    this.sourceAttribution = '',
    this.walkOriginStopNameZh,
    this.walkStart,
    this.walkEnd,
    this.walkDistanceMeters,
    this.walkDurationMinutes,
    this.walkHint,
  });

  final BbiQueryDirection direction;
  final String counterpartOperatorCode;
  final String counterpartRouteCode;
  final String counterpartDestZh;
  final String transferStopNameZh;
  final bool isFreeSecondLeg;
  final BbiDiscountType? discountType;

  /// Raw `amount_cents` from `bbi_rule` for exact display across all 6 types.
  final int? discountAmountCents;

  /// Discount amount in cents when [isFreeSecondLeg] is `false`.
  final int? discountCents;

  /// Resulting second-leg fare in cents when known.
  final int? discountedFareCents;

  /// Allowed interchange time window in minutes when known.
  final int? windowMinutes;

  /// Optional condition pills (e.g. `150 分鐘內`, `成人八達通`).
  final List<String> conditionLabels;

  /// Official source attribution string (shown verbatim inside detail card).
  final String sourceAttribution;

  /// Optional real-coordinate walk hint slot opening [WalkLegMapScreen].
  final String? walkOriginStopNameZh;
  final LatLng? walkStart;
  final LatLng? walkEnd;
  final int? walkDistanceMeters;
  final int? walkDurationMinutes;
  final String? walkHint;

  String get bucketLabel {
    if (discountType != null) {
      return formatBbiDiscountBucketLabel(
        discountType: discountType!,
        amountCents: discountAmountCents ?? discountCents ?? discountedFareCents,
      );
    }
    if (isFreeSecondLeg) return '次程免費';
    if (discountCents != null && discountCents! > 0) {
      return '減 \$${(discountCents! / 100).toStringAsFixed(1)}';
    }
    return '轉乘優惠';
  }

  bool get canOpenWalkMap =>
      walkStart != null &&
      walkEnd != null &&
      walkDistanceMeters != null &&
      walkDistanceMeters! > 0 &&
      canShowWalkLegMap(
        isMtrInterchange: false,
        fromStopId: walkOriginStopNameZh ?? '',
        toStopId: transferStopNameZh,
        distanceMeters: walkDistanceMeters!.toDouble(),
        startLat: walkStart!.latitude,
        startLon: walkStart!.longitude,
        endLat: walkEnd!.latitude,
        endLon: walkEnd!.longitude,
      );
}

/// Written Traditional Chinese `轉乘優惠` bottom sheet.
///
/// Strict fake-display rule:
/// - When loaded entries are empty (e.g. `bbi_rule == 0`), displays
///   [HopHkUnverifiedDataNotice] (`暫未有已核實資料`) and NEVER says
///   「沒有優惠」 or fabricates counts/discounts.
/// - When entries exist but none match the searched keyword or direction,
///   displays [HopHkEmptyView] (`找不到符合條件的路線`), distinct from unverified.
class BbiQuerySheet extends StatefulWidget {
  const BbiQuerySheet({
    super.key,
    required this.routeCode,
    required this.operatorCode,
    this.entries = const [],
    this.loadEntries,
    this.isLoading = false,
    this.errorMessage,
    this.onRetry,
    this.offlineMapManager,
    this.offlinePedGraphManager,
    this.initialDirection = BbiQueryDirection.outbound,
    this.onTapRoute,
  });

  final String routeCode;
  final String operatorCode;
  final List<BbiQueryEntry> entries;
  final Future<List<BbiQueryEntry>> Function()? loadEntries;
  final bool isLoading;
  final String? errorMessage;
  final VoidCallback? onRetry;
  final OfflineMapManager? offlineMapManager;
  final OfflinePedGraphManager? offlinePedGraphManager;
  final BbiQueryDirection initialDirection;
  final void Function(BbiQueryEntry entry)? onTapRoute;

  static Future<void> show(
    BuildContext context, {
    required String routeCode,
    required String operatorCode,
    List<BbiQueryEntry> entries = const [],
    Future<List<BbiQueryEntry>> Function()? loadEntries,
    OfflineMapManager? offlineMapManager,
    OfflinePedGraphManager? offlinePedGraphManager,
    void Function(BbiQueryEntry entry)? onTapRoute,
  }) {
    return showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      builder: (_) => BbiQuerySheet(
        routeCode: routeCode,
        operatorCode: operatorCode,
        entries: entries,
        loadEntries: loadEntries,
        offlineMapManager: offlineMapManager,
        offlinePedGraphManager: offlinePedGraphManager,
        onTapRoute: onTapRoute,
      ),
    );
  }

  @override
  State<BbiQuerySheet> createState() => _BbiQuerySheetState();
}

class _BbiQuerySheetState extends State<BbiQuerySheet> {
  late BbiQueryDirection _direction;
  final TextEditingController _searchController = TextEditingController();
  String _query = '';
  String? _expandedKey;
  List<BbiQueryEntry>? _loadedEntries;
  bool _asyncLoading = false;
  String? _asyncError;

  @override
  void initState() {
    super.initState();
    _direction = widget.initialDirection;
    _searchController.addListener(() {
      final next = _searchController.text.trim();
      if (next != _query) {
        setState(() => _query = next);
      }
    });
    if (widget.loadEntries != null) {
      _triggerAsyncLoad();
    }
  }

  Future<void> _triggerAsyncLoad() async {
    final loader = widget.loadEntries;
    if (loader == null) return;
    setState(() {
      _asyncLoading = true;
      _asyncError = null;
    });
    try {
      final res = await loader();
      if (!mounted) return;
      setState(() {
        _loadedEntries = res;
        _asyncLoading = false;
      });
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _asyncError = '載入轉乘資料時發生錯誤';
        _asyncLoading = false;
      });
    }
  }

  @override
  void dispose() {
    _searchController.dispose();
    super.dispose();
  }

  String _entryKey(BbiQueryEntry e, int index) =>
      '${e.direction.name}_${e.counterpartOperatorCode}_${e.counterpartRouteCode}_$index';

  @override
  Widget build(BuildContext context) {
    final colors = HopHkColors.of(context);
    final maxHeight = MediaQuery.of(context).size.height * 0.85;
    final effectiveEntries = _loadedEntries ?? widget.entries;

    final directionEntries = effectiveEntries
        .where((e) => e.direction == _direction)
        .toList(growable: false);
    final normalizedQuery = _query.toLowerCase();
    final filteredEntries = normalizedQuery.isEmpty
        ? directionEntries
        : directionEntries.where((e) {
            return e.counterpartRouteCode
                    .toLowerCase()
                    .contains(normalizedQuery) ||
                e.counterpartDestZh.toLowerCase().contains(normalizedQuery) ||
                e.transferStopNameZh.toLowerCase().contains(normalizedQuery);
          }).toList(growable: false);

    // Group filtered entries by discount bucket label preserving order.
    final buckets = <String, List<BbiQueryEntry>>{};
    for (final e in filteredEntries) {
      buckets.putIfAbsent(e.bucketLabel, () => []).add(e);
    }

    return Container(
      key: const Key('bbi_query_sheet'),
      constraints: BoxConstraints(maxHeight: maxHeight),
      decoration: BoxDecoration(
        color: colors.surfaceBg,
        borderRadius: const BorderRadius.vertical(
          top: Radius.circular(HopHkTheme.radiusSheet),
        ),
        border: Border(top: BorderSide(color: colors.cardBorder)),
      ),
      child: SafeArea(
        top: false,
        child: Padding(
          padding: EdgeInsets.only(
            bottom: MediaQuery.of(context).viewInsets.bottom,
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              const SizedBox(height: 10),
              Center(
                child: Container(
                  width: 36,
                  height: 4,
                  decoration: BoxDecoration(
                    color: colors.cardBorder,
                    borderRadius: BorderRadius.circular(2),
                  ),
                ),
              ),
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 12, 8, 8),
                child: Row(
                  children: [
                    OperatorRouteBadge(
                      operatorCode: widget.operatorCode,
                      routeCode: widget.routeCode,
                      compact: true,
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Text(
                        '轉乘優惠',
                        style: TextStyle(
                          fontSize: 17,
                          fontWeight: FontWeight.w700,
                          color: colors.textPrimary,
                        ),
                      ),
                    ),
                    IconButton(
                      key: const Key('bbi_sheet_close_button'),
                      tooltip: '關閉',
                      onPressed: () => Navigator.of(context).maybePop(),
                      icon: Icon(
                        Icons.close_rounded,
                        color: colors.textSecondary,
                      ),
                    ),
                  ],
                ),
              ),
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 16),
                child: _buildDirectionToggle(colors),
              ),
              const SizedBox(height: 10),
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 16),
                child: TextField(
                  key: const Key('bbi_search_field'),
                  controller: _searchController,
                  style: TextStyle(fontSize: 14, color: colors.textPrimary),
                  decoration: InputDecoration(
                    hintText: '搜尋路線編號或轉車站',
                    hintStyle: TextStyle(color: colors.textMuted, fontSize: 14),
                    prefixIcon: Icon(
                      Icons.search_rounded,
                      size: 20,
                      color: colors.textMuted,
                    ),
                    suffixIcon: _query.isEmpty
                        ? null
                        : IconButton(
                            tooltip: '清除',
                            onPressed: _searchController.clear,
                            icon: Icon(
                              Icons.clear_rounded,
                              size: 18,
                              color: colors.textMuted,
                            ),
                          ),
                    filled: true,
                    fillColor: colors.cardSurface,
                    contentPadding: const EdgeInsets.symmetric(
                      horizontal: 12,
                      vertical: 10,
                    ),
                    enabledBorder: OutlineInputBorder(
                      borderRadius:
                          BorderRadius.circular(HopHkTheme.radiusChip),
                      borderSide: BorderSide(color: colors.cardBorder),
                    ),
                    focusedBorder: OutlineInputBorder(
                      borderRadius:
                          BorderRadius.circular(HopHkTheme.radiusChip),
                      borderSide:
                          BorderSide(color: colors.accentTeal, width: 1.5),
                    ),
                  ),
                ),
              ),
              const SizedBox(height: 12),
              Flexible(
                child: _buildContent(colors, buckets, effectiveEntries),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildDirectionToggle(HopHkColors colors) {
    Widget buildSegment({
      required Key key,
      required String label,
      required BbiQueryDirection value,
    }) {
      final selected = _direction == value;
      return Expanded(
        child: Material(
          key: key,
          color: selected ? colors.selectedBg : Colors.transparent,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(HopHkTheme.radiusChip),
            side: BorderSide(
              color: selected ? colors.selectedBg : colors.cardBorder,
            ),
          ),
          child: InkWell(
            borderRadius: BorderRadius.circular(HopHkTheme.radiusChip),
            onTap: () {
              if (_direction != value) {
                setState(() {
                  _direction = value;
                  _expandedKey = null;
                });
              }
            },
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 10),
              child: Text(
                label,
                textAlign: TextAlign.center,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 12.5,
                  fontWeight: FontWeight.w700,
                  color: selected ? colors.selectedFg : colors.textSecondary,
                ),
              ),
            ),
          ),
        ),
      );
    }

    return Row(
      children: [
        buildSegment(
          key: const Key('bbi_toggle_outbound'),
          label: '轉出（乘搭本路線後）',
          value: BbiQueryDirection.outbound,
        ),
        const SizedBox(width: 8),
        buildSegment(
          key: const Key('bbi_toggle_inbound'),
          label: '轉入（轉乘至本路線）',
          value: BbiQueryDirection.inbound,
        ),
      ],
    );
  }

  Widget _buildContent(
    HopHkColors colors,
    Map<String, List<BbiQueryEntry>> buckets,
    List<BbiQueryEntry> effectiveEntries,
  ) {
    if (widget.isLoading || _asyncLoading) {
      return const Padding(
        padding: EdgeInsets.only(bottom: 24),
        child: HopHkLoadingView(),
      );
    }
    final errMsg = _asyncError ?? widget.errorMessage;
    if (errMsg != null) {
      return Padding(
        padding: const EdgeInsets.only(bottom: 24),
        child: HopHkErrorView(
          message: errMsg,
          onRetry: _asyncError != null ? _triggerAsyncLoad : widget.onRetry,
        ),
      );
    }
    if (effectiveEntries.isEmpty) {
      return const Padding(
        padding: EdgeInsets.fromLTRB(16, 4, 16, 24),
        child: HopHkUnverifiedDataNotice(
          key: Key('bbi_unverified_notice'),
          message: '暫未有已核實資料',
        ),
      );
    }
    if (buckets.isEmpty) {
      return HopHkEmptyView(
        icon: Icons.search_off_rounded,
        title: '找不到符合條件的路線',
        subtitle: _query.isEmpty ? '此方向暫未列出轉乘組合' : '請嘗試更改搜尋關鍵字',
      );
    }

    int runningIndex = 0;
    return ListView(
      shrinkWrap: true,
      padding: const EdgeInsets.fromLTRB(16, 0, 16, 24),
      children: [
        for (final bucket in buckets.entries) ...[
          Padding(
            padding: const EdgeInsets.fromLTRB(2, 6, 2, 8),
            child: Row(
              children: [
                Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 8,
                    vertical: 3,
                  ),
                  decoration: BoxDecoration(
                    color: bucket.key == '次程免費'
                        ? colors.etaLiveBg
                        : colors.etaSchedBg,
                    borderRadius: BorderRadius.circular(6),
                    border: Border.all(
                      color: (bucket.key == '次程免費'
                              ? colors.etaLiveFg
                              : colors.etaSchedFg)
                          .withValues(alpha: 0.35),
                    ),
                  ),
                  child: Text(
                    bucket.key,
                    style: TextStyle(
                      fontSize: 12,
                      fontWeight: FontWeight.w700,
                      color: bucket.key == '次程免費'
                          ? colors.etaLiveFg
                          : colors.etaSchedFg,
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                Text(
                  '${bucket.value.length} 條路線',
                  style: TextStyle(
                    fontSize: 12,
                    color: colors.textMuted,
                    fontWeight: FontWeight.w500,
                  ),
                ),
              ],
            ),
          ),
          for (final entry in bucket.value)
            _buildEntryCard(
              colors: colors,
              entry: entry,
              itemKey: _entryKey(entry, runningIndex++),
            ),
          const SizedBox(height: 6),
        ],
      ],
    );
  }

  Widget _buildEntryCard({
    required HopHkColors colors,
    required BbiQueryEntry entry,
    required String itemKey,
  }) {
    final isExpanded = _expandedKey == itemKey;
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: Material(
        color: colors.cardSurface,
        borderRadius: BorderRadius.circular(HopHkTheme.radiusCard),
        child: InkWell(
          key: Key('bbi_entry_$itemKey'),
          borderRadius: BorderRadius.circular(HopHkTheme.radiusCard),
          onTap: () => setState(() {
            _expandedKey = isExpanded ? null : itemKey;
          }),
          child: Container(
            padding: const EdgeInsets.all(12),
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(HopHkTheme.radiusCard),
              border: Border.all(
                color: isExpanded ? colors.accentTeal : colors.cardBorder,
                width: isExpanded ? 1.4 : 1.0,
              ),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Row(
                  children: [
                    InkWell(
                      key: Key('bbi_badge_$itemKey'),
                      borderRadius: BorderRadius.circular(8),
                      onTap: widget.onTapRoute == null
                          ? null
                          : () => widget.onTapRoute!(entry),
                      child: OperatorRouteBadge(
                        operatorCode: entry.counterpartOperatorCode,
                        routeCode: entry.counterpartRouteCode,
                        compact: true,
                      ),
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            entry.counterpartDestZh.isNotEmpty
                                ? '往 ${entry.counterpartDestZh}'
                                : entry.counterpartRouteCode,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 14,
                              fontWeight: FontWeight.w700,
                              color: colors.textPrimary,
                            ),
                          ),
                          const SizedBox(height: 2),
                          Text(
                            '於 ${entry.transferStopNameZh} 轉乘',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 12,
                              color: colors.textSecondary,
                            ),
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(width: 6),
                    Text(
                      entry.bucketLabel,
                      style: TextStyle(
                        fontSize: 13,
                        fontWeight: FontWeight.w700,
                        color: entry.isFreeSecondLeg
                            ? colors.etaLiveFg
                            : colors.accentTeal,
                        fontFeatures: const [FontFeature.tabularFigures()],
                      ),
                    ),
                    const SizedBox(width: 2),
                    Icon(
                      isExpanded
                          ? Icons.expand_less_rounded
                          : Icons.expand_more_rounded,
                      size: 18,
                      color: colors.textMuted,
                    ),
                  ],
                ),
                if (isExpanded) ...[
                  const SizedBox(height: 10),
                  Divider(height: 1, color: colors.cardBorder),
                  const SizedBox(height: 10),
                  if (entry.discountedFareCents != null)
                    Padding(
                      padding: const EdgeInsets.only(bottom: 6),
                      child: Row(
                        children: [
                          Text(
                            '折後次程車費',
                            style: TextStyle(
                              fontSize: 12.5,
                              color: colors.textSecondary,
                            ),
                          ),
                          const Spacer(),
                          Text(
                            '\$${(entry.discountedFareCents! / 100).toStringAsFixed(1)}',
                            style: TextStyle(
                              fontSize: 14,
                              fontWeight: FontWeight.w800,
                              color: colors.textPrimary,
                              fontFeatures: const [
                                FontFeature.tabularFigures(),
                              ],
                            ),
                          ),
                        ],
                      ),
                    ),
                  if (entry.windowMinutes != null)
                    Padding(
                      padding: const EdgeInsets.only(bottom: 6),
                      child: Row(
                        children: [
                          Icon(
                            Icons.timer_outlined,
                            size: 14,
                            color: colors.textMuted,
                          ),
                          const SizedBox(width: 6),
                          Text(
                            '轉乘時限：${entry.windowMinutes} 分鐘',
                            style: TextStyle(
                              fontSize: 12.5,
                              color: colors.textSecondary,
                            ),
                          ),
                        ],
                      ),
                    ),
                  if (entry.canOpenWalkMap)
                    Padding(
                      padding: const EdgeInsets.only(bottom: 8),
                      child: OutlinedButton.icon(
                        key: Key('bbi_walk_hint_$itemKey'),
                        onPressed: () {
                          Navigator.of(context).push(
                            MaterialPageRoute<void>(
                              builder: (_) => WalkLegMapScreen(
                                fromLabel: entry.walkOriginStopNameZh ??
                                    entry.transferStopNameZh,
                                toLabel: entry.transferStopNameZh,
                                start: entry.walkStart!,
                                end: entry.walkEnd!,
                                durationMinutes:
                                    entry.walkDurationMinutes ?? 1,
                                distanceMeters: entry.walkDistanceMeters!,
                                hint: entry.walkHint,
                                offlineMapManager: widget.offlineMapManager,
                                offlinePedGraphManager:
                                    widget.offlinePedGraphManager,
                              ),
                            ),
                          );
                        },
                        icon: Icon(
                          Icons.directions_walk_rounded,
                          size: 16,
                          color: colors.accentTeal,
                        ),
                        label: Text(
                          entry.walkHint ??
                              '步行約 ${entry.walkDistanceMeters} 米（查看步行路線）',
                          style: TextStyle(
                            fontSize: 12,
                            fontWeight: FontWeight.w600,
                            color: colors.accentTeal,
                          ),
                        ),
                        style: OutlinedButton.styleFrom(
                          side: BorderSide(color: colors.cardBorder),
                          padding: const EdgeInsets.symmetric(
                            horizontal: 10,
                            vertical: 8,
                          ),
                          shape: RoundedRectangleBorder(
                            borderRadius:
                                BorderRadius.circular(HopHkTheme.radiusChip),
                          ),
                        ),
                      ),
                    ),
                  if (entry.conditionLabels.isNotEmpty)
                    Padding(
                      padding: const EdgeInsets.only(bottom: 8),
                      child: Wrap(
                        spacing: 6,
                        runSpacing: 6,
                        children: entry.conditionLabels.map((label) {
                          return Container(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 8,
                              vertical: 3,
                            ),
                            decoration: BoxDecoration(
                              color: Colors.transparent,
                              borderRadius: BorderRadius.circular(6),
                              border: Border.all(color: colors.cardBorder),
                            ),
                            child: Text(
                              label,
                              style: TextStyle(
                                fontSize: 11,
                                fontWeight: FontWeight.w600,
                                color: colors.textSecondary,
                              ),
                            ),
                          );
                        }).toList(growable: false),
                      ),
                    ),
                  if (entry.sourceAttribution.isNotEmpty)
                    Text(
                      '資料來源：${entry.sourceAttribution}',
                      style: TextStyle(
                        fontSize: 11,
                        color: colors.textMuted,
                      ),
                    ),
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }
}

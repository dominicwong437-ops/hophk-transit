// Unified offline-first Transit Stop + Tier-A HK Gov Place/Address picker (T16).
//
// Sections are clearly separated and labelled (never merging Places into stop poles):
// - Transit Stops (Offline): exact physical poles from `TransitRepository.searchStops`,
//   distinguished with mode icon + `[MODE]` suffix + operator + stop code.
// - Places & Addresses (HK Gov): live results from `PlaceSearchService` (LandsD Location Search
//   + DPO ALS), debounced (>=350ms), seq-guarded, timeout/LRU-cached, with visible attribution.

import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../../data/models.dart';
import '../../data/transit_repository.dart';
import '../../places/place_models.dart';
import '../../places/place_search_service.dart';
import '../theme/hophk_theme.dart';

sealed class PickerSelection {
  const PickerSelection();
}

class StopSelection extends PickerSelection {
  const StopSelection(this.stop);
  final TransitStop stop;
}

class PlaceSelection extends PickerSelection {
  const PlaceSelection(this.place);
  final PlaceResult place;
}

Future<PickerSelection?> showUnifiedPlaceStopPicker(
  BuildContext context, {
  required TransitRepository repository,
  required PlaceSearchService placeSearchService,
  required String title,
}) {
  return showModalBottomSheet<PickerSelection>(
    context: context,
    isScrollControlled: true,
    useSafeArea: true,
    builder: (_) => UnifiedPlaceStopPickerSheet(
      repository: repository,
      placeSearchService: placeSearchService,
      title: title,
    ),
  );
}

IconData _iconForStopMode(String mode) {
  switch (mode.trim().toUpperCase()) {
    case 'MTR':
      return Icons.subway;
    case 'AEL':
      return Icons.flight_takeoff;
    case 'LRT':
      return Icons.tram;
    case 'TRAM':
      return Icons.directions_railway;
    case 'FERRY':
      return Icons.directions_boat;
    case 'GMB':
      return Icons.commute;
    case 'MTR_BUS':
    case 'LRTFEEDER':
      return Icons.airport_shuttle;
    case 'BUS':
      return Icons.directions_bus;
    default:
      return Icons.location_on;
  }
}

String _modeSuffix(String mode) {
  final up = mode.trim().toUpperCase();
  if (up.isEmpty) return 'STOP';
  if (up == 'MTR_BUS') return 'MBUS';
  return up;
}

class UnifiedPlaceStopPickerSheet extends StatefulWidget {
  const UnifiedPlaceStopPickerSheet({
    super.key,
    required this.repository,
    required this.placeSearchService,
    required this.title,
  });

  final TransitRepository repository;
  final PlaceSearchService placeSearchService;
  final String title;

  @override
  State<UnifiedPlaceStopPickerSheet> createState() =>
      _UnifiedPlaceStopPickerSheetState();
}

class _UnifiedPlaceStopPickerSheetState
    extends State<UnifiedPlaceStopPickerSheet> {
  final TextEditingController _controller = TextEditingController();
  Timer? _stopDebounce;
  int _stopSeq = 0;
  int _placeSeq = 0;

  List<StopSearchGroup> _groups = const [];
  final Set<String> _expandedGroups = {};
  bool _loadingStops = true;

  PlaceSearchResponse _placeResponse =
      const PlaceSearchResponse(status: PlaceSearchStatus.tooShort);
  bool _loadingPlaces = false;
  String _lastQuery = '';

  @override
  void initState() {
    super.initState();
    _runStopSearch('');
  }

  void _onQueryChanged(String q) {
    _lastQuery = q;
    _stopDebounce?.cancel();
    _stopDebounce = Timer(const Duration(milliseconds: 150), () {
      _runStopSearch(q);
    });

    final trimmed = q.trim();
    final pSeq = ++_placeSeq;
    if (trimmed.length < widget.placeSearchService.minQueryLength) {
      widget.placeSearchService.cancelPending();
      setState(() {
        _loadingPlaces = false;
        _placeResponse =
            const PlaceSearchResponse(status: PlaceSearchStatus.tooShort);
      });
      return;
    }

    setState(() => _loadingPlaces = true);
    widget.placeSearchService.scheduleSearch(
      trimmed,
      onResult: (res) {
        if (!mounted || pSeq != _placeSeq) return;
        setState(() {
          _placeResponse = res;
          _loadingPlaces = false;
        });
      },
    );
  }

  Future<void> _runStopSearch(String q) async {
    final seq = ++_stopSeq;
    setState(() => _loadingStops = true);
    final rows = await widget.repository.searchStopsGrouped(query: q, limit: 30);
    if (!mounted || seq != _stopSeq) return;
    setState(() {
      _groups = rows;
      _loadingStops = false;
    });
  }

  @override
  void dispose() {
    _stopDebounce?.cancel();
    widget.placeSearchService.cancelPending();
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final trimmed = _lastQuery.trim();
    final showPlacesSection =
        trimmed.length >= widget.placeSearchService.minQueryLength;

    return Padding(
      padding: EdgeInsets.only(bottom: MediaQuery.viewInsetsOf(context).bottom),
      child: SizedBox(
        height: 540,
        child: Column(
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 14, 12, 8),
              child: Row(
                children: [
                  Expanded(
                    child: Text(
                      widget.title,
                      style: const TextStyle(
                        fontSize: 16,
                        fontWeight: FontWeight.w700,
                        color: HopHkTheme.primaryInk,
                      ),
                    ),
                  ),
                  IconButton(
                    icon: const Icon(Icons.close),
                    onPressed: () => Navigator.of(context).pop(),
                  ),
                ],
              ),
            ),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16),
              child: TextField(
                key: const Key('stop_picker_search_field'),
                controller: _controller,
                autofocus: true,
                decoration: const InputDecoration(
                  hintText: 'Search stop, building, or place (EN / 中文)',
                  prefixIcon: Icon(Icons.search),
                ),
                onChanged: _onQueryChanged,
              ),
            ),
            const SizedBox(height: 8),
            Expanded(
              child: ListView(
                children: [
                  const _SectionHeader(
                    key: Key('picker_stops_section_header'),
                    icon: Icons.directions_transit_outlined,
                    label: 'Transit Stops (Offline)',
                  ),
                  if (_loadingStops)
                    const Padding(
                      padding: EdgeInsets.symmetric(vertical: 16),
                      child: Center(
                        child: SizedBox(
                          width: 20,
                          height: 20,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        ),
                      ),
                    )
                  else if (_groups.isEmpty)
                    const Padding(
                      padding: EdgeInsets.symmetric(
                        horizontal: 16,
                        vertical: 10,
                      ),
                      child: Text(
                        'No matching local transit stops.',
                        style: TextStyle(fontSize: 12, color: Color(0xFF64748B)),
                      ),
                    )
                  else
                    for (final g in _groups) ...[
                      Builder(
                        builder: (context) {
                          final s = g.representative;
                          final isExpanded = _expandedGroups.contains(g.groupId);
                          final hasMulti = g.poles.length > 1;
                          final disambigText =
                              g.disambiguator.isNotEmpty ? ' · ${g.disambiguator}' : '';
                          return Column(
                            children: [
                              ListTile(
                                key: Key('picker_stop_tile_${s.stopUid}'),
                                dense: true,
                                leading: Row(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    for (final m in g.modes.take(3))
                                      Padding(
                                        padding: const EdgeInsets.only(right: 2),
                                        child: Icon(
                                          _iconForStopMode(m),
                                          size: 18,
                                          color: HopHkTheme.primaryInk,
                                        ),
                                      ),
                                  ],
                                ),
                                title: Text(
                                  '${s.nameEn.isNotEmpty ? s.nameEn : s.stopUid} [${_modeSuffix(s.mode)}]',
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                ),
                                subtitle: Text(
                                  '${s.nameZh.isNotEmpty ? '${s.nameZh} · ' : ''}${s.operatorCode} · ${s.stopCode}$disambigText'
                                  '${hasMulti ? ' · ${g.poles.length} poles' : ''}',
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                ),
                                trailing: hasMulti
                                    ? IconButton(
                                        key: Key('picker_group_expand_${g.groupId}'),
                                        icon: Icon(
                                          isExpanded
                                              ? Icons.expand_less
                                              : Icons.expand_more,
                                          size: 20,
                                        ),
                                        onPressed: () {
                                          setState(() {
                                            if (isExpanded) {
                                              _expandedGroups.remove(g.groupId);
                                            } else {
                                              _expandedGroups.add(g.groupId);
                                            }
                                          });
                                        },
                                      )
                                    : null,
                                onTap: () =>
                                    Navigator.of(context).pop(StopSelection(s)),
                              ),
                              if (hasMulti && isExpanded)
                                for (final p in g.poles)
                                  Padding(
                                    padding: const EdgeInsets.only(left: 28),
                                    child: ListTile(
                                      key: Key('picker_pole_tile_${p.stopUid}'),
                                      dense: true,
                                      leading: Icon(
                                        _iconForStopMode(p.mode),
                                        size: 16,
                                        color: const Color(0xFF475569),
                                      ),
                                      title: Text(
                                        '${p.nameEn.isNotEmpty ? p.nameEn : p.stopUid} (${p.operatorCode})',
                                        style: const TextStyle(fontSize: 12),
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                      ),
                                      subtitle: Text(
                                        '${p.nameZh.isNotEmpty ? '${p.nameZh} · ' : ''}${p.stopCode}',
                                        style: const TextStyle(fontSize: 11),
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                      ),
                                      onTap: () =>
                                          Navigator.of(context).pop(StopSelection(p)),
                                    ),
                                  ),
                            ],
                          );
                        },
                      ),
                      const Divider(height: 1),
                    ],
                  if (showPlacesSection) ...[
                    const _SectionHeader(
                      key: Key('picker_places_section_header'),
                      icon: Icons.location_city_outlined,
                      label: 'Places & Addresses (HK Gov)',
                    ),
                    if (_loadingPlaces)
                      const Padding(
                        padding: EdgeInsets.symmetric(vertical: 14),
                        child: Center(
                          child: SizedBox(
                            width: 20,
                            height: 20,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          ),
                        ),
                      )
                    else if (_placeResponse.status ==
                        PlaceSearchStatus.offlineOrError)
                      Padding(
                        key: const Key('picker_places_offline_notice'),
                        padding: const EdgeInsets.symmetric(
                          horizontal: 16,
                          vertical: 10,
                        ),
                        child: Row(
                          children: [
                            const Icon(
                              Icons.cloud_off_outlined,
                              size: 16,
                              color: Color(0xFF9A3412),
                            ),
                            const SizedBox(width: 8),
                            Expanded(
                              child: Text(
                                _placeResponse.errorMessage ??
                                    'Offline — showing local transit stops only.',
                                style: const TextStyle(
                                  fontSize: 12,
                                  color: Color(0xFF9A3412),
                                ),
                              ),
                            ),
                          ],
                        ),
                      )
                    else if (_placeResponse.results.isEmpty)
                      const Padding(
                        padding: EdgeInsets.symmetric(
                          horizontal: 16,
                          vertical: 10,
                        ),
                        child: Text(
                          'No matching Hong Kong places or addresses found.',
                          style: TextStyle(fontSize: 12, color: Color(0xFF64748B)),
                        ),
                      )
                    else
                      for (final p in _placeResponse.results) ...[
                        ListTile(
                          key: Key('picker_place_tile_${p.id}'),
                          dense: true,
                          leading: const Icon(
                            Icons.place_outlined,
                            size: 20,
                            color: HopHkTheme.accentTeal,
                          ),
                          title: Text(
                            p.displayName,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                          subtitle: Text(
                            p.displaySubtitle,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                          trailing: Container(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 6,
                              vertical: 2,
                            ),
                            decoration: BoxDecoration(
                              color: HopHkColors.of(context).etaLiveBg,
                              borderRadius: BorderRadius.circular(4),
                            ),
                            child: Text(
                              p.sourceLabel,
                              style: TextStyle(
                                fontSize: 10,
                                fontWeight: FontWeight.w700,
                                color: HopHkColors.of(context).etaLiveFg,
                              ),
                            ),
                          ),
                          onTap: () =>
                              Navigator.of(context).pop(PlaceSelection(p)),
                        ),
                        const Divider(height: 1),
                      ],
                  ],
                ],
              ),
            ),
            const Divider(height: 1),
            Padding(
              key: const Key('picker_places_attribution'),
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
              child: Text(
                PlaceSearchResponse.defaultAttributionText,
                textAlign: TextAlign.center,
                style: TextStyle(
                  fontSize: 10,
                  color: HopHkColors.of(context).textMuted,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _SectionHeader extends StatelessWidget {
  const _SectionHeader({
    super.key,
    required this.icon,
    required this.label,
  });

  final IconData icon;
  final String label;

  @override
  Widget build(BuildContext context) {
    final colors = HopHkColors.of(context);
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 6),
      color: colors.etaStaleBg,
      child: Row(
        children: [
          Icon(icon, size: 15, color: colors.textSecondary),
          const SizedBox(width: 6),
          Text(
            label,
            style: TextStyle(
              fontSize: 11,
              fontWeight: FontWeight.w800,
              color: colors.textPrimary,
            ),
          ),
        ],
      ),
    );
  }
}

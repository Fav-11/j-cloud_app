// lib/screens/transfers_screen.dart
import 'package:flutter/material.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';

import '../services/transfer_manager.dart';
import '../services/transfer_history_store.dart';
import '../services/api_service.dart';
import '../widgets/app_snack_bar.dart';
import '../widgets/upgrade_dialog.dart';
import '../widgets/entrance_item.dart';
import '../theme/app_colors.dart';
import '../theme/app_tokens.dart';
import 'transfer_details_sheet.dart';

/// Dedicated view of every in-flight and recent transfer, plus the
/// durable history of terminal transfers for the signed-in account.
///
/// Active work is still read live from the TransferManager singleton.
/// History is read from TransferHistoryStore and is only shown while
/// the account session exists; logging out hides it without deleting
/// the account's stored records.
class TransfersScreen extends StatefulWidget {
  const TransfersScreen({super.key});

  @override
  State<TransfersScreen> createState() => _TransfersScreenState();
}

class _TransfersScreenState extends State<TransfersScreen> {
  List<TransferHistoryRecord> _history = const <TransferHistoryRecord>[];

  /// The account the visible history belongs to. Null while signed out.
  String? _accountId;

  /// Guards against an older async load overwriting a newer session.
  int _loadGeneration = 0;

  @override
  void initState() {
    super.initState();
    ApiService.notificationSessionChanges.addListener(_onSessionChanged);
    _reloadHistory();
  }

  @override
  void dispose() {
    ApiService.notificationSessionChanges.removeListener(_onSessionChanged);
    super.dispose();
  }

  void _onSessionChanged() {
    if (mounted) _reloadHistory();
  }

  Future<void> _reloadHistory() async {
    final generation = ++_loadGeneration;

    if (!ApiService.hasOnlineToken) {
      if (!mounted || generation != _loadGeneration) return;
      setState(() {
        _accountId = null;
        _history = const <TransferHistoryRecord>[];
      });
      return;
    }

    String? accountId;

    try {
      accountId = await ApiService.currentAccountId();
    } catch (_) {
      accountId = null;
    }

    if (!mounted || generation != _loadGeneration) return;

    if (!ApiService.hasOnlineToken || accountId == null || accountId.isEmpty) {
      setState(() {
        _accountId = null;
        _history = const <TransferHistoryRecord>[];
      });
      return;
    }

    final history = await TransferHistoryStore.instance.load(
      accountId: accountId,
    );

    if (!mounted || generation != _loadGeneration) return;

    // The session or the account may have changed while history was
    // loading. Re-read the identity rather than trusting the token alone:
    // publishing account A's records under B would leak them.
    String? activeAccountId;

    try {
      activeAccountId = await ApiService.currentAccountId();
    } catch (_) {
      activeAccountId = null;
    }

    if (!mounted || generation != _loadGeneration) return;

    if (!historyLoadIsCurrent(
      hasOnlineToken: ApiService.hasOnlineToken,
      loadedAccountId: accountId,
      activeAccountId: activeAccountId,
    )) {
      if (ApiService.hasOnlineToken &&
          activeAccountId != null &&
          activeAccountId.isNotEmpty &&
          activeAccountId != accountId) {
        // Start over for the account that is active now; the old load
        // must never be published.
        _reloadHistory();
      } else {
        setState(() {
          _accountId = null;
          _history = const <TransferHistoryRecord>[];
        });
      }
      return;
    }

    setState(() {
      _accountId = accountId;
      _history = history;
    });
  }

  Future<void> _confirmClearHistory() async {
    final accountId = _accountId;
    if (accountId == null) return;

    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) {
        return AlertDialog(
          title: const Text('Clear transfer history?'),
          content: const Text(
            'This removes completed, failed and cancelled transfer records '
            'for this account. Active transfers are not affected.',
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(context).pop(false),
              child: const Text('Cancel'),
            ),
            TextButton(
              onPressed: () => Navigator.of(context).pop(true),
              child: const Text(
                'Clear',
                style: TextStyle(color: AppColors.danger),
              ),
            ),
          ],
        );
      },
    );

    if (confirmed != true || !mounted) return;

    final cleared = await TransferHistoryStore.instance.clearForAccount(
      accountId,
    );

    if (!mounted) return;

    await _reloadHistory();

    if (!mounted) return;

    final messenger = ScaffoldMessenger.of(context);

    if (cleared) {
      AppSnackBar.show(messenger, 'Transfer history cleared.');
    } else {
      AppSnackBar.error(messenger, 'Could not clear transfer history.');
    }
  }

  @override
  Widget build(BuildContext context) {
    final signedIn = ApiService.hasOnlineToken && _accountId != null;
    final visibleAccountId = _accountId;
    final groups = signedIn
        ? _groupHistory(_history)
        : const <_HistoryGroup>[];

    return Scaffold(
      backgroundColor: AppColors.background,
      appBar: AppBar(
        backgroundColor: AppColors.background,
        elevation: 0,
        title: const Text('Transfers'),
        actions: [
          if (signedIn && _history.isNotEmpty)
            TextButton(
              onPressed: _confirmClearHistory,
              child: const Text(
                'Clear history',
                style: TextStyle(color: AppColors.accent),
              ),
            ),
          ValueListenableBuilder<List<TransferTask>>(
            valueListenable: TransferManager.instance.tasks,
            builder: (context, tasks, _) {
              final hasFinished = tasks.any(
                (t) =>
                    t.isFinished &&
                    _transferVisibleToAccount(t, visibleAccountId),
              );

              return TextButton(
                onPressed: hasFinished
                    ? () => TransferManager.instance
                        .clearFinishedForAccount(visibleAccountId)
                    : null,
                child: const Text(
                  'Clear finished',
                  style: TextStyle(color: AppColors.accent),
                ),
              );
            },
          ),
        ],
      ),
      body: ValueListenableBuilder<List<TransferTask>>(
        valueListenable: TransferManager.instance.tasks,
        builder: (context, tasks, _) {
          final active = tasks
              .where(
                (t) =>
                    t.isActive &&
                    _transferVisibleToAccount(t, visibleAccountId),
              )
              .toList();
          final finished = tasks
              .where(
                (t) =>
                    t.isFinished &&
                    _transferVisibleToAccount(t, visibleAccountId),
              )
              .toList();

          if (active.isEmpty && finished.isEmpty && groups.isEmpty) {
            return const Center(
              // One-shot subtle entrance for the empty state; it plays
              // once when the screen first sees no transfers and never
              // loops. Status is carried by the text, not the motion.
              child: EntranceItem(
                index: 0,
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(
                      LucideIcons.arrowUpDown,
                      size: 44,
                      color: AppColors.textTertiary,
                    ),
                    SizedBox(height: AppSpacing.md),
                    Text(
                      'No transfers yet',
                      style: TextStyle(
                        color: AppColors.textSecondary,
                        fontSize: 14,
                      ),
                    ),
                  ],
                ),
              ),
            );
          }

          return ListView(
            padding: EdgeInsets.fromLTRB(
              AppSpacing.xl,
              AppSpacing.xl,
              AppSpacing.xl,
              AppSpacing.xl + AppTokens.floatingCapsuleHeight,
            ),
            children: [
              if (active.isNotEmpty) ...[
                const _SectionLabel('In progress'),
                const SizedBox(height: AppSpacing.sm),
                // Staggered entrances are capped by AppMotion, and each
                // tile animates ONCE per mount: progress ticks rebuild
                // the tile but reuse its state, so a running transfer
                // never replays the entrance.
                for (final entry in active.asMap().entries)
                  EntranceItem(
                    index: entry.key,
                    child: TransferTile(task: entry.value),
                  ),
                const SizedBox(height: AppSpacing.xl),
              ],
              if (finished.isNotEmpty) ...[
                const _SectionLabel('Completed'),
                const SizedBox(height: AppSpacing.sm),
                for (final entry in finished.asMap().entries)
                  EntranceItem(
                    index: entry.key,
                    child: TransferTile(task: entry.value),
                  ),
              ],
              if (groups.isNotEmpty) ...[
                const SizedBox(height: AppSpacing.xl),
                const _SectionLabel('History'),
                for (final group in groups) ...[
                  Padding(
                    padding: const EdgeInsets.only(
                      top: AppSpacing.md,
                      bottom: AppSpacing.sm,
                    ),
                    child: Text(
                      group.label,
                      style: const TextStyle(
                        color: AppColors.textSecondary,
                        fontSize: 12,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                  for (final entry in group.records.asMap().entries)
                    EntranceItem(
                      index: entry.key,
                      child: _HistoryTile(record: entry.value),
                    ),
                ],
              ],
            ],
          );
        },
      ),
    );
  }
}

/// True only when a completed history load still belongs to the account
/// that is active at publication time. Exposed so the race can be tested
/// without a test-only production delay.
bool historyLoadIsCurrent({
  required bool hasOnlineToken,
  required String? loadedAccountId,
  required String? activeAccountId,
}) {
  return hasOnlineToken &&
      loadedAccountId != null &&
      loadedAccountId.isNotEmpty &&
      loadedAccountId == activeAccountId;
}

/// Live and completed cards belong to the account that enqueued them.
/// Work created while signed out stays in the signed-out view only; it
/// is never inherited by a later account.
bool _transferVisibleToAccount(TransferTask task, String? accountId) {
  final owner = task.ownerAccountId;

  if (owner == null || owner.isEmpty) return accountId == null;

  return accountId != null && owner == accountId;
}

class _HistoryGroup {
  const _HistoryGroup(this.label, this.records);

  final String label;
  final List<TransferHistoryRecord> records;
}

const List<String> _fullMonths = <String>[
  'January',
  'February',
  'March',
  'April',
  'May',
  'June',
  'July',
  'August',
  'September',
  'October',
  'November',
  'December',
];

List<_HistoryGroup> _groupHistory(List<TransferHistoryRecord> records) {
  final sorted = List<TransferHistoryRecord>.from(records)
    ..sort((a, b) => b.sortTime.compareTo(a.sortTime));

  final grouped = <String, List<TransferHistoryRecord>>{};

  for (final record in sorted) {
    final transferTime = record.transferTime;

    String label;

    if (transferTime == null) {
      label = 'Date not recorded';
    } else {
      final local = transferTime.toLocal();
      label = '${_fullMonths[local.month - 1]} ${local.year}';
    }

    grouped.putIfAbsent(label, () => <TransferHistoryRecord>[]).add(record);
  }

  return [
    for (final entry in grouped.entries)
      _HistoryGroup(entry.key, entry.value),
  ];
}

class _SectionLabel extends StatelessWidget {
  const _SectionLabel(this.text);

  final String text;

  @override
  Widget build(BuildContext context) {
    return Text(
      text,
      style: const TextStyle(
        color: AppColors.textPrimary,
        fontWeight: FontWeight.bold,
        fontSize: 15,
      ),
    );
  }
}

/// One live transfer. Tapping the card opens the read-only details
/// sheet; the cancel/clear button keeps its own behaviour and is not
/// moved into the sheet.
class TransferTile extends StatelessWidget {
  const TransferTile({
    super.key,
    required this.task,
    this.onCancel,
  });

  final TransferTask task;

  /// When null, the card cancels through the manager directly.
  final VoidCallback? onCancel;

  IconData get _icon => task.isCloudSave
      ? LucideIcons.cloudUpload
      : task.direction == TransferDirection.upload
          ? LucideIcons.upload
          : LucideIcons.download;

  Color get _statusColor {
    switch (task.status) {
      case TransferStatus.completed:
        return Colors.green;
      case TransferStatus.failed:
        return AppColors.danger;
      case TransferStatus.cancelled:
        return AppColors.textTertiary;
      case TransferStatus.running:
      case TransferStatus.queued:
        return AppColors.accent;
    }
  }

  String get _statusText {
    switch (task.status) {
      case TransferStatus.queued:
        return 'Queued';
      case TransferStatus.running:
        return 'Transferring…';
      case TransferStatus.completed:
        // F10: say where a cloud save went.
        return task.isCloudSave ? (task.notice ?? 'Completed') : 'Completed';
      case TransferStatus.failed:
        return task.error ?? 'Failed';
      case TransferStatus.cancelled:
        return 'Cancelled';
    }
  }

  void _openDetails(BuildContext context) {
    showTransferDetailsSheet(context, TransferDetails.fromTask(task));
  }

  @override
  Widget build(BuildContext context) {
    final showBar =
        task.status == TransferStatus.running ||
        task.status == TransferStatus.queued;
    final showPlans = task.status == TransferStatus.failed &&
        ApiService.isTransferUpgradeResponse(
          task.errorStatusCode,
          task.error ?? '',
          code: task.errorCode,
        );

    return Padding(
      padding: const EdgeInsets.only(bottom: AppSpacing.md),
      child: Material(
        color: Colors.transparent,
        child: Ink(
          decoration: BoxDecoration(
            color: AppColors.surface,
            borderRadius: BorderRadius.circular(AppRadius.lg),
            border: Border.all(color: AppColors.divider),
          ),
          child: InkWell(
            borderRadius: BorderRadius.circular(AppRadius.lg),
            onTap: () => _openDetails(context),
            child: Padding(
              padding: const EdgeInsets.all(AppSpacing.md),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Icon(_icon, color: _statusColor, size: 20),
                      const SizedBox(width: AppSpacing.sm),
                      Expanded(
                        child: Text(
                          task.fileName,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                            color: AppColors.textPrimary,
                            fontSize: 14,
                            fontWeight: FontWeight.w500,
                          ),
                        ),
                      ),
                      if (task.isActive)
                        IconButton(
                          icon: const Icon(
                            LucideIcons.x,
                            color: AppColors.textSecondary,
                            size: 18,
                          ),
                          onPressed: onCancel ??
                              () => TransferManager.instance.cancel(task.id),
                        )
                      else
                        IconButton(
                          icon: const Icon(
                            LucideIcons.trash2,
                            color: AppColors.textSecondary,
                            size: 18,
                          ),
                          onPressed: () =>
                              TransferManager.instance.clearTask(task.id),
                        ),
                    ],
                  ),
                  if (showBar) ...[
                    const SizedBox(height: AppSpacing.sm),
                    ClipRRect(
                      borderRadius: BorderRadius.circular(6),
                      child: LinearProgressIndicator(
                        value: task.progress,
                        backgroundColor: AppColors.divider,
                        valueColor: const AlwaysStoppedAnimation<Color>(
                          AppColors.accent,
                        ),
                        minHeight: 6,
                      ),
                    ),
                    const SizedBox(height: 6),
                  ],
                  Text(
                    task.totalBytes > 0
                        ? '${TransferManager.formatBytes(task.bytesTransferred)}'
                              ' / ${TransferManager.formatBytes(task.totalBytes)}'
                              ' · $_statusText'
                        : _statusText,
                    style: const TextStyle(
                      color: AppColors.textTertiary,
                      fontSize: 12,
                    ),
                  ),
                  if (task.status == TransferStatus.completed &&
                      !task.isCloudSave &&
                      task.notice != null) ...[
                    const SizedBox(height: 6),
                    Text(
                      task.notice!,
                      style: const TextStyle(
                        color: AppColors.textSecondary,
                        fontSize: 12,
                      ),
                    ),
                  ],
                  if (showPlans)
                    TextButton.icon(
                      icon: const Icon(
                        LucideIcons.badgeCheck,
                        color: AppColors.accent,
                        size: 16,
                      ),
                      label: const Text(
                        'See plans',
                        style: TextStyle(color: AppColors.accent),
                      ),
                      onPressed: () async {
                        await UpgradeDialog.forTransferFailure(
                          context,
                          statusCode: task.errorStatusCode,
                          message: task.error ?? '',
                          code: task.errorCode,
                          feature: task.isCloudSave
                              ? 'save a file to the cloud'
                              : task.direction == TransferDirection.upload
                                  ? 'upload a file'
                                  : 'download a file',
                        );
                      },
                    ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// One stored terminal transfer. Same details sheet as a live card, with
/// no cancel or retry action.
class _HistoryTile extends StatelessWidget {
  const _HistoryTile({required this.record});

  final TransferHistoryRecord record;

  IconData get _icon {
    switch (record.transferType) {
      case TransferType.upload:
        return LucideIcons.upload;
      case TransferType.cloudSave:
        return LucideIcons.cloudUpload;
      case TransferType.download:
      case null:
        return LucideIcons.download;
    }
  }

  Color get _statusColor {
    switch (record.status) {
      case TransferStatus.completed:
        return AppColors.success;
      case TransferStatus.failed:
        return AppColors.danger;
      case TransferStatus.cancelled:
        return AppColors.textTertiary;
      case TransferStatus.queued:
      case TransferStatus.running:
        return AppColors.accent;
    }
  }

  String get _meta {
    final parts = <String>[
      record.transferType?.label ?? 'Transfer',
      record.sizeBytes > 0 ? formatBytes(record.sizeBytes) : 'Size not recorded',
      formatTransferDateTime(record.transferTime),
    ];

    return parts.join(' · ');
  }

  String? get _outcome {
    final error = record.error;
    if (error != null && error.isNotEmpty) return error;

    final notice = record.notice;
    if (notice != null && notice.isNotEmpty) return notice;

    return null;
  }

  @override
  Widget build(BuildContext context) {
    final outcome = _outcome;
    final outcomeIsError = record.status == TransferStatus.failed &&
        record.error != null &&
        record.error!.isNotEmpty;

    return Padding(
      padding: const EdgeInsets.only(bottom: AppSpacing.md),
      child: Material(
        color: Colors.transparent,
        child: Ink(
          decoration: BoxDecoration(
            color: AppColors.surface,
            borderRadius: BorderRadius.circular(AppRadius.lg),
            border: Border.all(color: AppColors.divider),
          ),
          child: InkWell(
            borderRadius: BorderRadius.circular(AppRadius.lg),
            onTap: () => showTransferDetailsSheet(
              context,
              TransferDetails.fromRecord(record),
            ),
            child: Padding(
              padding: const EdgeInsets.all(AppSpacing.md),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Icon(_icon, color: _statusColor, size: 20),
                      const SizedBox(width: AppSpacing.sm),
                      Expanded(
                        child: Text(
                          record.fileName,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                            color: AppColors.textPrimary,
                            fontSize: 14,
                            fontWeight: FontWeight.w500,
                          ),
                        ),
                      ),
                      Text(
                        record.status.label,
                        style: TextStyle(
                          color: _statusColor,
                          fontSize: 12,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 4),
                  Text(
                    _meta,
                    style: const TextStyle(
                      color: AppColors.textTertiary,
                      fontSize: 12,
                    ),
                  ),
                  if (outcome != null) ...[
                    const SizedBox(height: 6),
                    Text(
                      outcome,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        color: outcomeIsError
                            ? AppColors.danger
                            : AppColors.textSecondary,
                        fontSize: 12,
                      ),
                    ),
                  ],
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

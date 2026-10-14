// lib/widgets/active_transfer_card.dart
import 'package:flutter/material.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';

import '../models/transfer.dart';
import '../theme/app_colors.dart';
import '../theme/app_tokens.dart';

/// Compact card for one transfer.
///
/// D49: this used to take the display-only `Transfer` model, which
/// carried pre-formatted `speedLabel` / `etaLabel` strings and a stored
/// IconData. Nothing in the app could produce that type from a real
/// transfer, so this card could only ever show mock data. It now takes
/// the engine's [TransferTask] and derives everything it shows.
///
/// Where a figure cannot be computed -- rate before the first sample,
/// ETA with an unknown total -- the card omits it rather than printing
/// a zero or a guess.
class ActiveTransferCard extends StatelessWidget {
  const ActiveTransferCard({
    super.key,
    required this.task,
    this.onCancel,
  });

  final TransferTask task;

  /// Optional. When null, no cancel affordance is shown.
  final VoidCallback? onCancel;

  IconData get _icon {
    switch (task.status) {
      case TransferStatus.completed:
        return LucideIcons.circleCheck;
      case TransferStatus.failed:
        return LucideIcons.circleAlert;
      case TransferStatus.cancelled:
        return LucideIcons.ban;
      case TransferStatus.queued:
      case TransferStatus.running:
        if (task.isCloudSave) return LucideIcons.cloudUpload;
        return task.direction == TransferDirection.upload
            ? LucideIcons.upload
            : LucideIcons.download;
    }
  }

  Color get _accent {
    switch (task.status) {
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

  /// Left-hand detail line.
  String get _primaryDetail {
    switch (task.status) {
      case TransferStatus.queued:
        return 'Waiting';
      case TransferStatus.completed:
        // S6: a note from the laptop (e.g. daily limit now reached)
        // replaces the size, so the user actually sees it.
        final notice = task.notice;
        if (notice != null && notice.isNotEmpty) return notice;
        return task.totalBytes > 0 ? formatBytes(task.totalBytes) : 'Completed';
      case TransferStatus.failed:
        return task.error ?? 'Failed';
      case TransferStatus.cancelled:
        return 'Cancelled';
      case TransferStatus.running:
        if (task.totalBytes > 0) {
          return '${formatBytes(task.bytesTransferred)}'
              ' of ${formatBytes(task.totalBytes)}';
        }
        // Total unknown: report what has moved, and say the total is not
        // known rather than implying a percentage.
        return '${formatBytes(task.bytesTransferred)} transferred';
    }
  }

  /// Right-hand detail line, or null when nothing honest can be said.
  String? get _secondaryDetail {
    if (task.status != TransferStatus.running) return null;

    final rate = formatRate(task.bytesPerSecond);
    final eta = formatEta(task.eta);

    if (rate == null && eta == null) return null;
    if (rate == null) return eta;
    if (eta == null) return rate;
    return '$rate \u00b7 $eta';
  }

  bool get _showBar =>
      task.status == TransferStatus.running ||
      task.status == TransferStatus.queued;

  @override
  Widget build(BuildContext context) {
    final secondary = _secondaryDetail;

    return Container(
      padding: const EdgeInsets.all(AppSpacing.md),
      decoration: BoxDecoration(
        color: AppColors.surface,
        borderRadius: BorderRadius.circular(AppRadius.lg),
        border: Border.all(color: AppColors.divider),
      ),
      child: Row(
        children: [
          Container(
            padding: const EdgeInsets.all(AppSpacing.sm),
            decoration: BoxDecoration(
              color: AppColors.surfaceLight,
              borderRadius: BorderRadius.circular(AppRadius.md),
            ),
            child: Icon(_icon, color: _accent, size: 20),
          ),
          const SizedBox(width: AppSpacing.md),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  task.fileName,
                  style: const TextStyle(
                    color: AppColors.textPrimary,
                    fontWeight: FontWeight.w600,
                    fontSize: 14,
                  ),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
                if (_showBar) ...[
                  const SizedBox(height: AppSpacing.xs),
                  ClipRRect(
                    borderRadius: BorderRadius.circular(2),
                    child: LinearProgressIndicator(
                      // Null progress renders as indeterminate, which is
                      // the truthful display while the size is unknown.
                      value: task.progress,
                      backgroundColor: AppColors.surfaceLight,
                      color: _accent,
                      minHeight: 4,
                    ),
                  ),
                ],
                const SizedBox(height: AppSpacing.xs),
                Row(
                  children: [
                    Expanded(
                      child: Text(
                        _primaryDetail,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          color: AppColors.textTertiary,
                          fontSize: 11,
                        ),
                      ),
                    ),
                    if (secondary != null) ...[
                      const SizedBox(width: AppSpacing.sm),
                      Text(
                        secondary,
                        style: const TextStyle(
                          color: AppColors.textTertiary,
                          fontSize: 11,
                        ),
                      ),
                    ],
                  ],
                ),
              ],
            ),
          ),
          if (onCancel != null && task.isActive) ...[
            const SizedBox(width: AppSpacing.xs),
            IconButton(
              icon: const Icon(
                LucideIcons.x,
                color: AppColors.textSecondary,
                size: 18,
              ),
              onPressed: onCancel,
              tooltip: 'Cancel',
            ),
          ],
        ],
      ),
    );
  }
}

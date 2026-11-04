// lib/screens/transfers_screen.dart
import 'package:flutter/material.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';

import '../services/transfer_manager.dart';
import '../services/api_service.dart';
import '../widgets/upgrade_dialog.dart';
import '../widgets/entrance_item.dart';
import '../theme/app_colors.dart';
import '../theme/app_tokens.dart';

/// Dedicated view of every in-flight and recent transfer.
///
/// Reads the TransferManager singleton, so it always reflects the
/// real queue regardless of which screen started the work.
class TransfersScreen extends StatelessWidget {
  const TransfersScreen({super.key});

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: AppColors.background,
      appBar: AppBar(
        backgroundColor: AppColors.background,
        elevation: 0,
        title: const Text('Transfers'),
        actions: [
          ValueListenableBuilder<List<TransferTask>>(
            valueListenable: TransferManager.instance.tasks,
            builder: (context, tasks, _) {
              final hasFinished = tasks.any((t) => t.isFinished);

              return TextButton(
                onPressed: hasFinished
                    ? TransferManager.instance.clearFinished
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
          if (tasks.isEmpty) {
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

          final active = tasks.where((t) => t.isActive).toList();
          final finished = tasks.where((t) => t.isFinished).toList();

          return ListView(
            padding: const EdgeInsets.all(AppSpacing.xl),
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
                    child: _TransferTile(task: entry.value),
                  ),
                const SizedBox(height: AppSpacing.xl),
              ],
              if (finished.isNotEmpty) ...[
                const _SectionLabel('Completed'),
                const SizedBox(height: AppSpacing.sm),
                for (final entry in finished.asMap().entries)
                  EntranceItem(
                    index: entry.key,
                    child: _TransferTile(task: entry.value),
                  ),
              ],
            ],
          );
        },
      ),
    );
  }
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

class _TransferTile extends StatelessWidget {
  const _TransferTile({required this.task});

  final TransferTask task;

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

    return Container(
      margin: const EdgeInsets.only(bottom: AppSpacing.md),
      padding: const EdgeInsets.all(AppSpacing.md),
      decoration: BoxDecoration(
        color: AppColors.surface,
        borderRadius: BorderRadius.circular(AppRadius.lg),
        border: Border.all(color: AppColors.divider),
      ),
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
                  onPressed: () =>
                      TransferManager.instance.cancel(task.id),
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
    );
  }
}
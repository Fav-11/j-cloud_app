// lib/screens/transfer_details_sheet.dart
//
// Feature 7: read-only details for one transfer.
//
// The same sheet is opened from an active transfer card and from a
// historical record. It never offers Cancel or Retry: those belong to
// the live card and to the queue, and a historical record is immutable.
//
// Paths shown here are personal data. They are rendered locally only;
// nothing in this file logs or transmits them.

import 'package:flutter/material.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';

import '../models/transfer.dart';
import '../services/transfer_history_store.dart';
import '../theme/app_colors.dart';
import '../theme/app_tokens.dart';

/// Values the sheet displays, independent of whether they came from a
/// live task or a stored record.
class TransferDetails {
  const TransferDetails({
    required this.fileName,
    this.sizeBytes = -1,
    this.transferType,
    this.status,
    this.startedAt,
    this.finishedAt,
    this.sourcePath,
    this.destinationPath,
    this.destinationSaved,
    this.error,
    this.notice,
    this.cloudProvider,
    this.destinationLabel,
  });

  final String fileName;
  final int sizeBytes;
  final TransferType? transferType;
  final TransferStatus? status;
  final DateTime? startedAt;
  final DateTime? finishedAt;
  final String? sourcePath;
  final String? destinationPath;
  final bool? destinationSaved;
  final String? error;
  final String? notice;
  final String? cloudProvider;
  final String? destinationLabel;

  DateTime? get transferTime => finishedAt ?? startedAt;

  factory TransferDetails.fromTask(TransferTask task) {
    return TransferDetails(
      fileName: task.fileName,
      sizeBytes: task.totalBytes,
      transferType: task.transferType,
      status: task.status,
      startedAt: task.startedAt,
      finishedAt: task.finishedAt,
      sourcePath: task.sourcePath,
      destinationPath: task.destinationPath,
      destinationSaved: task.destinationSaved,
      error: task.error,
      notice: task.notice,
      cloudProvider: task.cloudProvider,
      destinationLabel: task.destinationLabel,
    );
  }

  factory TransferDetails.fromRecord(TransferHistoryRecord record) {
    return TransferDetails(
      fileName: record.fileName,
      sizeBytes: record.sizeBytes,
      transferType: record.transferType,
      status: record.status,
      startedAt: record.startedAt,
      finishedAt: record.finishedAt,
      sourcePath: record.sourcePath,
      destinationPath: record.destinationPath,
      destinationSaved: record.destinationSaved,
      error: record.error,
      notice: record.notice,
      cloudProvider: record.cloudProvider,
      destinationLabel: record.destinationLabel,
    );
  }
}

/// Shown for any field an older or incomplete record did not store.
const String notRecorded = 'Not recorded';

/// Opens the read-only details sheet.
Future<void> showTransferDetailsSheet(
  BuildContext context,
  TransferDetails details,
) {
  return showModalBottomSheet<void>(
    context: context,
    backgroundColor: AppColors.surface,
    isScrollControlled: true,
    shape: const RoundedRectangleBorder(
      borderRadius: BorderRadius.vertical(
        top: Radius.circular(AppRadius.xl),
      ),
    ),
    builder: (_) => TransferDetailsSheet(details: details),
  );
}

/// The sheet body. Public so widget tests can render it directly; the
/// app always opens it through [showTransferDetailsSheet].
class TransferDetailsSheet extends StatelessWidget {
  const TransferDetailsSheet({
    super.key,
    required this.details,
  });

  final TransferDetails details;

  IconData get _icon {
    switch (details.status) {
      case TransferStatus.completed:
        return LucideIcons.circleCheck;
      case TransferStatus.failed:
        return LucideIcons.circleAlert;
      case TransferStatus.cancelled:
        return LucideIcons.ban;
      case TransferStatus.queued:
      case TransferStatus.running:
      case null:
        if (details.transferType == TransferType.cloudSave) {
          return LucideIcons.cloudUpload;
        }
        if (details.transferType == TransferType.upload) {
          return LucideIcons.upload;
        }
        return LucideIcons.download;
    }
  }

  Color get _iconColor {
    switch (details.status) {
      case TransferStatus.completed:
        return AppColors.success;
      case TransferStatus.failed:
        return AppColors.danger;
      case TransferStatus.cancelled:
        return AppColors.textTertiary;
      case TransferStatus.queued:
      case TransferStatus.running:
      case null:
        return AppColors.accent;
    }
  }

  @override
  Widget build(BuildContext context) {
    final maxHeight = MediaQuery.sizeOf(context).height * 0.85;

    return SafeArea(
      top: false,
      child: ConstrainedBox(
        constraints: BoxConstraints(maxHeight: maxHeight),
        child: SingleChildScrollView(
          padding: const EdgeInsets.fromLTRB(
            AppSpacing.xl,
            AppSpacing.md,
            AppSpacing.xl,
            AppSpacing.xl,
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Center(
                child: Container(
                  width: 40,
                  height: 4,
                  decoration: BoxDecoration(
                    color: AppColors.divider,
                    borderRadius: BorderRadius.circular(2),
                  ),
                ),
              ),
              const SizedBox(height: AppSpacing.lg),
              Row(
                children: [
                  Icon(_icon, color: _iconColor, size: 22),
                  const SizedBox(width: AppSpacing.sm),
                  const Expanded(
                    child: Text(
                      'Transfer details',
                      style: TextStyle(
                        color: AppColors.textPrimary,
                        fontSize: 18,
                        fontWeight: FontWeight.bold,
                      ),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: AppSpacing.lg),
              _DetailRow(
                label: 'File name',
                value: _present(details.fileName),
                emphasize: true,
              ),
              _DetailRow(
                label: 'Size',
                value: details.sizeBytes > 0
                    ? formatBytes(details.sizeBytes)
                    : notRecorded,
              ),
              _DetailRow(
                label: 'Transfer type',
                value: details.transferType?.label ?? notRecorded,
              ),
              _DetailRow(
                label: 'Date and time',
                value: formatTransferDateTime(details.transferTime),
              ),
              _DetailRow(
                label: 'Source path',
                value: _present(details.sourcePath),
              ),
              _DetailRow(
                label: 'Destination path',
                value: _present(details.destinationPath),
              ),
              _DetailRow(
                label: 'Status',
                value: details.status?.label ?? notRecorded,
                valueColor: _iconColor,
              ),
              if (details.destinationSaved != null)
                _DetailRow(
                  label: 'Destination saved',
                  value: details.destinationSaved! ? 'Yes' : 'No',
                ),
              if (details.cloudProvider != null)
                _DetailRow(
                  label: 'Cloud provider',
                  value: _present(details.cloudProvider),
                ),
              if (details.destinationLabel != null)
                _DetailRow(
                  label: 'Cloud folder',
                  value: _present(details.destinationLabel),
                ),
              if (details.error != null && details.error!.isNotEmpty)
                _DetailRow(
                  label: 'Error',
                  value: details.error!,
                  valueColor: AppColors.danger,
                ),
              if (details.notice != null && details.notice!.isNotEmpty)
                _DetailRow(
                  label: 'Notice',
                  value: details.notice!,
                ),
            ],
          ),
        ),
      ),
    );
  }

  static String _present(String? value) {
    if (value == null || value.isEmpty) return notRecorded;
    return value;
  }
}

const List<String> _shortMonths = <String>[
  'Jan',
  'Feb',
  'Mar',
  'Apr',
  'May',
  'Jun',
  'Jul',
  'Aug',
  'Sep',
  'Oct',
  'Nov',
  'Dec',
];

/// Local date and time label, or [notRecorded] when the record has none.
String formatTransferDateTime(DateTime? value) {
  if (value == null) return notRecorded;

  final local = value.toLocal();
  final hour = local.hour.toString().padLeft(2, '0');
  final minute = local.minute.toString().padLeft(2, '0');

  return '${local.day} ${_shortMonths[local.month - 1]} ${local.year}, '
      '$hour:$minute';
}

class _DetailRow extends StatelessWidget {
  const _DetailRow({
    required this.label,
    required this.value,
    this.emphasize = false,
    this.valueColor,
  });

  final String label;
  final String value;
  final bool emphasize;
  final Color? valueColor;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(bottom: AppSpacing.md),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            label,
            style: const TextStyle(
              color: AppColors.textTertiary,
              fontSize: 11,
              fontWeight: FontWeight.w600,
              letterSpacing: 0.4,
            ),
          ),
          const SizedBox(height: 3),
          Text(
            value,
            style: TextStyle(
              color: valueColor ?? AppColors.textPrimary,
              fontSize: emphasize ? 15 : 14,
              fontWeight: emphasize ? FontWeight.w600 : FontWeight.w400,
              height: 1.35,
            ),
          ),
        ],
      ),
    );
  }
}

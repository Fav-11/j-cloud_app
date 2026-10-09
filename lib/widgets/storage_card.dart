import 'package:flutter/material.dart';
import '../theme/app_colors.dart';
import '../theme/app_tokens.dart';

/// Disk usage of the LAPTOP that hosts My Cloud.
///
/// NAMING NOTE: the figure below is the hosting laptop's whole-disk
/// usage (shutil.disk_usage on the root drive), NOT the space used by
/// My Cloud's shared folders. It is labelled accordingly so it is not
/// misread as a My Cloud quota. A cloud-only figure is a separate,
/// server-side change.
class StorageCard extends StatelessWidget {
  final double usedGb;
  final double totalGb;

  /// Whether a real figure was received. When false the card says so
  /// rather than showing a fabricated total.
  final bool hasData;

  const StorageCard({
    super.key,
    required this.usedGb,
    required this.totalGb,
    this.hasData = true,
  });

  @override
  Widget build(BuildContext context) {
    // Prevent division by zero.
    final double ratio = totalGb > 0 ? (usedGb / totalGb).clamp(0.0, 1.0) : 0.0;

    return Container(
      padding: const EdgeInsets.all(AppSpacing.xl),
      decoration: BoxDecoration(
        color: AppColors.surface,
        borderRadius: BorderRadius.circular(AppRadius.xl),
        border: Border.all(
          color: AppColors.divider,
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              const Text(
                'Laptop disk',
                style: TextStyle(
                  color: AppColors.textSecondary,
                  fontSize: 14,
                ),
              ),
              if (hasData)
                Text(
                  '${(ratio * 100).toStringAsFixed(1)}%',
                  style: const TextStyle(
                    color: AppColors.accent,
                    fontWeight: FontWeight.bold,
                    fontSize: 14,
                  ),
                ),
            ],
          ),
          const SizedBox(height: AppSpacing.md),
          ClipRRect(
            borderRadius: BorderRadius.circular(AppRadius.full),
            child: LinearProgressIndicator(
              value: hasData ? ratio : 0.0,
              minHeight: 10,
              backgroundColor: AppColors.surfaceLight,
              color: AppColors.accent,
            ),
          ),
          const SizedBox(height: AppSpacing.md),
          Text(
            hasData
                ? '${usedGb.toStringAsFixed(1)} GB of ${totalGb.toStringAsFixed(1)} GB used on this laptop'
                : 'Disk usage unavailable',
            style: const TextStyle(
              color: AppColors.textPrimary,
              fontWeight: FontWeight.w600,
              fontSize: 15,
            ),
          ),
        ],
      ),
    );
  }
}

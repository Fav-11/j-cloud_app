import 'package:flutter/material.dart';
import 'package:flutter_svg/flutter_svg.dart';

/// Provider artwork supplied by the project owner. Never tint these logos.
enum AppBrand { google, googleDrive, oneDrive, apple }

class BrandIcon extends StatelessWidget {
  const BrandIcon({
    super.key,
    required this.brand,
    this.size = 24,
  });

  final AppBrand brand;
  final double size;

  @override
  Widget build(BuildContext context) {
    if (brand == AppBrand.oneDrive) {
      return SvgPicture.asset(
        'assets/brands/onedrive.svg',
        width: size,
        height: size,
        fit: BoxFit.contain,
        semanticsLabel: 'OneDrive',
      );
    }

    if (brand == AppBrand.apple) {
      return SvgPicture.asset(
        'assets/brands/apple.svg',
        width: size,
        height: size,
        fit: BoxFit.contain,
        semanticsLabel: 'Apple',
      );
    }

    final isDrive = brand == AppBrand.googleDrive;
    return Image.asset(
      isDrive ? 'assets/brands/google_drive.webp' : 'assets/brands/google.webp',
      width: size,
      height: size,
      fit: BoxFit.contain,
      semanticLabel: isDrive ? 'Google Drive' : 'Google',
    );
  }
}

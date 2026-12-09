// lib/screens/file_viewer_screen.dart
//
// Renders a file from the laptop WITHOUT downloading it.
//
// The laptop streams the file inline with a correct media type.
// Nothing is written to phone storage, and no download quota is
// consumed — that is the entire point of the preview endpoint.
//
// Images use Flutter's built-in widgets, which accept headers and
// therefore work directly against the authenticated preview URL.
// Video uses video_player, which also accepts an httpHeaders map.
// Text files are read with a capped byte range and shown as
// selectable plain text.
// PDFs (up to 50 MB) are fetched into the phone's temporary folder,
// shown with pdfx, and deleted when the screen closes.
//
// Plans (F1): images, PDFs and text on Basic and Premium; video on
// Premium. Every type without a viewer gets a "Download instead"
// button.

import 'dart:io';

import 'package:flutter/material.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';
import 'package:path_provider/path_provider.dart';
import 'package:pdfx/pdfx.dart';
import 'package:video_player/video_player.dart';

import '../models/app_file.dart';
import '../services/api_service.dart';
import '../services/download_location_service.dart';
import '../services/transfer_manager.dart';
import '../theme/app_colors.dart';
import '../theme/app_tokens.dart';
import '../widgets/app_snack_bar.dart';
import '../widgets/upgrade_dialog.dart';

class FileViewerScreen extends StatefulWidget {
  const FileViewerScreen({super.key, required this.file});

  final AppFile file;

  @override
  State<FileViewerScreen> createState() => _FileViewerScreenState();
}

class _FileViewerScreenState extends State<FileViewerScreen> {
  PreviewKind _kind = PreviewKind.other;

  // True until the laptop has answered the preview check.
  bool _checking = true;

  bool _blocked = false;
  bool _failed = false;
  bool _unsupported = false;

  // Video state. Null for every non-video file.
  VideoPlayerController? _video;
  // S9: the address the player opened, released on close.
  String? _videoUrl;
  bool _videoReady = false;

  // Text state. Null for every non-text file.
  String? _text;
  bool _textTruncated = false;
  String? _failureMessage;

  // PDF state. Null for every non-PDF file.
  PdfControllerPinch? _pdf;
  String? _pdfPath;
  int _pdfPage = 1;
  int? _pdfPages;

  static const _pdfTempPrefix = 'jcloud_preview_';

  @override
  void initState() {
    super.initState();

    _kind = _classify(widget.file.name);

    // Types with no viewer in the app go straight to the Download
    // offer; there is nothing to ask the laptop. Set directly, not
    // through setState, because initState has not finished yet.
    if (_kind == PreviewKind.other) {
      _checking = false;
      _unsupported = true;
      return;
    }

    _open();
  }

  @override
  void dispose() {
    // Always dispose the controller. A leaked VideoPlayerController
    // keeps a platform texture alive and, on some Android devices,
    // holds an audio focus session open after leaving the screen.
    _video?.dispose();

    if (_videoUrl != null) ApiService.releaseVideoUrl(_videoUrl!);

    // The PDF was only fetched to be shown; never leave it on the
    // phone after the screen closes.
    _pdf?.dispose();
    _deletePdfFile(_pdfPath);

    super.dispose();
  }

  static void _deletePdfFile(String? path) {
    if (path == null) return;
    try {
      final f = File(path);
      if (f.existsSync()) f.deleteSync();
    } catch (_) {}
  }

  // ------------------------------------------------------------
  // Classification
  // ------------------------------------------------------------
  //
  // Deliberately extension-based and local, mirroring the
  // backend's own classification in server.py (preview_file). If
  // they ever disagree, the worst case is the client tries a
  // preview the server refuses, and the server's answer is what
  // the UI acts on.

  static const _imageExts = {
    'jpg', 'jpeg', 'png', 'gif', 'webp', 'bmp', 'heic', 'heif',
  };

  static const _videoExts = {
    'mp4', 'webm', 'mov', 'm4v', 'mkv', 'avi',
  };

  static const _textExts = {
    'txt', 'md', 'csv', 'log', 'json', 'xml', 'yaml', 'yml',
    'ini', 'cfg', 'conf', 'py', 'dart', 'js', 'ts', 'html', 'css',
  };

  PreviewKind _classify(String name) {
    final dot = name.lastIndexOf('.');

    if (dot == -1 || dot == name.length - 1) {
      return PreviewKind.other;
    }

    final ext = name.substring(dot + 1).toLowerCase();

    if (_imageExts.contains(ext)) return PreviewKind.image;
    if (_videoExts.contains(ext)) return PreviewKind.video;
    if (_textExts.contains(ext)) return PreviewKind.text;
    if (ext == 'pdf') return PreviewKind.pdf;

    return PreviewKind.other;
  }

  // ------------------------------------------------------------
  // Open
  // ------------------------------------------------------------

  Future<void> _open() async {
    // Ask the laptop first. This is what turns a plan limit into a
    // clean "upgrade" state rather than a broken image widget. The
    // check is a HEAD request, so no file data is transferred.
    final access = await ApiService.checkPreviewAccess(widget.file.path);

    if (!mounted) return;

    switch (access) {
      case PreviewAccess.planLimit:
        setState(() {
          _checking = false;
          _blocked = true;
        });
        return;

      case PreviewAccess.unsupported:
        setState(() {
          _checking = false;
          _unsupported = true;
        });
        return;

      case PreviewAccess.failed:
        setState(() {
          _checking = false;
          _failed = true;
        });
        return;

      case PreviewAccess.allowed:
        break;
    }

    if (_kind == PreviewKind.video) {
      setState(() => _checking = false);
      await _startVideo();
      return;
    }

    if (_kind == PreviewKind.text) {
      await _loadText();
      return;
    }

    if (_kind == PreviewKind.pdf) {
      await _loadPdf();
      return;
    }

    // Images render directly from the URL, so there is nothing
    // further to start.
    setState(() => _checking = false);
  }

  Future<void> _startVideo() async {
    // S9: on Wi-Fi this is a 127.0.0.1 pass-through address.
    final url = await ApiService.videoUrl(widget.file.path);

    _videoUrl = url;

    final controller = VideoPlayerController.networkUrl(
      Uri.parse(url),
      // The preview route is behind require_auth on the laptop, so
      // the request needs the same bearer token as every other call.
      httpHeaders: ApiService.previewHeaders,
    );

    try {
      await controller.initialize();
    } catch (e) {
      await controller.dispose();

      if (!mounted) return;
      setState(() => _failed = true);
      return;
    }

    if (!mounted) {
      await controller.dispose();
      return;
    }

    _video = controller;

    setState(() => _videoReady = true);

    // Autoplay on open. The user tapped a video; they meant to
    // watch it.
    await controller.play();
  }

  Future<void> _loadText() async {
    final result = await ApiService.fetchPreviewText(widget.file.path);

    if (!mounted) return;

    final preview = result.data;

    setState(() {
      _checking = false;

      if (result.isSuccess && preview != null) {
        _text = preview.text;
        _textTruncated = preview.truncated;
      } else {
        _failureMessage = result.failure?.message;
        _failed = true;
      }
    });
  }

  Future<void> _loadPdf() async {
    final String path;

    try {
      final dir = await getTemporaryDirectory();

      // Remove previews left behind if the app was closed while a
      // PDF was open (dispose never ran).
      try {
        for (final entity in dir.listSync()) {
          final name = entity.uri.pathSegments.isEmpty
              ? ''
              : entity.uri.pathSegments.last;
          if (entity is File && name.startsWith(_pdfTempPrefix)) {
            entity.deleteSync();
          }
        }
      } catch (_) {}

      path = '${dir.path}/$_pdfTempPrefix'
          '${DateTime.now().microsecondsSinceEpoch}.pdf';
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _checking = false;
        _failed = true;
      });
      return;
    }

    final result = await ApiService.fetchPreviewFile(widget.file.path, path);

    if (!mounted) {
      _deletePdfFile(path);
      return;
    }

    if (!result.isSuccess) {
      _deletePdfFile(path);
      setState(() {
        _checking = false;
        _failureMessage = result.failure?.message;
        _failed = true;
      });
      return;
    }

    setState(() {
      _pdfPath = path;
      _pdf = PdfControllerPinch(document: PdfDocument.openFile(path));
      _checking = false;
    });
  }

  // ------------------------------------------------------------
  // Download fallback
  // ------------------------------------------------------------
  //
  // Same queue as the Download action in the file details sheet,
  // so the file appears in Transfers with progress and cancel.

  Future<void> _download() async {
    final messenger = ScaffoldMessenger.of(context);

    final locationState = await DownloadLocationService.state();

    if (locationState != DownloadLocationState.usable) {
      final message = DownloadLocationService.messageFor(locationState);
      if (locationState == DownloadLocationState.none) {
        AppSnackBar.show(messenger, message);
      } else {
        AppSnackBar.error(messenger, message);
      }
      return;
    }

    try {
      final directory = await getApplicationDocumentsDirectory();

      final savePath = '${directory.path}/${widget.file.name}';

      TransferManager.instance.enqueueDownload(
        filePath: widget.file.path,
        fileName: widget.file.name,
        savePath: savePath,
      );

      AppSnackBar.show(messenger, 'Downloading ${widget.file.name}…');
    } catch (e) {
      AppSnackBar.error(messenger, 'Download error: $e');
    }
  }

  // ------------------------------------------------------------
  // Build
  // ------------------------------------------------------------

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: Colors.black,
      appBar: AppBar(
        backgroundColor: Colors.black,
        foregroundColor: Colors.white,
        title: Text(
          widget.file.name,
          overflow: TextOverflow.ellipsis,
        ),
      ),
      body: Center(child: _buildBody()),
    );
  }

  Widget _buildBody() {
    if (_checking) {
      return const CircularProgressIndicator(
        color: AppColors.accent,
      );
    }

    if (_blocked) return _buildBlocked();
    if (_failed) return _buildFailed();
    if (_unsupported) return _buildUnsupported();

    switch (_kind) {
      case PreviewKind.image:
        return _buildImage();

      case PreviewKind.video:
        return _buildVideo();

      case PreviewKind.text:
        return _buildText();

      case PreviewKind.pdf:
        return _buildPdf();

      case PreviewKind.other:
        return _buildUnsupported();
    }
  }

  Widget _buildPdf() {
    final controller = _pdf;

    if (controller == null) {
      return const CircularProgressIndicator(
        color: AppColors.accent,
      );
    }

    final pages = _pdfPages;

    return Column(
      children: [
        Expanded(
          child: PdfViewPinch(
            controller: controller,
            onDocumentLoaded: (document) {
              if (!mounted) return;
              setState(() => _pdfPages = document.pagesCount);
            },
            onPageChanged: (page) {
              if (!mounted) return;
              setState(() => _pdfPage = page);
            },
            onDocumentError: (error) {
              // A damaged or password-protected PDF. Fall back to
              // the download offer rather than a blank screen.
              if (!mounted) return;
              setState(() {
                _failureMessage = 'This PDF could not be opened '
                    'in the app. You can download it instead.';
                _failed = true;
              });
            },
          ),
        ),
        if (pages != null)
          Padding(
            padding: const EdgeInsets.all(AppSpacing.sm),
            child: Text(
              'Page $_pdfPage of $pages',
              style: const TextStyle(
                color: AppColors.textSecondary,
                fontSize: 12,
              ),
            ),
          ),
      ],
    );
  }

  Widget _buildImage() {
    return InteractiveViewer(
      // Pinch-zoom and pan. On a photo, zoom is the difference
      // between "I can see it" and "I can read it".
      minScale: 0.8,
      maxScale: 5.0,
      child: Image.network(
        ApiService.previewUrl(widget.file.path),
        headers: ApiService.previewHeaders,
        fit: BoxFit.contain,
        loadingBuilder: (context, child, progress) {
          if (progress == null) return child;

          return const CircularProgressIndicator(
            color: AppColors.accent,
          );
        },
        errorBuilder: (context, error, stack) {
          return _message(
            icon: LucideIcons.imageOff,
            title: 'Could not load this image',
            body: 'Your laptop did not send a preview.',
            offerDownload: true,
          );
        },
      ),
    );
  }

  Widget _buildVideo() {
    final controller = _video;

    if (!_videoReady || controller == null) {
      return const CircularProgressIndicator(
        color: AppColors.accent,
      );
    }

    return Column(
      mainAxisAlignment: MainAxisAlignment.center,
      children: [
        AspectRatio(
          aspectRatio: controller.value.aspectRatio,
          child: Stack(
            alignment: Alignment.center,
            children: [
              VideoPlayer(controller),
              _buildVideoControls(controller),
            ],
          ),
        ),
        const SizedBox(height: AppSpacing.lg),
        _buildScrubber(controller),
      ],
    );
  }

  Widget _buildVideoControls(VideoPlayerController controller) {
    return ValueListenableBuilder<VideoPlayerValue>(
      valueListenable: controller,
      builder: (context, value, _) {
        // A tap anywhere on the video toggles play/pause.
        return GestureDetector(
          onTap: () {
            setState(() {
              value.isPlaying ? controller.pause() : controller.play();
            });
          },
          child: AnimatedOpacity(
            // Hide the button while playing so it does not sit over
            // the picture; show it when paused so the affordance is
            // obvious.
            opacity: value.isPlaying ? 0.0 : 1.0,
            duration: const Duration(milliseconds: 180),
            child: Container(
              decoration: const BoxDecoration(
                color: Colors.black54,
                shape: BoxShape.circle,
              ),
              padding: const EdgeInsets.all(14),
              child: const Icon(
                LucideIcons.play,
                color: Colors.white,
                size: 40,
              ),
            ),
          ),
        );
      },
    );
  }

  Widget _buildScrubber(VideoPlayerController controller) {
    return Padding(
      padding: const EdgeInsets.symmetric(
        horizontal: AppSpacing.lg,
      ),
      child: ValueListenableBuilder<VideoPlayerValue>(
        valueListenable: controller,
        builder: (context, value, _) {
          final duration = value.duration;

          // Guard the zero-duration case: a stream that has not
          // reported its length yet divides by zero here.
          if (duration.inMilliseconds == 0) {
            return const SizedBox(height: 24);
          }

          return VideoProgressIndicator(
            controller,
            allowScrubbing: true,
            colors: const VideoProgressColors(
              playedColor: AppColors.accent,
              bufferedColor: Colors.white24,
              backgroundColor: Colors.white10,
            ),
          );
        },
      ),
    );
  }

  Widget _buildText() {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (_textTruncated)
          Container(
            color: AppColors.surface,
            padding: const EdgeInsets.all(AppSpacing.md),
            child: const Text(
              'Showing the first 512 KB. '
              'Download the file to see all of it.',
              style: TextStyle(
                color: AppColors.textSecondary,
                fontSize: 12,
              ),
            ),
          ),
        Expanded(
          child: SingleChildScrollView(
            padding: const EdgeInsets.all(AppSpacing.lg),
            child: SelectableText(
              _text ?? '',
              style: const TextStyle(
                color: Colors.white,
                fontSize: 13,
                height: 1.4,
                fontFamily: 'monospace',
              ),
            ),
          ),
        ),
      ],
    );
  }

  Widget _buildBlocked() {
    return _message(
      icon: LucideIcons.badgeCheck,
      title: 'Premium required',
      body: 'Video playback is part of Premium. '
          'Basic includes images, PDFs and text files.',
      upgrade: () => UpgradeDialog.show(
        context,
        target: UpgradeTarget.premium,
        // F4: the dialog reads "You tried to <feature>."
        feature: 'view a video',
        reason: 'Video playback streams large files, so it is '
            'part of Premium. Basic includes images, PDFs and '
            'text files.',
      ),
      offerDownload: true,
    );
  }

  Widget _buildFailed() {
    return _message(
      icon: LucideIcons.circleAlert,
      title: 'Could not open this file',
      body: _failureMessage ??
          'Your laptop did not send a preview. '
              'You can still download it.',
      offerDownload: true,
    );
  }

  Widget _buildUnsupported() {
    // No in-app viewer for this type. Rather than a dead end, say
    // so and offer the operation that DOES work.
    return _message(
      icon: LucideIcons.file,
      title: 'No preview for this file type',
      body: 'You can download this file instead.',
      offerDownload: true,
    );
  }

  Widget _message({
    required IconData icon,
    required String title,
    required String body,
    VoidCallback? upgrade,
    bool offerDownload = false,
  }) {
    return Padding(
      padding: const EdgeInsets.all(AppSpacing.xxl),
      child: Column(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          Icon(icon, color: AppColors.accent, size: 44),
          const SizedBox(height: AppSpacing.lg),
          Text(
            title,
            textAlign: TextAlign.center,
            style: const TextStyle(
              color: Colors.white,
              fontSize: 17,
              fontWeight: FontWeight.w600,
            ),
          ),
          const SizedBox(height: AppSpacing.sm),
          Text(
            body,
            textAlign: TextAlign.center,
            style: const TextStyle(
              color: AppColors.textSecondary,
              fontSize: 13,
            ),
          ),
          if (upgrade != null) ...[
            const SizedBox(height: AppSpacing.xl),
            ElevatedButton(
              onPressed: upgrade,
              style: ElevatedButton.styleFrom(
                backgroundColor: AppColors.accent,
                foregroundColor: Colors.black,
              ),
              child: const Text('Upgrade to Premium'),
            ),
          ],
          if (offerDownload) ...[
            const SizedBox(height: AppSpacing.md),
            TextButton.icon(
              onPressed: _download,
              style: TextButton.styleFrom(
                foregroundColor: AppColors.accent,
              ),
              icon: const Icon(LucideIcons.download),
              label: const Text('Download instead'),
            ),
          ],
        ],
      ),
    );
  }
}

/// What kind of preview this file can have.
enum PreviewKind { image, video, text, pdf, other }

// 2026-12-19
import 'dart:io';
import 'dart:math';

import 'package:file_selector/file_selector.dart';
import 'package:fl_chart/fl_chart.dart';
import 'package:flutter/gestures.dart'; // For mouse events
import 'package:flutter/material.dart';
import 'package:intl/intl.dart';
import 'package:url_launcher/url_launcher.dart'; // For right-click 'open in explorer'

import 'format_bytes.dart';
import 'models/snapshot.dart';
import 'scanner.dart';
import 'services/recent_scans_service.dart';
import 'services/snapshot_service.dart';
import 'services/disk_service.dart';
import 'services/logger_service.dart';


/// One independent pie: its own scan, snapshot view and dashboard.
class PiePane extends StatefulWidget {
  const PiePane({super.key, required this.onTitleChanged, this.onClose});

  final ValueChanged<String> onTitleChanged;

  /// Null hides the close button (the last pie cannot be closed).
  final VoidCallback? onClose;

  @override
  State<PiePane> createState() => _PiePaneState();
}

class _PiePaneState extends State<PiePane> {
  /// Bumped when recents or snapshots change, so every pane reloads its lists.
  static final ValueNotifier<int> _dataRevision = ValueNotifier(0);

  String _title = '';
  String _snapshotId = '';

  // State variables

  FileNode? _liveRootNode; // Holds the result of a fresh scan
  FileNode? _snapshotRootNode; // Holds the loaded snapshot
  Snapshot? _snapshot; // The snapshot being viewed, for its stored stats
  FileNode? _partialRootNode; // What a running scan has found so far
  bool _isViewingSnapshot = false;
  
  // Interaction State
  int _hoveredIndex = -1;
  Offset _mousePos = Offset.zero;


  bool _isLoading = false;
  String? _scanStatusMessage; // "Scanning complete took X minutes"
  int _scannedCount = 0;
  int _scannedFileCount = 0;
  int _scannedFolderCount = 0;
  String _scanCurrentPath = '';
  bool _scanIsVolumeRoot = false;

  
  final DiskScanner _scanner = DiskScanner();
  final DiskService _diskService = DiskService();
  final LoggerService _logger = LoggerService();

  final SnapshotService _snapshotService = SnapshotService();
  final RecentScansService _recentScansService = RecentScansService();

  DiskUsage? _currentDiskUsage;

  List<String> _recentScans = [];
  List<Snapshot> _recentSnapshots = [];



  // Timer
  Stopwatch? _scanTimer;

  // Helpers
  // Synthetic slice names used when a whole volume was scanned
  static const String _kFreeSpaceName = "Free Space";
  static const String _kOutsideScanName = "Outside Scan";

  // Returns the node currently being displayed
  FileNode? get _displayRootNode => _isLoading
      ? _partialRootNode
      : _isViewingSnapshot
          ? _snapshotRootNode
          : _liveRootNode;

  // Disk stats that belong to what is displayed: stored ones for a snapshot.
  DiskUsage? get _displayUsage {
    if (_isLoading) return null;
    if (!_isViewingSnapshot) return _currentDiskUsage;
    final total = _snapshot?.diskTotalSpace;
    final free = _snapshot?.diskFreeSpace;
    if (total == null || free == null) return null;
    return DiskUsage(totalSpace: total, freeSpace: free);
  }

  bool get _displayIsVolumeRoot => _isViewingSnapshot
      ? (_snapshot?.isVolumeRoot ?? false)
      : _scanIsVolumeRoot;

  void _viewSnapshot(Snapshot s) {
    setState(() {
      _snapshot = s;
      _snapshotRootNode = s.rootNode;
      _isViewingSnapshot = true;
      _snapshotId = s.id;
      _scanStatusMessage =
          "Viewing Snapshot: ${s.id} (${DateFormat.yMMMd().add_jm().format(s.scanDate)})";
    });
  }

  // Processed children for display (Files grouped)
  List<FileNode> get _processedChildren {
    final root = _displayRootNode;
    if (root == null) return [];

    final folders = root.children.where((c) => !c.isFile).toList();
    final files = root.children.where((c) => c.isFile && !c.name.startsWith("Others")).toList();
    final others = root.children.where((c) => c.isFile && c.name.startsWith("Others")).toList();
    folders.addAll(others);

    if (files.isNotEmpty) {
      final totalFileSize = files.fold<int>(0, (sum, item) => sum + item.size);
      final filesNode = FileNode(
        path: root.path, // Logical path
        name: "Files", // Group name
        size: totalFileSize,
        isFile: true, // Treat as file-like for icon
        children: [],
      );
      folders.add(filesNode);
    }

    folders.sort((a, b) => b.size.compareTo(a.size));

    // For a whole-volume scan, complete the pie so it represents the entire
    // disk: scanned content + space the scan couldn't see + free space.
    final usage = _displayUsage;
    if (_displayIsVolumeRoot && usage != null) {
      final outside = usage.usedSpace - root.size;
      if (outside > usage.usedSpace ~/ 100) {
        folders.add(FileNode(path: "", name: _kOutsideScanName, size: outside, isFile: true));
      }
      if (usage.freeSpace > 0) {
        folders.add(FileNode(path: "", name: _kFreeSpaceName, size: usage.freeSpace, isFile: true));
      }
    }
    return folders;
  }


  @override
  void initState() {
    super.initState();
    _dataRevision.addListener(_refreshDashboardData);
    _refreshDashboardData();
  }

  @override
  void dispose() {
    _dataRevision.removeListener(_refreshDashboardData);
    _scanner.cancel();
    super.dispose();
  }

  Future<void> _pickDirectory() async {
    final String? directoryPath = await getDirectoryPath();
    if (directoryPath == null) return;
    _startScanForPath(directoryPath);
  }

  Future<void> _saveSnapshot() async {
    if (_liveRootNode == null || _isViewingSnapshot) return;

    final defaultName = defaultSnapshotName(
      _liveRootNode!.path,
      _liveRootNode!.name,
      DateTime.now(),
    );

    final rawName = await _showInputDialog("Snapshot Name", "Enter a name/ID for this snapshot", defaultName);
    if (rawName == null) return;
    // The name doubles as the snapshot's filename — sanitize what was typed too.
    final name = rawName.replaceAll(RegExp(r'[<>:"/\\|?*]'), '_').trim();
    if (name.isEmpty) return;

    // Prune tree: Keep root and its immediate children (shallow copies)
    // This removes deep nesting to save space and satisfy "recover left side only"
    final prunedChildren = _liveRootNode!.children.map((c) => c.shallowCopy()).toList();
    final prunedRoot = FileNode(
      path: _liveRootNode!.path,
      name: _liveRootNode!.name,
      size: _liveRootNode!.size,
      isFile: _liveRootNode!.isFile,
      children: prunedChildren,
    );

    final snapshot = Snapshot(
      id: name, // Using user input as ID/filename for simplicity, or generate UUID
      scanDate: DateTime.now(),
      scanDurationInSeconds: _scanTimer?.elapsed.inSeconds ?? 0,
      rootPath: prunedRoot.path,
      rootNode: prunedRoot,
      totalFiles: _scannedFileCount,
      totalFolders: _scannedFolderCount,
      totalSize: _liveRootNode!.size,
      diskTotalSpace: _currentDiskUsage?.totalSpace,
      diskFreeSpace: _currentDiskUsage?.freeSpace,
      isVolumeRoot: _scanIsVolumeRoot,
    );

    await _snapshotService.saveSnapshot(snapshot);
    _dataRevision.value++;

    if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Snapshot saved successfully!')),
      );
    }
  }

  Future<String?> _showInputDialog(String title, String hint, [String? initialValue]) {
    String value = initialValue ?? "Snapshot_${DateFormat('yyyyMMdd_HHmm').format(DateTime.now())}";
    return showDialog<String>(
      context: context,
      builder: (context) {
        return AlertDialog(
          title: Text(title),
          content: TextField(
            autofocus: true,
            decoration: InputDecoration(hintText: hint),
            controller: TextEditingController(text: value),
            onChanged: (v) => value = v,
          ),
          actions: [
            TextButton(onPressed: () => Navigator.pop(context), child: const Text("Cancel")),
            TextButton(
              onPressed: () => Navigator.pop(context, value), 
              child: const Text("Save"),
            ),
          ],
        );
      },
    );
  }

  void _openSnapshotsList() async {
    final snapshots = await _snapshotService.loadAllSnapshots();
    if (!mounted) return;

    await showDialog(
      context: context,
      builder: (context) => Dialog(
        child: SizedBox(
            width: 600,
            height: 400,
            child: Column(
              children: [
                AppBar(
                  title: const Text("Snapshots"),
                  automaticallyImplyLeading: false,
                  actions: [IconButton(icon: const Icon(Icons.close), onPressed: () => Navigator.pop(context))],
                ),
                Expanded(
                  child: ListView.builder(
                    itemCount: snapshots.length,
                    itemBuilder: (context, index) {
                      final s = snapshots[index];
                      return ListTile(
                        leading: const Icon(Icons.history),
                        title: Text(s.id),
                        subtitle: Text(
                          "${s.rootPath}\n${DateFormat.yMMMd().add_jm().format(s.scanDate)} - ${formatBytes(s.totalSize)} - Took ${s.scanDurationInSeconds}s",
                        ),
                        isThreeLine: true,
                        trailing: IconButton(
                          icon: const Icon(Icons.delete, color: Colors.red),
                          onPressed: () async {
                             await _snapshotService.deleteSnapshot(s.id);
                             _dataRevision.value++;
                             if (!mounted) return;
                             // ignore: use_build_context_synchronously
                             Navigator.pop(context); // Close to refresh (simple way)
                             _openSnapshotsList(); // Re-open
                          },
                        ),
                        onTap: () {
                          // Load snapshot
                          if (!mounted) return;
                          _viewSnapshot(s);
                          Navigator.pop(context);
                        },
                      );
                    },
                  ),
                ),
              ],
            )),
      ),
    );
  }

  void _restoreLiveView() {
    setState(() {
      _isViewingSnapshot = false;
      _snapshotRootNode = null;
      _snapshot = null;

      if (_liveRootNode != null) {
        _scanStatusMessage = "Returned to Live Scan";
      } else {
        _scanStatusMessage = null;
      }
    });
  }

  void _startScanForPath(String path) {
    setState(() {
      _isLoading = true;
      _scannedCount = 0;
      _scannedFileCount = 0;
      _scannedFolderCount = 0;
      _scanCurrentPath = '';
      _isViewingSnapshot = false;
      _snapshotRootNode = null;
      _snapshot = null;
      _partialRootNode = null;
      _currentDiskUsage = null;
      _scanStatusMessage = null;
    });
    _runScan(path);
  }

  Future<void> _openFolderInExplorer(String path) async {
    try {
      if (Platform.isWindows) {
        await Process.run('explorer', [path]);
      } else if (Platform.isMacOS) {
        await Process.run('open', [path]);
      } else if (Platform.isLinux) {
        await Process.run('xdg-open', [path]);
      } else {
        await launchUrl(Uri.file(path));
      }
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Could not open folder: $e')),
      );
      await _logger.logError("Could not open folder $path", e);
    }
  }

  Future<void> _showFolderOptions(FileNode node, Offset? globalPosition) async {
    if (node.isFile || node.name == "Files") return;

    final overlay = Overlay.of(context).context.findRenderObject() as RenderBox?;
    final position = globalPosition ??
        overlay?.localToGlobal(overlay.size.center(Offset.zero)) ??
        Offset.zero;

    final choice = await showMenu<String>(
      context: context,
      position: RelativeRect.fromLTRB(position.dx, position.dy, position.dx, position.dy),
      items: [
        if (!_isLoading) // one scan at a time per pie
          const PopupMenuItem(
            value: 'scan',
            child: Text('Scan this folder now'),
          ),
        PopupMenuItem(
          value: 'explorer',
          child: Text(Platform.isMacOS
              ? 'Reveal in Finder'
              : Platform.isWindows
                  ? 'Open in File Explorer'
                  : 'Open in file manager'),
        ),
      ],
    );

    switch (choice) {
      case 'scan':
        _startScanForPath(node.path);
        break;
      case 'explorer':
        _openFolderInExplorer(node.path);
        break;
    }
  }
  
  @override
  Widget build(BuildContext context) {
    _reportTitle();
    return Column(
      children: [
        _buildToolbar(),
        const Divider(height: 1),
        Expanded(
          child: Stack(
            children: [
              Positioned.fill(child: _buildBody()),
              if (!_isLoading && !_isViewingSnapshot)
                Positioned(
                  right: 16,
                  bottom: 16,
                  child: FloatingActionButton.extended(
                    heroTag: null, // several panes share one route
                    onPressed: _pickDirectory,
                    label: const Text("Scan New Folder"),
                    icon: const Icon(Icons.folder_open),
                  ),
                ),
            ],
          ),
        ),
      ],
    );
  }

  void _reportTitle() {
    final title = _isViewingSnapshot
        ? _snapshotId
        : _liveRootNode?.name ?? 'New pie';
    if (title == _title) return;
    _title = title;
    // The parent cannot rebuild while this pane is still building.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) widget.onTitleChanged(title);
    });
  }

  Widget _buildToolbar() {
    return SizedBox(
      height: 40,
      child: Row(
        children: [
          const SizedBox(width: 12),
          Expanded(
            child: Text(
              _title,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(fontWeight: FontWeight.bold),
            ),
          ),
          if (_liveRootNode != null && !_isViewingSnapshot && !_isLoading)
            IconButton(
              icon: const Icon(Icons.save, size: 20),
              tooltip: 'Save Snapshot',
              onPressed: _saveSnapshot,
            ),
          IconButton(
            icon: const Icon(Icons.history, size: 20),
            tooltip: 'Snapshots',
            onPressed: _openSnapshotsList,
          ),
          if (_isViewingSnapshot)
            IconButton(
              icon: const Icon(Icons.exit_to_app, size: 20),
              tooltip: 'Exit Snapshot',
              style: IconButton.styleFrom(backgroundColor: Colors.amber),
              onPressed: _restoreLiveView,
            ),
          if (widget.onClose != null)
            IconButton(
              icon: const Icon(Icons.close, size: 20),
              tooltip: 'Close pie',
              onPressed: widget.onClose,
            ),
        ],
      ),
    );
  }

  Widget _buildBody() {
    // Until the first partial result arrives there is nothing to draw.
    if (_isLoading && _partialRootNode == null) {
      return Center(
        child: SingleChildScrollView(child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            const CircularProgressIndicator(),
            const SizedBox(height: 16),
            const Text(
              "Scanning directory... This may take a while for large disks.",
              textAlign: TextAlign.center,
            ),
            if (_scannedCount > 0)
              Padding(
                padding: const EdgeInsets.only(top: 8.0),
                child: Text(
                  "Scanned $_scannedCount items...",
                  style: const TextStyle(fontWeight: FontWeight.bold, color: Colors.teal),
                ),
              ),
            if (_scanCurrentPath.isNotEmpty)
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 48, vertical: 4),
                child: Text(
                  _scanCurrentPath,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(fontSize: 12, color: Colors.grey),
                ),
              ),
            const SizedBox(height: 16),
            OutlinedButton.icon(
              onPressed: () => _scanner.cancel(),
              icon: const Icon(Icons.stop),
              label: const Text("Cancel"),
            ),
          ],
        )),
      );
    }

    if (_displayRootNode == null) {
      return _buildDashboard();
    }

    final displayList = _processedChildren;
    // Base for percentages and slice labels: everything shown in the pie.
    // Equals the scanned size unless whole-volume extras were appended.
    final displayTotal = displayList.fold<int>(0, (sum, n) => sum + n.size);

    return Column(
      children: [
        // Info Header
        Container(
          padding: const EdgeInsets.all(12),
          color: _isViewingSnapshot && !_isLoading ? Colors.amber.shade100 : Colors.grey.shade200,
          width: double.infinity,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text("Path: ${_displayRootNode!.path}", style: const TextStyle(fontWeight: FontWeight.bold)),
              if (_scanStatusMessage != null)
                Tooltip(
                  message: _scanStatusMessage!,
                  child: Text(
                    _scanStatusMessage!,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(color: Colors.blueGrey),
                  ),
                ),
              if (_isLoading) ...[
                Row(
                  children: [
                    Expanded(
                      child: Text(
                        "Scanning... $_scannedCount items so far. $_scanCurrentPath",
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(color: Colors.teal),
                      ),
                    ),
                    TextButton.icon(
                      onPressed: () => _scanner.cancel(),
                      icon: const Icon(Icons.stop, size: 18),
                      label: const Text("Cancel"),
                    ),
                  ],
                ),
                const LinearProgressIndicator(minHeight: 2),
              ],
            ],
          ),
        ),
        
        _buildStats(),

        // Main Content: pie beside the list when wide, above it when narrow
        Expanded(
          child: LayoutBuilder(
            builder: (context, box) {
              final wide = box.maxWidth >= 900;
              return Flex(
                direction: wide ? Axis.horizontal : Axis.vertical,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Expanded(
                flex: 1,
                child: Padding(
                  padding: const EdgeInsets.all(16.0),
                  child: LayoutBuilder(builder: (context, box) => Stack(
                    children: [
                      Listener(
                        onPointerDown: (event) {
                          if (event.buttons == kSecondaryMouseButton) {
                            if (_hoveredIndex >= 0 && _hoveredIndex < displayList.length) {
                              final node = displayList[_hoveredIndex];
                              _showFolderOptions(node, event.position);
                            }
                          }
                        },
                        onPointerHover: (event) {
                          setState(() {
                            _mousePos = event.localPosition;
                          });
                        },
                        child: _buildChart(displayList, displayTotal),
                      ),
                      // Custom Tooltip Overlay
                      if (_hoveredIndex >= 0 && _hoveredIndex < displayList.length)
                        Positioned(
                          left: max(0, min(_mousePos.dx + 10, box.maxWidth - 180)),
                          top: _mousePos.dy + 10,
                          child: IgnorePointer(
                            child: Container(
                              padding: const EdgeInsets.all(8),
                              decoration: BoxDecoration(
                                color: Colors.black.withValues(alpha: 0.8),
                                borderRadius: BorderRadius.circular(4),
                              ),
                              child: Text(
                                "${displayList[_hoveredIndex].name}\n${formatBytes(displayList[_hoveredIndex].size)}",
                                style: const TextStyle(color: Colors.white, fontSize: 12),
                              ),
                            ),
                          ),
                        ),
                    ],
                  )),
                ),
              ),
                  wide
                      ? const VerticalDivider(width: 1)
                      : const Divider(height: 1),
                  Expanded(
                flex: 1,
                child: Column(
                  children: [
                    Container(
                      padding: const EdgeInsets.all(8),
                      color: Colors.grey.shade100,
                      width: double.infinity,
                      child: const Text("Details (Grouped)", style: TextStyle(fontWeight: FontWeight.bold)),
                    ),
                    Expanded(
                      child: ListView.builder(
                        padding: const EdgeInsets.only(bottom: 80), // clear the scan button
                        itemCount: displayList.length,
                        itemBuilder: (context, index) {
                          final node = displayList[index];
                          final isGroupedFiles = node.name == "Files" && node.isFile;
                          IconData leadingIcon;
                          if (isGroupedFiles) {
                            leadingIcon = Icons.file_copy;
                          } else if (node.name == _kFreeSpaceName) {
                            leadingIcon = Icons.circle_outlined;
                          } else if (node.name == _kOutsideScanName) {
                            leadingIcon = Icons.visibility_off;
                          } else if (node.isFile) {
                            leadingIcon = node.name.startsWith("Others")
                                ? Icons.more_horiz
                                : Icons.insert_drive_file;
                          } else {
                            leadingIcon = Icons.folder;
                          }
                          Offset? tapPosition;
                          return GestureDetector(
                            behavior: HitTestBehavior.opaque,
                            onTapDown: (details) {
                              tapPosition = details.globalPosition;
                            },
                            onSecondaryTapDown: (details) {
                              tapPosition = details.globalPosition;
                              _showFolderOptions(node, tapPosition);
                            },
                            child: ListTile(
                              dense: true,
                              leading: Icon(leadingIcon, size: 20),
                              title: Text(node.name, maxLines: 1, overflow: TextOverflow.ellipsis),
                              trailing: Row(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  Text(displayTotal > 0 ? "${(node.size / displayTotal * 100).toStringAsFixed(1)}%" : ""),
                                  const SizedBox(width: 8),
                                  Text(formatBytes(node.size)),
                                ],
                              ),
                              onTap: () {
                                if (!isGroupedFiles && !node.isFile) {
                                  _showFolderOptions(node, tapPosition);
                                }
                              },
                            ),
                          );
                        },
                      ),
                    ),
                  ],
                ),
              ),
                ],
              );
            },
          ),
        ),
      ],
    );

  }

  Future<void> _refreshDashboardData() async {
    final scans = await _recentScansService.getRecentScans();
    final snapshots = await _snapshotService.loadAllSnapshots();
    if (mounted) {
      setState(() {
        _recentScans = scans;
        _recentSnapshots = snapshots.take(10).toList();
      });
    }
  }

  Widget _buildDashboard() {
    return LayoutBuilder(
      builder: (context, box) {
        final narrow = box.maxWidth < 700;
        final showLogo = box.maxHeight >= 600;
        // Scroll instead of overflowing when the window is very short.
        return SingleChildScrollView(
          child: SizedBox(
            height: max(box.maxHeight, 460),
            child: Center(
              child: Container(
                constraints: const BoxConstraints(maxWidth: 900),
                padding: const EdgeInsets.all(24),
                child: Column(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    if (showLogo) ...[
                      Image.asset(
                        'assets/logo.png',
                        height: 150,
                        errorBuilder: (context, error, stackTrace) =>
                            const Icon(Icons.pie_chart, size: 100, color: Colors.teal),
                      ),
                      const SizedBox(height: 16),
                    ],
                    const Text(
                      "DiskPie",
                      style: TextStyle(fontSize: 32, fontWeight: FontWeight.bold, color: Colors.teal),
                    ),
                    const SizedBox(height: 8),
                    const Text(
                      "Analyze your disk usage with style",
                      textAlign: TextAlign.center,
                      style: TextStyle(fontSize: 16, color: Colors.grey),
                    ),
                    SizedBox(height: showLogo ? 48 : 16),
                    Expanded(
                      child: Flex(
                        direction: narrow ? Axis.vertical : Axis.horizontal,
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          Expanded(
                    child: Card(
                      elevation: 4,
                      child: Column(
                        children: [
                          Container(
                            width: double.infinity,
                            padding: const EdgeInsets.all(12),
                            color: Colors.teal.shade50,
                            child: Row(
                              children: const [
                                Icon(Icons.folder_open, color: Colors.teal),
                                SizedBox(width: 8),
                                Expanded(
 child: Text("Recent Locations", maxLines: 1, overflow: TextOverflow.ellipsis, style: TextStyle(fontWeight: FontWeight.bold)),
 ),
                              ],
                            ),
                          ),
                          Expanded(
                            child: _recentScans.isEmpty
                                ? const Center(child: Text("No recent scans"))
                                : ListView.separated(
                                    itemCount: _recentScans.length,
                                    separatorBuilder: (c, i) => const Divider(height: 1),
                                    itemBuilder: (context, index) {
                                      final path = _recentScans[index];
                                      return ListTile(
                                        title: Text(path),
                                        leading: const Icon(Icons.history, size: 18),
                                        dense: true,
                                        onTap: () async {
                                           // Rescan this path
                                           _startScanForPath(path);
                                        },
                                      );
                                    },
                                  ),
                          ),
                        ],
                      ),
                    ),
                  ),
                          const SizedBox(width: 24, height: 12),
                          Expanded(
                    child: Card(
                      elevation: 4,
                      child: Column(
                        children: [
                          Container(
                            width: double.infinity,
                            padding: const EdgeInsets.all(12),
                            color: Colors.amber.shade50,
                            child: Row(
                              children: const [
                                Icon(Icons.camera_alt, color: Colors.amber),
                                SizedBox(width: 8),
                                Expanded(
 child: Text("Recent Snapshots", maxLines: 1, overflow: TextOverflow.ellipsis, style: TextStyle(fontWeight: FontWeight.bold)),
 ),
                              ],
                            ),
                          ),
                          Expanded(
                            child: _recentSnapshots.isEmpty
                                ? const Center(child: Text("No saved snapshots"))
                                : ListView.separated(
                                    itemCount: _recentSnapshots.length,
                                    separatorBuilder: (c, i) => const Divider(height: 1),
                                    itemBuilder: (context, index) {
                                      final s = _recentSnapshots[index];
                                      return ListTile(
                                        title: Text(s.id),
                                        subtitle: Text(DateFormat.yMMMd().format(s.scanDate)),
                                        leading: const Icon(Icons.pie_chart_outline, size: 18),
                                        dense: true,
                                        onTap: () {
                                          _viewSnapshot(s);
                                        },
                                      );
                                    },
                                  ),
                          ),
                        ],
                      ),
                    ),
                  ),
                        ],
                      ),
                    ),
                    const SizedBox(height: 56), // clear the scan button
                  ],
                ),
              ),
            ),
          ),
        );
      },
    );
  }

  Future<void> _runScan(String path) async {
    _scanTimer = Stopwatch()..start();
    try {
      final result = await _scanner.scanDirectory(
        path,
        onPartial: (partialRoot) {
          if (mounted) setState(() => _partialRootNode = partialRoot);
        },
        onProgress: (progress) {
          if (mounted) {
            setState(() {
              _scannedCount = progress.itemCount;
              _scanCurrentPath = progress.currentPath;
            });
          }
        },
      );
      _scanTimer?.stop();

      if (result == null) {
        // Cancelled by the user; keep whatever was on screen before.
        if (mounted) {
          setState(() {
            _scanStatusMessage = "Scan cancelled.";
          });
        }
        return;
      }

      // Update recent scans (moves to top)
      await _recentScansService.addRecentScan(path);
      _dataRevision.value++;

      // Fetch stats
      final usage = await _diskService.getDiskUsage(path);
      final isVolumeRoot =
          usage?.mountedOn != null && _sameVolumeRoot(path, usage!.mountedOn!);

      final elapsed = _scanTimer?.elapsed;
      String timeMsg = "";
      if (elapsed != null) {
        if (elapsed.inMinutes > 0) {
          timeMsg = "${elapsed.inMinutes} minutes and ${elapsed.inSeconds % 60} seconds";
        } else if (elapsed.inSeconds > 0) {
          timeMsg = "${elapsed.inSeconds} seconds";
        } else {
          timeMsg = "under a second";
        }
      }

      final skippedMsg = result.skippedCount > 0
          ? " ${result.skippedCount} items could not be read (no permission)."
          : "";

      if (mounted) {
        setState(() {
          _liveRootNode = result.rootNode;
          _scannedFileCount = result.fileCount;
          _scannedFolderCount = result.folderCount;
          _currentDiskUsage = usage;
          _scanIsVolumeRoot = isVolumeRoot;
          _scanStatusMessage =
              "Finished! Scanning \"${result.rootNode.name}\" folder containing $_scannedFolderCount folders and $_scannedFileCount files (${formatBytes(result.rootNode.size)}) took $timeMsg.$skippedMsg";
        });
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(_scanStatusMessage!)),
        );
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Error scanning: $e')),
        );
      }
      await _logger.logError("Error scanning path $path", e);
    } finally {
      if (mounted) {
        setState(() {
          _isLoading = false;
          _partialRootNode = null;
        });
      }
    }
  }

  // Same volume root if they differ only by trailing separators (and case on Windows).
  bool _sameVolumeRoot(String a, String b) {
    String norm(String s) {
      var v = s.replaceAll(RegExp(r'[\\/]+$'), '');
      if (v.isEmpty) v = '/';
      return Platform.isWindows ? v.toLowerCase() : v;
    }

    return norm(a) == norm(b);
  }


  Widget _buildStats() {
    final root = _displayRootNode!;
    final usage = _displayUsage;
    final files = _isViewingSnapshot ? (_snapshot?.totalFiles ?? 0) : _scannedFileCount;
    final folders = _isViewingSnapshot ? (_snapshot?.totalFolders ?? 0) : _scannedFolderCount;
    final outside = usage == null ? 0 : usage.usedSpace - root.size;
    return Container(
      color: Colors.white,
      width: double.infinity,
      padding: const EdgeInsets.symmetric(vertical: 8, horizontal: 16),
      child: Wrap(
        spacing: 24,
        runSpacing: 8,
        children: [
          _buildStatItem(_isLoading ? "Scanned So Far" : "Total Size", formatBytes(root.size)),
          if (!_isLoading && files > 0) _buildStatItem("Files", "$files"),
          if (!_isLoading && folders > 0) _buildStatItem("Folders", "$folders"),
          if (usage != null) ...[
            _buildStatItem("Disk Size", formatBytes(usage.totalSpace)),
            _buildStatItem("Disk Used", formatBytes(usage.usedSpace)),
            _buildStatItem("Disk Free", "${usage.freePercentage.toStringAsFixed(1)}%"),
            // When a whole volume was scanned, show how much used space the
            // scan couldn't see (Trash, system folders, no-permission items)
            // so the numbers reconcile with Finder/Explorer.
            if (_displayIsVolumeRoot && outside > usage.usedSpace ~/ 100)
              Tooltip(
                message:
                    "Used space on this volume that the scan couldn't see:\nTrash, system folders, or items without read permission.",
                child: _buildStatItem("Outside Scan", formatBytes(outside)),
              ),
          ],
        ],
      ),
    );
  }

  Widget _buildStatItem(String label, String value) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(label, style: const TextStyle(fontSize: 12, color: Colors.grey)),
        Text(value, style: const TextStyle(fontSize: 16, fontWeight: FontWeight.bold)),
      ],
    );
  }

  Widget _buildChart(List<FileNode> entries, int totalSize) {

    if (entries.isEmpty) {
      return const Center(child: Text("No data"));
    }
    
    // We already have specific entries (grouped), so we can just use them.
    // If the list is huge, we might still want to limit slices, but 'entries' here is _processedChildren which groups files.
    // Folder count can still be high.
    final chartEntries = entries.take(30).toList(); // Limit for performance/visuals
    
    return LayoutBuilder(
      builder: (context, constraints) {
        final side = min(constraints.maxWidth, constraints.maxHeight);
        final radius = max(8.0, min(side / 2.5, side / 2 - 28));
        return PieChart(
          PieChartData(
            pieTouchData: PieTouchData(
              touchCallback: (FlTouchEvent event, pieTouchResponse) {
                setState(() {
                  if (!event.isInterestedForInteractions ||
                      pieTouchResponse == null ||
                      pieTouchResponse.touchedSection == null) {
                    _hoveredIndex = -1;
                    return;
                  }
                  _hoveredIndex = pieTouchResponse.touchedSection!.touchedSectionIndex;
                });
              },
            ),
            sections: List.generate(chartEntries.length, (i) {
              final node = chartEntries[i];
              final isLarge = node.size / totalSize > 0.05;
              final value = node.size.toDouble();
              final isHovered = i == _hoveredIndex;
             
              return PieChartSectionData(
                value: value,
                title: (isLarge && isHovered) || (node.size / totalSize > 1/16) 
                    ? "${node.name}\n${formatBytes(node.size)}" 
                    : "",
                radius: isHovered ? radius + 8 : radius,
                titleStyle: const TextStyle(fontSize: 10, fontWeight: FontWeight.bold, color: Colors.black),
                color: (node.name == _kFreeSpaceName
                        ? Colors.grey.shade300
                        : node.name == _kOutsideScanName
                            ? Colors.blueGrey.shade300
                            : Colors.primaries[i % Colors.primaries.length])
                    .withValues(alpha: isHovered ? 0.8 : 1.0),
                showTitle: true,
              );
            }),
            sectionsSpace: 1,
            centerSpaceRadius: 20,
          ),
        );
      }
    );
  }
}

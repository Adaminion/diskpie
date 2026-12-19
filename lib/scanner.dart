// 2026-12-19
import 'dart:async';
import 'dart:io';
import 'dart:isolate';

import 'package:path/path.dart' as p;

class FileNode {
  final String path;
  final String name;
  final int size;
  final bool isFile;
  final List<FileNode> children;

  FileNode({
    required this.path,
    required this.name,
    required this.size,
    required this.isFile,
    this.children = const [],
  });

  Map<String, dynamic> toJson() {
    return {
      'path': path,
      'name': name,
      'size': size,
      'isFile': isFile,
      'children': children.map((child) => child.toJson()).toList(),
    };
  }

  factory FileNode.fromJson(Map<String, dynamic> json) {
    return FileNode(
      path: json['path'],
      name: json['name'],
      size: json['size'],
      isFile: json['isFile'],
      children: (json['children'] as List<dynamic>?)
          ?.map((child) => FileNode.fromJson(child))
          .toList() ?? [],
    );
  }
  FileNode shallowCopy() {
    return FileNode(
      path: path,
      name: name,
      size: size,
      isFile: isFile,
      children: [], // No children
    );
  }
}

class ScanProgress {
  final int itemCount;
  final String currentPath;

  ScanProgress({required this.itemCount, required this.currentPath});
}

class ScanResult {
  final FileNode rootNode;
  final int fileCount;
  final int folderCount;

  /// Entities that could not be read (permission errors, vanished files).
  /// Their sizes are missing from [rootNode.size].
  final int skippedCount;

  ScanResult({
    required this.rootNode,
    required this.fileCount,
    required this.folderCount,
    this.skippedCount = 0,
  });
}

class ScanException implements Exception {
  final String message;
  ScanException(this.message);

  @override
  String toString() => message;
}

/// Internal: carries an error message out of the scan isolate.
class _ScanError {
  final String message;
  _ScanError(this.message);
}

class DiskScanner {
  Isolate? _isolate;

  bool get isScanning => _isolate != null;

  /// How often a running scan hands back the tree found so far.
  static Duration partialInterval = const Duration(seconds: 5);

  /// Scans [path] on a background isolate so the UI never blocks.
  ///
  /// Returns null if the scan was cancelled via [cancel].
  Future<ScanResult?> scanDirectory(
    String path, {
    void Function(ScanProgress progress)? onProgress,
    void Function(FileNode partialRoot)? onPartial,
  }) async {
    if (_isolate != null) {
      throw StateError("A scan is already in progress");
    }

    final port = ReceivePort();
    final completer = Completer<ScanResult?>();

    try {
      _isolate = await Isolate.spawn(
        _scanIsolateEntry,
        (path, port.sendPort, partialInterval.inMilliseconds),
        onExit: port.sendPort,
      );
    } catch (e) {
      port.close();
      rethrow;
    }

    port.listen((message) {
      if (message is ScanProgress) {
        onProgress?.call(message);
      } else if (message is FileNode) {
        onPartial?.call(message);
      } else if (message is ScanResult) {
        if (!completer.isCompleted) completer.complete(message);
      } else if (message is _ScanError) {
        if (!completer.isCompleted) {
          completer.completeError(ScanException(message.message));
        }
      } else {
        // onExit message: the isolate died (cancelled or crashed) without
        // producing a result.
        if (!completer.isCompleted) completer.complete(null);
      }
    });

    try {
      return await completer.future;
    } finally {
      port.close();
      _isolate = null;
    }
  }

  /// Stops a running scan. The pending [scanDirectory] future completes
  /// with null.
  void cancel() {
    _isolate?.kill(priority: Isolate.immediate);
  }
}

const _maxItemsPerFolder = 20;

/// Sorts by size and folds everything past the largest items into "Others".
List<FileNode> _collapse(List<FileNode> children) {
  children.sort((a, b) => b.size.compareTo(a.size));
  if (children.length <= _maxItemsPerFolder) return children;

  final topChildren = children.take(_maxItemsPerFolder).toList();
  final othersSize = children
      .skip(_maxItemsPerFolder)
      .fold<int>(0, (sum, item) => sum + item.size);

  if (othersSize > 0) {
    topChildren.add(FileNode(
      path: "",
      name: "Others (${children.length - _maxItemsPerFolder} items)",
      size: othersSize,
      isFile: true,
      children: [],
    ));
  }
  return topChildren;
}

String _nameOf(String path) {
  final baseName = p.basename(path);
  return baseName.isNotEmpty ? baseName : path;
}

void _scanIsolateEntry((String, SendPort, int) args) {
  final (path, port, partialIntervalMs) = args;
  try {
    final result = _scanSync(path, port, partialIntervalMs);
    // Isolate.exit hands the result to the main isolate without copying.
    Isolate.exit(port, result);
  } catch (e) {
    port.send(_ScanError(e.toString()));
  }
}

ScanResult _scanSync(String rootPath, SendPort port, int partialIntervalMs) {
  if (!Directory(rootPath).existsSync()) {
    throw ScanException("Directory does not exist: $rootPath");
  }

  const progressIntervalMs = 100;

  int itemCount = 0;
  int fileCount = 0;
  int folderCount = 0;
  int skippedCount = 0;
  int scannedBytes = 0;

  // State of the top level, for partial results: the entries already finished,
  // and the folder currently being walked with the byte count at its start.
  final rootChildren = <FileNode>[];
  String? currentTopDir;
  int bytesBeforeTopDir = 0;
  int lastPartialMs = 0;

  final throttle = Stopwatch()..start();
  // Negative start so the very first entity reports immediately.
  int lastProgressMs = -progressIntervalMs;

  void reportPartial() {
    if (throttle.elapsedMilliseconds - lastPartialMs < partialIntervalMs) {
      return;
    }
    lastPartialMs = throttle.elapsedMilliseconds;
    final topDir = currentTopDir;
    final children = _collapse([
      for (final node in rootChildren) node.shallowCopy(),
      if (topDir != null)
        FileNode(
          path: topDir,
          name: _nameOf(topDir),
          size: scannedBytes - bytesBeforeTopDir,
          isFile: false,
        ),
    ]);
    port.send(FileNode(
      path: rootPath,
      name: _nameOf(rootPath),
      size: scannedBytes,
      isFile: false,
      children: children,
    ));
  }

  void reportProgress(String currentPath) {
    reportPartial();

    if (throttle.elapsedMilliseconds - lastProgressMs < progressIntervalMs) {
      return;
    }
    lastProgressMs = throttle.elapsedMilliseconds;
    port.send(ScanProgress(itemCount: itemCount, currentPath: currentPath));
  }

  FileNode scanDir(String dirPath, {bool isRoot = false}) {
    int totalSize = 0;
    final List<FileNode> children = isRoot ? rootChildren : [];

    List<FileSystemEntity> entities;
    try {
      entities = Directory(dirPath).listSync(followLinks: false);
    } on FileSystemException {
      skippedCount++;
      entities = const [];
    }

    for (final entity in entities) {
      itemCount++;
      reportProgress(dirPath);

      if (entity is File) {
        final stat = entity.statSync();
        if (stat.type == FileSystemEntityType.notFound) {
          skippedCount++;
          continue;
        }
        fileCount++;
        totalSize += stat.size;
        scannedBytes += stat.size;
        children.add(FileNode(
          path: entity.path,
          name: p.basename(entity.path),
          size: stat.size,
          isFile: true,
        ));
      } else if (entity is Directory) {
        folderCount++;
        if (isRoot) {
          currentTopDir = entity.path;
          bytesBeforeTopDir = scannedBytes;
        }
        final node = scanDir(entity.path);
        if (isRoot) currentTopDir = null;
        totalSize += node.size;
        children.add(node);
      }
      // Symlinks come back as Link (followLinks: false) and are skipped:
      // we never traverse them, so directory cycles are impossible.
    }

    return FileNode(
      path: dirPath,
      name: _nameOf(dirPath),
      size: totalSize,
      isFile: false,
      children: _collapse(children),
    );
  }

  final rootNode = scanDir(rootPath, isRoot: true);
  return ScanResult(
    rootNode: rootNode,
    fileCount: fileCount,
    folderCount: folderCount,
    skippedCount: skippedCount,
  );
}

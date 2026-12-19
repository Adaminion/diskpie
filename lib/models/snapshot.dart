// 2026-12-19
import 'package:intl/intl.dart';

import '../scanner.dart';

/// Suggested snapshot name: `pie_<folder>_<date>`, or `pie_root_<date>` for
/// "/" and drive roots such as "C:\\".
String defaultSnapshotName(String rootPath, String folderName, DateTime time) {
  final isRoot = RegExp(r'^([a-zA-Z]:)?[\\/]*$').hasMatch(rootPath);
  final folder = isRoot
      ? 'root'
      : folderName.replaceAll(RegExp(r'[<>:"/\\|?*]'), '_');
  return 'pie_${folder}_${DateFormat('yyyyMMdd_HHmm').format(time)}';
}

class Snapshot {
  final String id;
  final DateTime scanDate;
  final int scanDurationInSeconds;
  final String rootPath;
  final FileNode rootNode;
  final int totalFiles;
  final int totalFolders;
  final int totalSize;

  /// Size and free space of the disk at scan time; null in older snapshots.
  final int? diskTotalSpace;
  final int? diskFreeSpace;

  /// True when the scan covered a whole volume.
  final bool isVolumeRoot;

  Snapshot({
    required this.id,
    required this.scanDate,
    required this.scanDurationInSeconds,
    required this.rootPath,
    required this.rootNode,
    this.totalFiles = 0,
    this.totalFolders = 0,
    this.totalSize = 0,
    this.diskTotalSpace,
    this.diskFreeSpace,
    this.isVolumeRoot = false,
  });

  Map<String, dynamic> toJson() {
    return {
      'id': id,
      'scanDate': scanDate.toIso8601String(),
      'scanDurationInSeconds': scanDurationInSeconds,
      'rootPath': rootPath,
      'rootNode': rootNode.toJson(),
      'totalFiles': totalFiles,
      'totalFolders': totalFolders,
      'totalSize': totalSize,
      'diskTotalSpace': diskTotalSpace,
      'diskFreeSpace': diskFreeSpace,
      'isVolumeRoot': isVolumeRoot,
    };
  }

  factory Snapshot.fromJson(Map<String, dynamic> json) {
    return Snapshot(
      id: json['id'],
      scanDate: DateTime.parse(json['scanDate']),
      scanDurationInSeconds: json['scanDurationInSeconds'],
      rootPath: json['rootPath'],
      rootNode: FileNode.fromJson(json['rootNode']),
      totalFiles: json['totalFiles'] ?? 0,
      totalFolders: json['totalFolders'] ?? 0,
      totalSize: json['totalSize'] ?? 0,
      diskTotalSpace: json['diskTotalSpace'],
      diskFreeSpace: json['diskFreeSpace'],
      isVolumeRoot: json['isVolumeRoot'] ?? false,
    );
  }
}

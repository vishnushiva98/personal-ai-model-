int? parseOptionalInt(dynamic v) {
  if (v == null) return null;
  if (v is int) return v;
  if (v is num) return v.toInt();
  return null;
}

/// Matches backend [SessionOut].
class Session {
  Session({
    required this.id,
    required this.title,
    required this.createdAt,
    this.folderId,
  });

  final int id;
  final String title;
  final DateTime createdAt;
  final int? folderId;

  factory Session.fromJson(Map<String, dynamic> json) {
    return Session(
      id: (json['id'] as num).toInt(),
      title: json['title'] as String? ?? 'Chat',
      createdAt: DateTime.parse(json['created_at'] as String),
      folderId: parseOptionalInt(json['folder_id']),
    );
  }
}

/// Matches backend [FolderOut].
class Folder {
  Folder({
    required this.id,
    required this.name,
    required this.sessions,
  });

  final int id;
  final String name;
  final List<Session> sessions;

  factory Folder.fromJson(Map<String, dynamic> json) {
    return Folder(
      id: (json['id'] as num).toInt(),
      name: json['name'] as String? ?? 'Folder',
      sessions: (json['sessions'] as List<dynamic>)
          .map((e) => Session.fromJson(e as Map<String, dynamic>))
          .toList(),
    );
  }
}

/// Matches backend [FoldersTreeOut].
class FoldersTree {
  FoldersTree({
    required this.folders,
    required this.unfiledSessions,
  });

  final List<Folder> folders;
  final List<Session> unfiledSessions;

  factory FoldersTree.fromJson(Map<String, dynamic> json) {
    final raw =
        json['unfiled_sessions'] as List<dynamic>? ??
        json['standalone_chats'] as List<dynamic>? ??
        [];
    return FoldersTree(
      folders: (json['folders'] as List<dynamic>)
          .map((e) => Folder.fromJson(e as Map<String, dynamic>))
          .toList(),
      unfiledSessions: raw
          .map((e) => Session.fromJson(e as Map<String, dynamic>))
          .toList(),
    );
  }
}

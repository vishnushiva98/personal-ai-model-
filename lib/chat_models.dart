import 'dart:io';

/// Thinking mode for the composer and POST `/chat` (`mode` uses [apiLabel]: Flash, Brain, …).
enum ChatMode {
  flash('flash', 'Flash'),
  brain('brain', 'Brain'),
  ultimate('ultimate', 'Ultimate'),
  artist('artist', 'Artist');

  const ChatMode(this.storageKey, this.apiLabel);

  /// Lowercase key stored in `last_used_mode` / `used_mode`.
  final String storageKey;

  /// Value sent as JSON `mode` on `/chat` (server accepts this casing).
  final String apiLabel;

  static ChatMode fromStorage(String? raw) {
    final k = (raw ?? '').trim().toLowerCase();
    for (final m in ChatMode.values) {
      if (m.storageKey == k) {
        return m;
      }
    }
    return ChatMode.ultimate;
  }
}

/// Assistant bubble content mode for image turns from the FastAPI backend.
enum MessageType {
  text,
  image,
}

/// One row in the chat ListView (user or assistant).
class ChatMessage {
  ChatMessage({
    required this.text,
    required this.isUser,
    this.isError = false,
    this.isGenerating = false,
    /// True while waiting for SDXL after the user message mentioned drawing (UI only).
    this.pendingImageWorker = false,
    /// True while waiting for Artist-mode SDXL on the server (UI placeholder + timer).
    this.pendingArtistMode = false,
    this.messageType = MessageType.text,
    this.imageUrl,
    this.attachmentUrl,
    this.attachmentName,
    this.attachmentLocalFile,
    this.usedMode,
    this.generationSeconds,
  });

  final String text;
  final bool isUser;
  final bool isError;
  /// Assistant placeholder row while the backend is still processing.
  final bool isGenerating;
  /// Set with [isGenerating] when the user prompt contained a draw/image-generation cue.
  final bool pendingImageWorker;
  /// Set with [isGenerating] for Artist mode image generation (distinct UI from [pendingImageWorker]).
  final bool pendingArtistMode;
  final MessageType messageType;
  /// Absolute URL for [MessageType.image] assistant replies.
  final String? imageUrl;
  final String? attachmentUrl;
  final String? attachmentName;
  final File? attachmentLocalFile;
  final String? usedMode;
  final double? generationSeconds;

  bool get hasAttachment =>
      attachmentUrl != null && attachmentUrl!.isNotEmpty;
}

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

import 'package:flutter/material.dart';

import 'chat_models.dart';

/// Shared breakpoint: permanent sidebar vs drawer.
const double kSidebarBreakpointWidth = 900;

const double kSidebarExpandedWidth = 280;
const double kSidebarCollapsedWidth = 72;

/// Full [ListTile] rows need at least this width; during [AnimatedContainer] expand
/// transitions the panel can be narrower than [kSidebarExpandedWidth] temporarily.
const double kSidebarMinWidthForExpandedLayout = 200;

String sidebarFormatSessionDate(DateTime dt) {
  final local = dt.toLocal();
  final y = local.year.toString().padLeft(4, '0');
  final mo = local.month.toString().padLeft(2, '0');
  final d = local.day.toString().padLeft(2, '0');
  return '$y-$mo-$d';
}

Widget chatSidebarDragFeedback(Session s, ThemeData theme) {
  return Opacity(
    opacity: 0.72,
    child: Material(
      elevation: 6,
      borderRadius: BorderRadius.circular(12),
      color: theme.colorScheme.surfaceContainerHigh,
      child: Container(
        width: 288,
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(12),
          border: Border.all(
            color: theme.colorScheme.primary.withValues(alpha: 0.45),
            width: 1.5,
          ),
        ),
        child: ListTile(
          contentPadding:
              const EdgeInsets.symmetric(horizontal: 12, vertical: 0),
          leading: Icon(
            Icons.message_outlined,
            color: theme.colorScheme.primary.withValues(alpha: 0.85),
          ),
          title: Text(
            s.title,
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
            style: theme.textTheme.bodyLarge?.copyWith(
              color: theme.colorScheme.onSurface.withValues(alpha: 0.75),
            ),
          ),
          subtitle: Text(
            sidebarFormatSessionDate(s.createdAt),
            style: theme.textTheme.bodySmall?.copyWith(
              color: theme.colorScheme.onSurfaceVariant.withValues(alpha: 0.65),
            ),
          ),
        ),
      ),
    ),
  );
}

typedef LocateSessionFolder =
    ({int? folderId, bool found}) Function(int sessionId);

/// Sidebar content reused in [Drawer] (mobile) and fixed [Row] (desktop).
class AppSidebar extends StatelessWidget {
  const AppSidebar({
    super.key,
    required this.compact,
    required this.folders,
    required this.unfiledSessions,
    required this.sessionsLoading,
    required this.currentSessionId,
    required this.activeFolderId,
    required this.onActiveFolderChanged,
    required this.onNewChat,
    required this.onRefreshTree,
    required this.onCreateFolder,
    required this.onOpenSession,
    required this.onRenameSession,
    required this.onDeleteSession,
    required this.onMoveSession,
    required this.locateSessionFolder,
    required this.ttsMuted,
    required this.onTtsMutedChanged,
    required this.autoReadResponses,
    required this.onAutoReadChanged,
    required this.onOpenSettings,
    this.showCollapseToggle = false,
    this.onToggleCollapse,
  });

  /// `true` = narrow rail (icons only). Desktop only.
  final bool compact;

  final List<Folder> folders;
  final List<Session> unfiledSessions;
  final bool sessionsLoading;
  final int? currentSessionId;

  /// Target folder for new chats; `null` = Recents.
  final int? activeFolderId;

  final void Function(int? folderId) onActiveFolderChanged;

  final VoidCallback onNewChat;
  final Future<void> Function() onRefreshTree;
  final VoidCallback onCreateFolder;
  final void Function(int sessionId) onOpenSession;
  final void Function(Session session) onRenameSession;
  final void Function(Session session) onDeleteSession;
  final void Function(int sessionId, int? folderId) onMoveSession;

  final LocateSessionFolder locateSessionFolder;

  /// When true, assistant replies are not read aloud ([flutter_tts] off).
  final bool ttsMuted;

  final ValueChanged<bool> onTtsMutedChanged;

  /// When true (and [ttsMuted] is false), new assistant replies are spoken automatically.
  final bool autoReadResponses;

  final ValueChanged<bool> onAutoReadChanged;

  final VoidCallback onOpenSettings;

  final bool showCollapseToggle;
  final VoidCallback? onToggleCollapse;

  Widget _sectionHeader(ThemeData theme, String label) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 14, 16, 6),
      child: Align(
        alignment: Alignment.centerLeft,
        child: Text(
          label,
          style: theme.textTheme.labelSmall?.copyWith(
            color: theme.colorScheme.onSurfaceVariant.withValues(alpha: 0.65),
            letterSpacing: 0.9,
            fontWeight: FontWeight.w600,
            fontSize: 11,
          ),
        ),
      ),
    );
  }

  Widget _buildDraggableChatTile(Session s) {
    final selected = s.id == currentSessionId;
    return _DraggableSidebarChatTile(
      session: s,
      selected: selected,
      onTap: () => onOpenSession(s.id),
      onEdit: () => onRenameSession(s),
      onDelete: () => onDeleteSession(s),
      dragFeedbackBuilder: chatSidebarDragFeedback,
    );
  }

  Widget _buildFolderDropTile(BuildContext context, Folder folder) {
    final theme = Theme.of(context);
    final isTargetFolder = activeFolderId == folder.id;
    return DragTarget<int>(
      onWillAcceptWithDetails: (details) {
        final sid = details.data;
        final loc = locateSessionFolder(sid);
        if (loc.found && loc.folderId == folder.id) {
          return false;
        }
        return true;
      },
      onAcceptWithDetails: (details) {
        onMoveSession(details.data, folder.id);
      },
      builder: (context, candidate, rejected) {
        final hovering = candidate.isNotEmpty;
        return Padding(
          padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
          child: Material(
            color: hovering
                ? theme.colorScheme.primary.withValues(alpha: 0.1)
                : isTargetFolder
                    ? const Color(0xFF2A2A2A)
                    : Colors.transparent,
            borderRadius: BorderRadius.circular(10),
            clipBehavior: Clip.antiAlias,
            child: AnimatedContainer(
              duration: const Duration(milliseconds: 120),
              decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(10),
                border: Border.all(
                  color: hovering
                      ? theme.colorScheme.primary.withValues(alpha: 0.55)
                      : isTargetFolder
                          ? theme.colorScheme.primary.withValues(alpha: 0.35)
                          : Colors.transparent,
                  width: 1,
                ),
              ),
              child: Theme(
                data: theme.copyWith(dividerColor: Colors.transparent),
                child: ExpansionTile(
                  tilePadding: const EdgeInsets.symmetric(horizontal: 6),
                  childrenPadding: const EdgeInsets.only(bottom: 4),
                  onExpansionChanged: (_) {
                    onActiveFolderChanged(folder.id);
                  },
                  leading: Icon(
                    Icons.folder_outlined,
                    size: 20,
                    color: isTargetFolder
                        ? theme.colorScheme.primary
                        : theme.colorScheme.onSurfaceVariant
                            .withValues(alpha: 0.9),
                  ),
                  title: Text(
                    folder.name,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.bodyMedium?.copyWith(
                      color: isTargetFolder
                          ? theme.colorScheme.onSurface
                          : null,
                      fontWeight:
                          isTargetFolder ? FontWeight.w600 : FontWeight.w400,
                    ),
                  ),
                  initiallyExpanded: folder.sessions.isNotEmpty,
                  children: folder.sessions.isEmpty
                      ? [
                          Padding(
                            padding: const EdgeInsets.fromLTRB(12, 0, 12, 12),
                            child: Text(
                              'Drop a chat here',
                              style: theme.textTheme.bodySmall?.copyWith(
                                color: theme.colorScheme.onSurfaceVariant,
                              ),
                            ),
                          ),
                        ]
                      : folder.sessions.map(_buildDraggableChatTile).toList(),
                ),
              ),
            ),
          ),
        );
      },
    );
  }

  Widget _buildRecentsDropSection(ThemeData theme) {
    final recentsActive = activeFolderId == null;
    return DragTarget<int>(
      onWillAcceptWithDetails: (details) {
        final sid = details.data;
        final loc = locateSessionFolder(sid);
        if (loc.found && loc.folderId == null) {
          return false;
        }
        return true;
      },
      onAcceptWithDetails: (details) {
        onMoveSession(details.data, null);
      },
      builder: (context, candidate, rejected) {
        final hovering = candidate.isNotEmpty;
        return AnimatedContainer(
          duration: const Duration(milliseconds: 120),
          margin: const EdgeInsets.fromLTRB(6, 0, 6, 4),
          padding: const EdgeInsets.only(bottom: 6),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(10),
            border: Border.all(
              color: hovering
                  ? theme.colorScheme.primary.withValues(alpha: 0.5)
                  : recentsActive
                      ? theme.colorScheme.primary.withValues(alpha: 0.35)
                      : Colors.transparent,
              width: 1,
            ),
            color: hovering
                ? theme.colorScheme.primary.withValues(alpha: 0.06)
                : recentsActive
                    ? const Color(0xFF2A2A2A)
                    : Colors.transparent,
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              InkWell(
                onTap: () => onActiveFolderChanged(null),
                borderRadius: const BorderRadius.vertical(
                  top: Radius.circular(10),
                ),
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(16, 10, 16, 6),
                  child: Align(
                    alignment: Alignment.centerLeft,
                    child: Text(
                      'RECENT',
                      style: theme.textTheme.labelSmall?.copyWith(
                        color: recentsActive
                            ? theme.colorScheme.primary.withValues(alpha: 0.9)
                            : theme.colorScheme.onSurfaceVariant
                                .withValues(alpha: 0.65),
                        letterSpacing: 0.9,
                        fontWeight: FontWeight.w600,
                        fontSize: 11,
                      ),
                    ),
                  ),
                ),
              ),
              if (unfiledSessions.isEmpty)
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 0, 16, 10),
                  child: Text(
                    'No folderless chats yet. Drop here to remove a chat from a folder.',
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: theme.colorScheme.onSurfaceVariant,
                    ),
                  ),
                )
              else
                ...unfiledSessions.map(_buildDraggableChatTile),
            ],
          ),
        );
      },
    );
  }

  Widget _buildExpandedBody(BuildContext context) {
    final theme = Theme.of(context);
    final hasAnyChat =
        folders.any((f) => f.sessions.isNotEmpty) || unfiledSessions.isNotEmpty;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (showCollapseToggle && onToggleCollapse != null)
          Padding(
            padding: const EdgeInsets.fromLTRB(4, 2, 4, 0),
            child: Align(
              alignment: Alignment.centerLeft,
              child: IconButton(
                tooltip: 'Collapse sidebar',
                onPressed: onToggleCollapse,
                icon: const Icon(Icons.view_sidebar_outlined, size: 22),
                color: theme.colorScheme.onSurfaceVariant,
              ),
            ),
          ),
        Padding(
          padding: const EdgeInsets.fromLTRB(8, 6, 4, 4),
          child: ListTile(
            leading: Icon(
              Icons.add,
              size: 22,
              color: theme.colorScheme.onSurface.withValues(alpha: 0.9),
            ),
            title: Text(
              'New chat',
              style: theme.textTheme.bodyLarge?.copyWith(
                fontWeight: FontWeight.w500,
              ),
            ),
            dense: true,
            visualDensity: VisualDensity.compact,
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(10),
            ),
            onTap: onNewChat,
          ),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(12, 0, 12, 4),
          child: Row(
            children: [
              Icon(
                ttsMuted ? Icons.volume_off_outlined : Icons.volume_up_outlined,
                size: 20,
                color: theme.colorScheme.onSurfaceVariant,
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  'AI voice',
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: theme.colorScheme.onSurfaceVariant,
                  ),
                ),
              ),
              Switch(
                value: !ttsMuted,
                onChanged: (enabled) {
                  onTtsMutedChanged(!enabled);
                },
              ),
            ],
          ),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(12, 0, 12, 8),
          child: Row(
            children: [
              Icon(
                Icons.record_voice_over_outlined,
                size: 20,
                color: theme.colorScheme.onSurfaceVariant,
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  'Auto-read',
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: theme.colorScheme.onSurfaceVariant,
                  ),
                ),
              ),
              Switch(
                value: autoReadResponses,
                onChanged: onAutoReadChanged,
              ),
            ],
          ),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(10, 0, 4, 0),
          child: Row(
            children: [
              Expanded(child: _sectionHeader(theme, 'FOLDERS')),
              IconButton(
                tooltip: 'Refresh',
                onPressed: sessionsLoading ? null : () => onRefreshTree(),
                icon: Icon(
                  Icons.refresh_rounded,
                  size: 20,
                  color: theme.colorScheme.onSurfaceVariant,
                ),
                visualDensity: VisualDensity.compact,
              ),
              IconButton(
                tooltip: 'New folder',
                onPressed: sessionsLoading ? null : onCreateFolder,
                icon: Icon(
                  Icons.create_new_folder_outlined,
                  size: 20,
                  color: theme.colorScheme.onSurfaceVariant,
                ),
                visualDensity: VisualDensity.compact,
              ),
            ],
          ),
        ),
        Expanded(
          flex: 10,
          child: sessionsLoading
              ? const Center(child: CircularProgressIndicator())
              : RefreshIndicator(
                  onRefresh: onRefreshTree,
                  child: ListView(
                    physics: const AlwaysScrollableScrollPhysics(),
                    padding: const EdgeInsets.only(bottom: 12),
                    children: [
                      ...folders.map((f) => _buildFolderDropTile(context, f)),
                      Padding(
                        padding: const EdgeInsets.symmetric(vertical: 10),
                        child: Divider(height: 1, color: theme.dividerColor),
                      ),
                      _buildRecentsDropSection(theme),
                      if (!sessionsLoading && !hasAnyChat) ...[
                        Padding(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 24,
                            vertical: 16,
                          ),
                          child: Center(
                            child: Text(
                              'No chats yet',
                              style: theme.textTheme.titleMedium?.copyWith(
                                color: theme.colorScheme.onSurfaceVariant,
                              ),
                            ),
                          ),
                        ),
                      ],
                    ],
                  ),
                ),
        ),
        const Spacer(flex: 1),
        Padding(
          padding: const EdgeInsets.fromLTRB(8, 0, 8, 6),
          child: ListTile(
            dense: true,
            visualDensity: VisualDensity.compact,
            leading: Text(
              '⚙️',
              style: theme.textTheme.titleLarge,
            ),
            title: Text(
              'Settings',
              style: theme.textTheme.bodyLarge?.copyWith(
                fontWeight: FontWeight.w500,
              ),
            ),
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(10),
            ),
            onTap: onOpenSettings,
          ),
        ),
      ],
    );
  }

  Widget _buildCompactRail(BuildContext context) {
    final theme = Theme.of(context);
    return ListView(
      padding: const EdgeInsets.symmetric(vertical: 8),
      children: [
        if (showCollapseToggle && onToggleCollapse != null)
          IconButton(
            tooltip: 'Toggle sidebar width',
            onPressed: onToggleCollapse,
            icon: const Icon(Icons.view_sidebar, size: 22),
            color: theme.colorScheme.onSurfaceVariant,
          ),
        IconButton(
          tooltip: 'New chat',
          onPressed: onNewChat,
          icon: Icon(
            Icons.add,
            color: theme.colorScheme.primary.withValues(alpha: 0.95),
          ),
        ),
        IconButton(
          tooltip: ttsMuted ? 'Unmute AI voice' : 'Mute AI voice',
          onPressed: () => onTtsMutedChanged(!ttsMuted),
          icon: Icon(
            ttsMuted ? Icons.volume_off_outlined : Icons.volume_up_outlined,
            color: ttsMuted
                ? theme.colorScheme.error.withValues(alpha: 0.9)
                : theme.colorScheme.onSurfaceVariant,
          ),
        ),
        IconButton(
          tooltip: autoReadResponses
              ? 'Auto-read replies: on'
              : 'Auto-read replies: off',
          onPressed: () => onAutoReadChanged(!autoReadResponses),
          icon: Icon(
            Icons.record_voice_over_outlined,
            size: 22,
            color: autoReadResponses
                ? theme.colorScheme.primary.withValues(alpha: 0.9)
                : theme.colorScheme.onSurfaceVariant.withValues(alpha: 0.45),
          ),
        ),
        IconButton(
          tooltip: 'Settings',
          onPressed: onOpenSettings,
          icon: Text(
            '⚙️',
            style: TextStyle(
              fontSize: 22,
              color: theme.colorScheme.onSurfaceVariant,
            ),
          ),
        ),
        const Padding(
          padding: EdgeInsets.symmetric(horizontal: 12, vertical: 4),
          child: Divider(height: 1),
        ),
        for (final f in folders)
          IconButton(
            tooltip: f.name,
            onPressed: () => onActiveFolderChanged(f.id),
            icon: Icon(
              Icons.folder_outlined,
              color: activeFolderId == f.id
                  ? theme.colorScheme.primary
                  : theme.colorScheme.onSurfaceVariant,
            ),
          ),
        IconButton(
          tooltip: 'Recent chats',
          onPressed: () => onActiveFolderChanged(null),
          icon: Icon(
            Icons.forum_outlined,
            color: activeFolderId == null
                ? theme.colorScheme.primary
                : theme.colorScheme.onSurfaceVariant,
          ),
        ),
        const Padding(
          padding: EdgeInsets.symmetric(horizontal: 12, vertical: 4),
          child: Divider(height: 1),
        ),
        IconButton(
          tooltip: 'Refresh',
          onPressed: sessionsLoading ? null : () => onRefreshTree(),
          icon: Icon(
            Icons.refresh_rounded,
            size: 20,
            color: theme.colorScheme.onSurfaceVariant,
          ),
        ),
        IconButton(
          tooltip: 'New folder',
          onPressed: sessionsLoading ? null : onCreateFolder,
          icon: Icon(
            Icons.create_new_folder_outlined,
            size: 20,
            color: theme.colorScheme.onSurfaceVariant,
          ),
        ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final bg = Theme.of(context).drawerTheme.backgroundColor ??
        Theme.of(context).scaffoldBackgroundColor;
    return Material(
      color: bg,
      child: LayoutBuilder(
        builder: (context, constraints) {
          final tooNarrow = constraints.maxWidth < kSidebarMinWidthForExpandedLayout;
          final effectiveCompact = compact || tooNarrow;

          return SafeArea(
            child: effectiveCompact
                ? Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      Expanded(child: _buildCompactRail(context)),
                    ],
                  )
                : _buildExpandedBody(context),
          );
        },
      ),
    );
  }
}

class _DraggableSidebarChatTile extends StatefulWidget {
  const _DraggableSidebarChatTile({
    required this.session,
    required this.selected,
    required this.onTap,
    required this.onEdit,
    required this.onDelete,
    required this.dragFeedbackBuilder,
  });

  final Session session;
  final bool selected;
  final VoidCallback onTap;
  final VoidCallback onEdit;
  final VoidCallback onDelete;
  final Widget Function(Session session, ThemeData theme) dragFeedbackBuilder;

  @override
  State<_DraggableSidebarChatTile> createState() =>
      _DraggableSidebarChatTileState();
}

class _DraggableSidebarChatTileState extends State<_DraggableSidebarChatTile> {
  bool _hover = false;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final showActions = _hover || widget.selected;

    Widget buildTile() {
      return ListTile(
        dense: true,
        visualDensity: VisualDensity.compact,
        contentPadding: const EdgeInsets.symmetric(horizontal: 10, vertical: 0),
        horizontalTitleGap: 10,
        selected: widget.selected,
        selectedTileColor: const Color(0xFF2A2A2A),
        hoverColor: Colors.white.withValues(alpha: 0.04),
        leading: Icon(
          Icons.message_outlined,
          size: 20,
          color: widget.selected
              ? theme.colorScheme.primary
              : theme.colorScheme.onSurfaceVariant.withValues(alpha: 0.85),
        ),
        title: Text(
          widget.session.title,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: theme.textTheme.bodyMedium?.copyWith(
            fontWeight:
                widget.selected ? FontWeight.w600 : FontWeight.w400,
          ),
        ),
        trailing: showActions
            ? Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  IconButton(
                    icon: const Icon(Icons.edit_outlined, size: 18),
                    tooltip: 'Rename',
                    padding: EdgeInsets.zero,
                    constraints: const BoxConstraints(
                      minWidth: 30,
                      minHeight: 30,
                    ),
                    color: theme.colorScheme.onSurfaceVariant,
                    onPressed: widget.onEdit,
                  ),
                  IconButton(
                    icon: const Icon(Icons.delete_outline, size: 18),
                    tooltip: 'Delete',
                    padding: EdgeInsets.zero,
                    constraints: const BoxConstraints(
                      minWidth: 30,
                      minHeight: 30,
                    ),
                    color: theme.colorScheme.onSurfaceVariant,
                    onPressed: widget.onDelete,
                  ),
                ],
              )
            : null,
        onTap: widget.onTap,
      );
    }

    final visibleTile = buildTile();
    final fadedTile = Opacity(opacity: 0.38, child: buildTile());

    return Draggable<int>(
      data: widget.session.id,
      feedback: Material(
        color: Colors.transparent,
        child: widget.dragFeedbackBuilder(widget.session, theme),
      ),
      childWhenDragging: fadedTile,
      child: MouseRegion(
        onEnter: (_) => setState(() => _hover = true),
        onExit: (_) => setState(() => _hover = false),
        child: visibleTile,
      ),
    );
  }
}

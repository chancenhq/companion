import 'package:flutter/material.dart';
import 'package:intl/intl.dart';
import 'package:provider/provider.dart';
import '../models/chat.dart';
import '../providers/auth_provider.dart';
import '../providers/chat_provider.dart';
import '../widgets/ai_disabled_empty_state.dart';
import 'chat_conversation_screen.dart';
import '../l10n/app_localizations.dart';

const Color _kPurple = Color(0xFF986EF9);

class ChatListScreen extends StatefulWidget {
  const ChatListScreen({super.key});

  @override
  State<ChatListScreen> createState() => _ChatListScreenState();
}

class _ChatListScreenState extends State<ChatListScreen> {
  @override
  void initState() {
    super.initState();
    _loadChats();
  }

  Future<void> _loadChats() async {
    final authProvider = Provider.of<AuthProvider>(context, listen: false);
    final chatProvider = Provider.of<ChatProvider>(context, listen: false);

    final accessToken = await authProvider.getValidAccessToken();
    if (accessToken == null) {
      await authProvider.logout();
      return;
    }

    await chatProvider.fetchChats(accessToken: accessToken);
  }

  Future<void> _handleRefresh() => _loadChats();

  /// Opens a chat. [prompt] (from a suggested question) is sent immediately in
  /// a brand-new chat; passing null opens a blank new chat or an existing one.
  Future<void> _openChat({String? chatId, String? prompt}) async {
    if (!mounted) return;
    await Navigator.push(
      context,
      MaterialPageRoute(
        builder: (context) =>
            ChatConversationScreen(chatId: chatId, initialPrompt: prompt),
      ),
    );
    if (mounted) _loadChats();
  }

  Future<void> _deleteChat(Chat chat) async {
    final authProvider = Provider.of<AuthProvider>(context, listen: false);
    final chatProvider = Provider.of<ChatProvider>(context, listen: false);
    final accessToken = await authProvider.getValidAccessToken();
    if (accessToken == null) {
      await authProvider.logout();
      return;
    }
    await chatProvider.deleteChat(accessToken: accessToken, chatId: chat.id);
  }

  String _formatDateTime(DateTime dateTime) {
    final now = DateTime.now();
    final difference = now.difference(dateTime);

    final l = AppLocalizations.of(context);
    if (difference.inMinutes < 1) {
      return l.chatListJustNow;
    } else if (difference.inHours < 1) {
      return l.chatListMinutesAgo(difference.inMinutes);
    } else if (difference.inDays < 1) {
      return l.chatListHoursAgo(difference.inHours);
    } else if (difference.inDays < 7) {
      return l.chatListDaysAgo(difference.inDays);
    } else {
      return DateFormat.yMd(Localizations.localeOf(context).toString())
          .format(dateTime.toLocal());
    }
  }

  @override
  Widget build(BuildContext context) {
    final bg = Theme.of(context).brightness == Brightness.light
        ? Colors.white
        : Colors.black;

    return Scaffold(
      backgroundColor: bg,
      body: Consumer2<AuthProvider, ChatProvider>(
        builder: (context, authProvider, chatProvider, _) {
          if (chatProvider.isLoading &&
              chatProvider.chats.isEmpty &&
              !chatProvider.aiConsentRequired) {
            return const Center(child: CircularProgressIndicator());
          }

          if (chatProvider.aiUnavailable || chatProvider.aiConsentRequired) {
            return _buildAiDisabled(context, authProvider, chatProvider);
          }

          if (chatProvider.errorMessage != null && chatProvider.chats.isEmpty) {
            return _buildError(context, chatProvider);
          }

          final list = RefreshIndicator(
            onRefresh: _handleRefresh,
            child: ListView(
              padding: const EdgeInsets.fromLTRB(16, 16, 16, 32),
              children: [
                const _AssistantHero(),
                const SizedBox(height: 16),
                _AskCard(onOpenBlank: () => _openChat()),
                if (chatProvider.chats.isNotEmpty) ...[
                  const SizedBox(height: 28),
                  const _RecentChatsHeader(),
                  const SizedBox(height: 8),
                  for (final chat in chatProvider.chats)
                    _RecentChatRow(
                      chat: chat,
                      subtitle: _subtitleFor(chat),
                      onTap: () => _openChat(chatId: chat.id),
                      onDelete: () => _deleteChat(chat),
                    ),
                ],
              ],
            ),
          );

          // A partial list came back (some chats failed to load) but cached
          // chats are still on screen — warn above them with a retry.
          if (!chatProvider.hasIncompleteChatList) return list;
          final l = AppLocalizations.of(context);
          return Column(
            children: [
              MaterialBanner(
                content: Text(l.chatListIncomplete),
                actions: [
                  TextButton(
                    onPressed: _handleRefresh,
                    child: Text(l.commonTryAgain),
                  ),
                ],
              ),
              Expanded(child: list),
            ],
          );
        },
      ),
      floatingActionButton: Consumer<ChatProvider>(
        builder: (context, chatProvider, _) {
          if (chatProvider.aiConsentRequired || chatProvider.aiUnavailable) {
            return const SizedBox.shrink();
          }
          return FloatingActionButton(
            onPressed: () => _openChat(),
            tooltip: AppLocalizations.of(context).chatListNewChat,
            child: const Icon(Icons.add),
          );
        },
      ),
    );
  }

  String _subtitleFor(Chat chat) {
    final time = chat.lastMessageAt != null
        ? _formatDateTime(chat.lastMessageAt!)
        : null;
    final count = chat.messageCount;
    if (time != null && count != null) return '$time · $count messages';
    if (time != null) return time;
    if (count != null) return '$count messages';
    return '';
  }

  Widget _buildAiDisabled(
    BuildContext context,
    AuthProvider authProvider,
    ChatProvider chatProvider,
  ) {
    return AiDisabledEmptyState(
      action: Column(
        children: [
          if (chatProvider.errorMessage != null)
            Padding(
              padding: const EdgeInsets.only(bottom: 12),
              child: Text(
                chatProvider.errorMessage!,
                style: TextStyle(color: Theme.of(context).colorScheme.error),
                textAlign: TextAlign.center,
              ),
            ),
          SizedBox(
            width: double.infinity,
            child: FilledButton(
              style: FilledButton.styleFrom(
                backgroundColor: _kPurple,
                foregroundColor: Colors.white,
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(12),
                ),
              ),
              onPressed: chatProvider.isLoading
                  ? null
                  : () async {
                      final token = await authProvider.getValidAccessToken();
                      if (token == null) {
                        await authProvider.logout();
                        return;
                      }
                      await chatProvider.enableAi(accessToken: token);
                    },
              child: chatProvider.isLoading
                  ? const SizedBox(
                      height: 20,
                      width: 20,
                      child: CircularProgressIndicator(
                        strokeWidth: 2,
                        color: Colors.white,
                      ),
                    )
                  : const Text('Enable AI'),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildError(BuildContext context, ChatProvider chatProvider) {
    final l = AppLocalizations.of(context);
    final colorScheme = Theme.of(context).colorScheme;
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Icon(Icons.error_outline, size: 64, color: colorScheme.error),
            const SizedBox(height: 16),
            Text(l.chatListError,
                style: Theme.of(context).textTheme.titleLarge),
            const SizedBox(height: 8),
            Text(
              chatProvider.errorMessage!,
              style: TextStyle(color: colorScheme.onSurfaceVariant),
              textAlign: TextAlign.center,
            ),
            const SizedBox(height: 24),
            ElevatedButton.icon(
              onPressed: _handleRefresh,
              icon: const Icon(Icons.refresh),
              label: Text(l.commonTryAgain),
            ),
          ],
        ),
      ),
    );
  }
}

// ─── Hero ──────────────────────────────────────────────────────────────────

class _AssistantHero extends StatelessWidget {
  const _AssistantHero();

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final l = AppLocalizations.of(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Container(
              width: 40,
              height: 40,
              decoration: BoxDecoration(
                color: _kPurple.withValues(alpha: 0.12),
                shape: BoxShape.circle,
              ),
              child: const Icon(Icons.auto_awesome, color: _kPurple, size: 20),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    l.assistantHomeTitle,
                    style: theme.textTheme.titleLarge?.copyWith(
                      fontWeight: FontWeight.w800,
                      letterSpacing: -0.5,
                    ),
                  ),
                  Text(
                    l.assistantHomeTagline,
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: theme.colorScheme.onSurfaceVariant,
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
      ],
    );
  }
}

// ─── Ask card ──────────────────────────────────────────────────────────────

class _AskCard extends StatelessWidget {
  const _AskCard({required this.onOpenBlank});

  final VoidCallback onOpenBlank;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final isDark = theme.brightness == Brightness.dark;
    final l = AppLocalizations.of(context);

    // Purple → darker purple on a 45° diagonal (top-left to bottom-right).
    // Wider stop range than the green hero, so the fall-off is more visible.
    final gradientColors = isDark
        ? const [Color(0xFF3C2C72), Color(0xFF241A47)]
        : const [Color(0xFFEDE6FC), Color(0xFFD6C7F5)];

    return Container(
      decoration: BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: gradientColors,
        ),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: theme.dividerColor),
      ),
      padding: const EdgeInsets.all(20),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            l.assistantHomeHeroQuestion,
            style: theme.textTheme.titleMedium?.copyWith(
              fontWeight: FontWeight.w700,
            ),
          ),
          const SizedBox(height: 6),
          Text(
            l.assistantHomeHeroSubtitle,
            style: theme.textTheme.bodyMedium?.copyWith(
              color: theme.colorScheme.onSurfaceVariant,
              height: 1.4,
            ),
          ),
          const SizedBox(height: 16),
          // A tappable field affordance that opens a blank new chat — the
          // real text entry lives in the conversation screen.
          InkWell(
            borderRadius: BorderRadius.circular(24),
            onTap: onOpenBlank,
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
              decoration: BoxDecoration(
                color: theme.colorScheme.surfaceContainerHighest,
                borderRadius: BorderRadius.circular(24),
              ),
              child: Row(
                children: [
                  Expanded(
                    child: Text(
                      l.assistantHomeAskPlaceholder,
                      style: theme.textTheme.bodyMedium?.copyWith(
                        color: theme.colorScheme.onSurfaceVariant,
                      ),
                    ),
                  ),
                  Container(
                    width: 32,
                    height: 32,
                    decoration: const BoxDecoration(
                      color: _kPurple,
                      shape: BoxShape.circle,
                    ),
                    child: const Icon(
                      Icons.arrow_upward_rounded,
                      color: Colors.white,
                      size: 18,
                    ),
                  ),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }
}

// ─── Recent chats ──────────────────────────────────────────────────────────

class _RecentChatsHeader extends StatelessWidget {
  const _RecentChatsHeader();

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Text(
      AppLocalizations.of(context).assistantRecentChats,
      style: theme.textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w700),
    );
  }
}

class _RecentChatRow extends StatelessWidget {
  const _RecentChatRow({
    required this.chat,
    required this.subtitle,
    required this.onTap,
    required this.onDelete,
  });

  final Chat chat;
  final String subtitle;
  final VoidCallback onTap;
  final Future<void> Function() onDelete;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Dismissible(
      key: Key(chat.id),
      direction: DismissDirection.endToStart,
      background: Container(
        color: Colors.red,
        alignment: Alignment.centerRight,
        padding: const EdgeInsets.only(right: 16),
        child: const Icon(Icons.delete, color: Colors.white),
      ),
      confirmDismiss: (_) async {
        final l = AppLocalizations.of(context);
        return await showDialog<bool>(
          context: context,
          builder: (context) => AlertDialog(
            title: Text(l.chatListDeleteTitle),
            content: Text(l.chatListDeleteSingleContent(chat.title)),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(context, false),
                child: Text(l.commonCancel),
              ),
              TextButton(
                onPressed: () => Navigator.pop(context, true),
                child: Text(l.commonDelete,
                    style: const TextStyle(color: Colors.red)),
              ),
            ],
          ),
        );
      },
      onDismissed: (_) => onDelete(),
      child: ListTile(
        contentPadding: const EdgeInsets.symmetric(horizontal: 4, vertical: 4),
        leading: CircleAvatar(
          backgroundColor: theme.colorScheme.primaryContainer,
          child: Icon(Icons.chat_bubble_outline,
              color: theme.colorScheme.onPrimaryContainer, size: 20),
        ),
        title: Text(
          chat.title,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: theme.textTheme.bodyLarge?.copyWith(
            fontWeight: FontWeight.w600,
          ),
        ),
        subtitle: subtitle.isEmpty
            ? null
            : Text(
                subtitle,
                style: theme.textTheme.bodySmall?.copyWith(
                  color: theme.colorScheme.onSurfaceVariant,
                ),
              ),
        onTap: onTap,
      ),
    );
  }
}

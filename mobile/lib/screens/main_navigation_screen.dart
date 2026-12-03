import 'package:flutter/material.dart';
import 'package:flutter_svg/flutter_svg.dart';
import 'package:provider/provider.dart';

import '../providers/auth_provider.dart';
import '../providers/nav_shell_provider.dart';
import '../services/analytics_service.dart';
import 'chat_list_screen.dart';
import 'insights_screen.dart';
import 'isa_transactions_screen.dart';
import 'settings_screen.dart';
import '../widgets/email_verification_banner.dart';

/// Pairs a visible tab screen with its bottom-nav destination.
/// To add or reorder tabs for a user type, edit [_tabsFor] only —
/// MainNavigationScreen never needs to change.
class _Tab {
  const _Tab({
    required this.screen,
    required this.destination,
    required this.analyticsName,
  });
  final Widget screen;
  final NavigationDestination destination;
  final String analyticsName;
}

/// Returns the tab list for the given user layout.
List<_Tab> _tabsFor(String uiLayout) {
  // Shared layout: Assistant → My Account.
  // Settings is appended separately and reached via the AppBar gear icon.
  return const [
    _Tab(
      screen: ChatListScreen(),
      analyticsName: 'chat_list',
      destination: NavigationDestination(
        icon: Icon(Icons.chat_bubble_outline),
        selectedIcon: Icon(Icons.chat_bubble),
        label: 'Assistant',
      ),
    ),
    _Tab(
      screen: InsightsScreen(),
      analyticsName: 'my_account',
      destination: NavigationDestination(
        icon: Icon(Icons.insights_outlined),
        selectedIcon: Icon(Icons.insights),
        label: 'My Account',
      ),
    ),
    _Tab(
      screen: IsaTransactionsScreen(),
      analyticsName: 'isa_transactions',
      destination: NavigationDestination(
        icon: Icon(Icons.receipt_long_outlined),
        selectedIcon: Icon(Icons.receipt_long),
        label: 'Payments',
      ),
    ),
  ];
}

class MainNavigationScreen extends StatefulWidget {
  const MainNavigationScreen({super.key});

  @override
  State<MainNavigationScreen> createState() => _MainNavigationScreenState();
}

class _MainNavigationScreenState extends State<MainNavigationScreen> {
  int _currentIndex = 0;

  @override
  void initState() {
    super.initState();
    AnalyticsService.instance.screen('chat_list');
  }

  Future<void> _handleDestinationSelected(
    int index,
    AuthProvider authProvider,
    List<_Tab> tabs,
  ) async {
    const chatIndex = 0;

    if (index == chatIndex && !authProvider.aiEnabled) {
      final enabled = await _showEnableAiPrompt();
      if (!enabled) return;
    }

    if (mounted) {
      setState(() => _currentIndex = index);
      final screenName =
          index < tabs.length ? tabs[index].analyticsName : 'settings';
      AnalyticsService.instance.screen(screenName);
    }
  }

  Future<void> _handleSelectSettings(
    AuthProvider authProvider,
    List<_Tab> tabs,
  ) async {
    // Settings is always the screen after the visible tabs.
    await _handleDestinationSelected(tabs.length, authProvider, tabs);
  }

  PreferredSizeWidget _buildTopBar(AuthProvider authProvider, List<_Tab> tabs) {
    final bg = Theme.of(context).brightness == Brightness.light
        ? Colors.white
        : Colors.black;
    return AppBar(
      automaticallyImplyLeading: false,
      toolbarHeight: 60,
      elevation: 0,
      scrolledUnderElevation: 0,
      backgroundColor: bg,
      titleSpacing: 0,
      centerTitle: false,
      actionsPadding: EdgeInsets.zero,
      title: Container(
        width: 60,
        height: 60,
        alignment: Alignment.topLeft,
        child: Padding(
          padding: const EdgeInsets.only(top: 12, left: 12),
          child: SvgPicture.asset(
            'assets/images/companion-logo.svg',
            width: 36,
            height: 36,
          ),
        ),
      ),
      actions: [
        Padding(
          padding: const EdgeInsets.only(right: 12),
          child: Center(
            child: InkWell(
              onTap: () => _handleSelectSettings(authProvider, tabs),
              child: const SizedBox(
                width: 36,
                height: 36,
                child: Icon(Icons.settings_outlined),
              ),
            ),
          ),
        ),
      ],
    );
  }

  Future<bool> _showEnableAiPrompt() async {
    final authProvider = Provider.of<AuthProvider>(context, listen: false);

    final shouldEnable = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Turn on AI Chat?'),
        content: const Text(
          'AI Chat is currently disabled in your account settings. '
          'Would you like to turn it on now?',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(false),
            child: const Text('Not now'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(context).pop(true),
            child: const Text('Turn on AI'),
          ),
        ],
      ),
    );

    if (shouldEnable != true) return false;

    final enabled = await authProvider.enableAi();

    if (!enabled && mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
              authProvider.errorMessage ?? 'Unable to enable AI right now.'),
          backgroundColor: Colors.red,
        ),
      );
    }

    return enabled;
  }

  int _resolveBottomIndex(int tabCount) {
    if (_currentIndex < 0 || _currentIndex >= tabCount) return 0;
    return _currentIndex;
  }

  @override
  Widget build(BuildContext context) {
    return Consumer2<AuthProvider, NavShellProvider>(
      builder: (context, authProvider, navShell, _) {
        final tabs = _tabsFor(authProvider.user?.uiLayout ?? 'intro');
        final screens = [...tabs.map((t) => t.screen), const SettingsScreen()];

        if (_currentIndex >= screens.length) _currentIndex = 0;

        return navShell.useDrawer
            ? _buildDrawerShell(authProvider, tabs, screens)
            : _buildTabShell(authProvider, tabs, screens);
      },
    );
  }

  Color _shellBackground() => Theme.of(context).brightness == Brightness.light
      ? Colors.white
      : Colors.black;

  Widget _buildTabShell(
    AuthProvider authProvider,
    List<_Tab> tabs,
    List<Widget> screens,
  ) {
    final bg = _shellBackground();
    final destinations = tabs.map((t) => t.destination).toList();

    return Scaffold(
      backgroundColor: bg,
      appBar: _buildTopBar(authProvider, tabs),
      body: Column(
        children: [
          if (authProvider.showEmailVerificationPrompt)
            const EmailVerificationBanner(),
          Expanded(child: IndexedStack(index: _currentIndex, children: screens)),
        ],
      ),
      bottomNavigationBar: NavigationBar(
        backgroundColor: bg,
        selectedIndex: _resolveBottomIndex(tabs.length),
        onDestinationSelected: (index) =>
            _handleDestinationSelected(index, authProvider, tabs),
        destinations: destinations,
      ),
    );
  }

  Widget _buildDrawerShell(
    AuthProvider authProvider,
    List<_Tab> tabs,
    List<Widget> screens,
  ) {
    final bg = _shellBackground();
    final title = _currentIndex < tabs.length
        ? tabs[_currentIndex].destination.label
        : 'Settings';

    return Scaffold(
      backgroundColor: bg,
      drawer: _buildDrawer(authProvider, tabs),
      appBar: AppBar(
        backgroundColor: bg,
        elevation: 0,
        scrolledUnderElevation: 0,
        toolbarHeight: 60,
        title: Text(
          title,
          style: Theme.of(context)
              .textTheme
              .titleLarge
              ?.copyWith(fontWeight: FontWeight.w700),
        ),
      ),
      body: Column(
        children: [
          if (authProvider.showEmailVerificationPrompt)
            const EmailVerificationBanner(),
          Expanded(child: IndexedStack(index: _currentIndex, children: screens)),
        ],
      ),
    );
  }

  Widget _buildDrawer(AuthProvider authProvider, List<_Tab> tabs) {
    final theme = Theme.of(context);
    final displayName = authProvider.user?.displayName.trim();
    final name = (displayName == null || displayName.isEmpty) ? 'You' : displayName;
    final initial = name[0].toUpperCase();

    return Drawer(
      backgroundColor: _shellBackground(),
      child: SafeArea(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 20, 20, 16),
              child: Row(
                children: [
                  CircleAvatar(
                    radius: 22,
                    backgroundColor: theme.colorScheme.primary,
                    child: Text(
                      initial,
                      style: TextStyle(
                        color: theme.colorScheme.onPrimary,
                        fontWeight: FontWeight.bold,
                        fontSize: 18,
                      ),
                    ),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Text(
                      name,
                      style: theme.textTheme.titleMedium
                          ?.copyWith(fontWeight: FontWeight.w700),
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                ],
              ),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 0, 20, 8),
              child: Text(
                'MENU',
                style: theme.textTheme.labelSmall?.copyWith(
                  color: theme.colorScheme.onSurfaceVariant,
                  fontWeight: FontWeight.w600,
                  letterSpacing: 0.6,
                ),
              ),
            ),
            for (var i = 0; i < tabs.length; i++)
              ListTile(
                leading: tabs[i].destination.icon,
                title: Text(tabs[i].destination.label),
                selected: _currentIndex == i,
                selectedColor: theme.colorScheme.primary,
                onTap: () {
                  Navigator.pop(context);
                  _handleDestinationSelected(i, authProvider, tabs);
                },
              ),
            ListTile(
              leading: const Icon(Icons.settings_outlined),
              title: const Text('Settings'),
              selected: _currentIndex == tabs.length,
              selectedColor: theme.colorScheme.primary,
              onTap: () {
                Navigator.pop(context);
                _handleSelectSettings(authProvider, tabs);
              },
            ),
          ],
        ),
      ),
    );
  }
}

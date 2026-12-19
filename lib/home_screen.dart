// 2026-12-18
import 'dart:math';

import 'package:flutter/material.dart';

import 'app_info.dart';
import 'pie_pane.dart';
import 'services/logger_service.dart';

/// Narrower than this, side-by-side pies scroll horizontally instead.
const double _kMinPaneWidth = 400;

class _Pie {
  _Pie(this.id);
  final int id;
  String title = 'New pie';
}

class _PieTab {
  _PieTab(this.id, _Pie first) : pies = [first];
  final int id;
  final List<_Pie> pies;
  final ScrollController scroll = ScrollController();

  String get title => pies.map((p) => p.title).join(' | ');
}

/// The window: a strip of tabs, each holding one or more pies side by side.
class HomeScreen extends StatefulWidget {
  const HomeScreen({super.key});

  @override
  State<HomeScreen> createState() => _HomeScreenState();
}

class _HomeScreenState extends State<HomeScreen> {
  final LoggerService _logger = LoggerService();

  int _nextId = 0;
  late final List<_PieTab> _tabs = [_createTab()];
  int _active = 0;

  _Pie _createPie() => _Pie(_nextId++);
  _PieTab _createTab() => _PieTab(_nextId++, _createPie());

  @override
  void dispose() {
    for (final tab in _tabs) {
      tab.scroll.dispose();
    }
    super.dispose();
  }

  void _newTab() {
    setState(() {
      _tabs.add(_createTab());
      _active = _tabs.length - 1;
    });
  }

  void _newPie() {
    final tab = _tabs[_active];
    setState(() => tab.pies.add(_createPie()));
    // Bring the new pie into view when the row is wider than the window.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!tab.scroll.hasClients) return;
      tab.scroll.animateTo(
        tab.scroll.position.maxScrollExtent,
        duration: const Duration(milliseconds: 250),
        curve: Curves.easeOut,
      );
    });
  }

  void _closeTab(_PieTab tab) {
    final index = _tabs.indexOf(tab);
    setState(() {
      _tabs.removeAt(index);
      if (_active > index || _active == _tabs.length) _active--;
    });
    // Dispose once the scroll view has detached.
    WidgetsBinding.instance.addPostFrameCallback((_) => tab.scroll.dispose());
  }

  void _closePie(_PieTab tab, _Pie pie) {
    if (tab.pies.length == 1) {
      _closeTab(tab);
    } else {
      setState(() => tab.pies.remove(pie));
    }
  }

  Future<void> _showLogsDialog() async {
    final logs = await _logger.getLogs();
    if (!mounted) return;

    await showDialog(
      context: context,
      builder: (context) => AlertDialog(
        title: Row(
          children: [
            const Icon(Icons.bug_report, color: Colors.teal),
            const SizedBox(width: 8),
            const Text("Application Logs"),
            const Spacer(),
            IconButton(
              icon: const Icon(Icons.delete_outline), 
              tooltip: "Clear Logs",
              onPressed: () async {
                 await _logger.clearLogs();
                 if (context.mounted) Navigator.pop(context);
              },
            )
          ],
        ),
        content: SizedBox(
          width: 600,
          height: 400,
          child: logs.isEmpty 
              ? const Center(child: Text("No logs found."))
              : ListView.builder(
                  itemCount: logs.length,
                  itemBuilder: (context, index) {
                    final log = logs[logs.length - 1 - index]; // Show newest first
                    final isError = log.contains("[ERROR]");
                    return SelectableText(
                      log, 
                      style: TextStyle(
                        fontFamily: 'Consolas', 
                        fontSize: 12,
                        color: isError ? Colors.red.shade800 : Colors.black87
                      ),
                    );
                  },
                ),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(context), child: const Text("Close")),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final compact = MediaQuery.sizeOf(context).width < 700;
    return Scaffold(
      appBar: AppBar(
        title: const Text('DiskPie'),
        actions: [
          _buildNewButton('New Tab', Icons.tab, _newTab, compact),
          _buildNewButton('New Pie', Icons.vertical_split, _newPie, compact),
          IconButton(
            icon: const Icon(Icons.info_outline),
            tooltip: 'Info',
            onPressed: () {
              showAboutDialog(context: context, applicationName: "DiskPie", applicationVersion: appVersion);
            },
          ),
          IconButton(
            icon: const Icon(Icons.settings),
            tooltip: 'Settings',
            onPressed: () {
              ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text("Settings not implemented yet")));
            },
          ),
          IconButton(
            icon: const Icon(Icons.bug_report),
            tooltip: 'Logs',
            onPressed: _showLogsDialog,
          ),
        ],
        bottom: PreferredSize(
          preferredSize: const Size.fromHeight(40),
          child: _buildTabStrip(),
        ),
      ),
      // IndexedStack keeps hidden tabs alive, so their scans keep running.
      body: IndexedStack(
        index: _active,
        sizing: StackFit.expand,
        children: [for (final tab in _tabs) _buildTab(tab)],
      ),
    );
  }

  Widget _buildNewButton(String label, IconData icon, VoidCallback onPressed, bool compact) {
    if (compact) {
      return IconButton(icon: Icon(icon), tooltip: label, onPressed: onPressed);
    }
    return TextButton.icon(icon: Icon(icon), label: Text(label), onPressed: onPressed);
  }

  Widget _buildTabStrip() {
    final colors = Theme.of(context).colorScheme;
    return SizedBox(
      height: 40,
      width: double.infinity,
      child: SingleChildScrollView(
        scrollDirection: Axis.horizontal,
        padding: const EdgeInsets.symmetric(horizontal: 8),
        child: Row(
          children: [
            for (var i = 0; i < _tabs.length; i++)
              InkWell(
                key: ValueKey('tab-${_tabs[i].id}'),
                onTap: () => setState(() => _active = i),
                child: Container(
                  height: 40,
                  padding: const EdgeInsets.only(left: 12, right: 4),
                  decoration: BoxDecoration(
                    border: Border(
                      bottom: BorderSide(
                        width: 3,
                        color: i == _active ? colors.primary : Colors.transparent,
                      ),
                    ),
                  ),
                  child: Row(
                    children: [
                      ConstrainedBox(
                        constraints: const BoxConstraints(maxWidth: 200),
                        child: Text(
                          _tabs[i].title,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                      if (_tabs.length > 1)
                        IconButton(
                          icon: const Icon(Icons.close, size: 16),
                          tooltip: 'Close tab',
                          visualDensity: VisualDensity.compact,
                          onPressed: () => _closeTab(_tabs[i]),
                        )
                      else
                        const SizedBox(width: 8),
                    ],
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }

  Widget _buildTab(_PieTab tab) {
    final closable = _tabs.length > 1 || tab.pies.length > 1;
    return LayoutBuilder(
      key: ValueKey(tab.id),
      builder: (context, box) {
        final width = max(_kMinPaneWidth, box.maxWidth / tab.pies.length);
        return Scrollbar(
          controller: tab.scroll,
          child: SingleChildScrollView(
            controller: tab.scroll,
            scrollDirection: Axis.horizontal,
            child: Row(
              children: [
                for (final pie in tab.pies)
                  Container(
                    key: ValueKey(pie.id),
                    width: width,
                    height: box.maxHeight,
                    foregroundDecoration: BoxDecoration(
                      border: Border(
                        right: BorderSide(color: Theme.of(context).dividerColor),
                      ),
                    ),
                    child: PiePane(
                      onTitleChanged: (title) => setState(() => pie.title = title),
                      onClose: closable ? () => _closePie(tab, pie) : null,
                    ),
                  ),
              ],
            ),
          ),
        );
      },
    );
  }
}

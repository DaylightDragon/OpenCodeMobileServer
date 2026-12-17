import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'markdown_view.dart';
import 'notebook_screen.dart';
import 'palette.dart';
import 'server/open_code_server.dart';
import 'l10n.dart';

const _bg = Palette.bg;
const _panel = Palette.panel;
const _accent = Palette.accent;
const _muted = Palette.muted;

/// Full-screen notes browser: expandable file tree, quick search, editor and Markdown preview.
class NotesScreen extends StatefulWidget {
  const NotesScreen({super.key, required this.server});

  final OpenCodeServer server;

  @override
  State<NotesScreen> createState() => _NotesScreenState();
}

class _NotesScreenState extends State<NotesScreen> {
  List<Map<String, dynamic>> _tree = [];
  final Set<String> _collapsed = {};
  final _searchCtrl = TextEditingController();
  bool _loading = true;
  String? _error;
  StreamSubscription<Map<String, dynamic>>? _workspaceSubscription;

  @override
  void initState() {
    super.initState();
    _workspaceSubscription = widget.server.bus.stream.listen((event) {
      if (event['type'] == 'workspace.updated' && mounted) {
        unawaited(_load());
      }
    });
    unawaited(_load());
  }

  @override
  void dispose() {
    _workspaceSubscription?.cancel();
    _searchCtrl.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    try {
      final tree = await widget.server.workspaceTree();
      if (!mounted) return;
      setState(() {
        _tree = tree;
        _loading = false;
        _error = null;
      });
    } catch (error) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _error = '$error';
      });
    }
  }

  void _snack(String text) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(text)));
  }

  bool _ancestorsExpanded(String path) {
    final parts = path.split('/');
    var prefix = '';
    for (var i = 0; i < parts.length - 1; i++) {
      prefix = prefix.isEmpty ? parts[i] : '$prefix/${parts[i]}';
      if (_collapsed.contains(prefix)) return false;
    }
    return true;
  }

  List<Map<String, dynamic>> get _visibleEntries {
    final query = _searchCtrl.text.trim().toLowerCase();
    if (query.isNotEmpty) {
      // Show matches and their parent folders, expanded.
      final keep = <String>{};
      for (final entry in _tree) {
        final path = entry['path'] as String;
        if (path.toLowerCase().contains(query)) {
          keep.add(path);
          final parts = path.split('/');
          var prefix = '';
          for (var i = 0; i < parts.length - 1; i++) {
            prefix = prefix.isEmpty ? parts[i] : '$prefix/${parts[i]}';
            keep.add(prefix);
          }
        }
      }
      return _tree.where((e) => keep.contains(e['path'])).toList();
    }
    return _tree.where((e) => _ancestorsExpanded(e['path'] as String)).toList();
  }

  Future<void> _newFolder({String parent = ''}) async {
    final nameCtrl = TextEditingController();
    final ok = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        backgroundColor: _panel,
        title: Text(parent.isEmpty ? L10n.t('Новая папка') : 'Новая папка в $parent'),
        content: TextField(
          controller: nameCtrl,
          autofocus: true,
          decoration: InputDecoration(
            labelText: L10n.t('Название'),
            hintText: L10n.t('Учёба'),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: Text(L10n.t('Отмена')),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: Text(L10n.t('Создать')),
          ),
        ],
      ),
    );
    if (ok == true) {
      final name = nameCtrl.text.trim();
      if (name.isEmpty || name.contains('..') || name.startsWith('.')) {
        _snack(L10n.t('Некорректное имя папки'));
      } else {
        try {
          final path = parent.isEmpty ? name : '$parent/$name';
          await widget.server.createWorkspaceFolder(path);
          await _load();
        } catch (error) {
          _snack(L10n.t('Не удалось создать: {error}', {'error': '$error'}));
        }
      }
    }
    nameCtrl.dispose();
  }

  Future<void> _newNote({String folder = ''}) async {
    final topicCtrl = TextEditingController(text: folder);
    final nameCtrl = TextEditingController();
    final ok = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        backgroundColor: _panel,
        title: Text(L10n.t('Новый файл')),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            TextField(
              controller: topicCtrl,
              decoration: InputDecoration(
                labelText: L10n.t('Папка'),
                hintText: L10n.t('Учёба/Математика или пусто'),
              ),
            ),
            const SizedBox(height: 10),
            TextField(
              controller: nameCtrl,
              autofocus: true,
              decoration: InputDecoration(
                labelText: L10n.t('Имя файла'),
                hintText: L10n.t('файл.md'),
              ),
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: Text(L10n.t('Отмена')),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: Text(L10n.t('Создать')),
          ),
        ],
      ),
    );
    if (ok == true) {
      var topic = topicCtrl.text.trim().replaceAll(RegExp(r'^/+|/+$'), '');
      var name = nameCtrl.text.trim().replaceAll(RegExp(r'^/+'), '');
      if (name.isEmpty) {
        _snack(L10n.t('Укажите имя файла'));
      } else {
        if (!name.split('/').last.contains('.')) name = '$name.md';
        final rel = topic.isEmpty ? name : '$topic/$name';
        final parts = rel.split('/');
        if (parts.any((p) => p.isEmpty || p == '.' || p == '..') ||
            parts.first.startsWith('.')) {
          _snack(L10n.t('Некорректный путь'));
        } else if (_tree.any((e) => e['path'] == rel)) {
          _snack(L10n.t('Файл уже существует'));
        } else {
          try {
            final baseName = name.split('/').last;
            final lower = baseName.toLowerCase();
            final isMd = lower.endsWith('.md');
            final isNotebook = lower.endsWith('.ipynb');
            await widget.server.createWorkspaceNote(
              rel,
              isMd
                  ? '# ${baseName.replaceAll(RegExp(r'\.md$'), '')}\n\n'
                  : isNotebook
                  ? '{"cells":[],"metadata":{},"nbformat":4,"nbformat_minor":5}\n'
                  : '',
            );
            await _load();
            if (!mounted) return;
            await _openFile(rel, startEditing: true);
            await _load();
          } catch (error) {
            _snack(L10n.t('Не удалось создать: {error}', {'error': '$error'}));
          }
        }
      }
    }
    topicCtrl.dispose();
    nameCtrl.dispose();
  }

  Future<void> _rename(Map<String, dynamic> entry) async {
    final oldPath = entry['path'] as String;
    final ctrl = TextEditingController(text: oldPath);
    final ok = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        backgroundColor: _panel,
        title: Text(L10n.t('Переименовать / переместить')),
        content: TextField(
          controller: ctrl,
          autofocus: true,
          decoration: InputDecoration(
            labelText: L10n.t('Новый путь'),
            hintText: 'math/new-name.md',
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: Text(L10n.t('Отмена')),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: Text(L10n.t('Переместить')),
          ),
        ],
      ),
    );
    if (ok == true) {
      final newPath = ctrl.text.trim().replaceAll(RegExp(r'^/+'), '');
      if (newPath.isNotEmpty && newPath != oldPath) {
        try {
          await widget.server.moveWorkspacePath(oldPath, newPath);
          await _load();
          _snack(L10n.t('Перемещено: {path}', {'path': newPath}));
        } catch (error) {
          _snack(L10n.t('Ошибка: {error}', {'error': '$error'}));
        }
      }
    }
    ctrl.dispose();
  }

  Future<void> _delete(Map<String, dynamic> entry) async {
    final path = entry['path'] as String;
    final isDir = entry['type'] == 'directory';
    final ok = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        backgroundColor: _panel,
        title: Text(
          isDir ? L10n.t('Убрать папку в корзину?') : L10n.t('Убрать файл в корзину?'),
        ),
        content: Text(
          L10n.t('{path}\n\nФайл переместится в скрытую папку .trash внутри рабочей папки.', {'path': path}),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: Text(L10n.t('Отмена')),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: Text(L10n.t('Убрать')),
          ),
        ],
      ),
    );
    if (ok == true) {
      final result = await widget.server.softDeleteWorkspacePath(path);
      if (result.isError) {
        _snack(result.output);
      } else {
        await _load();
        _snack(L10n.t('Перемещено в .trash'));
      }
    }
  }

  Future<void> _openFile(String path, {bool startEditing = false}) async {
    await Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => path.toLowerCase().endsWith('.ipynb')
            ? NotebookScreen(server: widget.server, path: path)
            : FileViewerScreen(
                server: widget.server,
                initialPath: path,
                startEditing: startEditing,
              ),
      ),
    );
    await _load();
  }

  @override
  Widget build(BuildContext context) {
    final entries = _visibleEntries;
    return Scaffold(
      backgroundColor: _bg,
      appBar: AppBar(
        backgroundColor: _bg,
        surfaceTintColor: Colors.transparent,
        title: Text(
          L10n.t('Файлы'),
          style: TextStyle(fontSize: 18, fontWeight: FontWeight.w600),
        ),
        actions: [
          IconButton(
            tooltip: L10n.t('Новая папка'),
            onPressed: () => _newFolder(),
            icon: const Icon(Icons.create_new_folder_outlined),
          ),
          IconButton(
            tooltip: L10n.t('Новый файл'),
            onPressed: () => _newNote(),
            icon: const Icon(Icons.note_add_outlined),
          ),
          IconButton(
            tooltip: L10n.t('Обновить'),
            onPressed: _load,
            icon: const Icon(Icons.refresh_rounded),
          ),
        ],
      ),
      body: Column(
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(14, 4, 14, 8),
            child: TextField(
              controller: _searchCtrl,
              onChanged: (_) => setState(() {}),
              decoration: InputDecoration(
                hintText: L10n.t('Поиск по файлам и папкам…'),
                prefixIcon: const Icon(
                  Icons.search_rounded,
                  size: 19,
                  color: _muted,
                ),
                suffixIcon: _searchCtrl.text.isEmpty
                    ? null
                    : IconButton(
                        icon: const Icon(
                          Icons.close_rounded,
                          size: 18,
                          color: _muted,
                        ),
                        onPressed: () {
                          _searchCtrl.clear();
                          setState(() {});
                        },
                      ),
              ),
            ),
          ),
          Expanded(
            child: _loading
                ? const Center(child: CircularProgressIndicator())
                : _error != null
                ? Center(
                    child: Padding(
                      padding: const EdgeInsets.all(20),
                      child: Text(
                        L10n.t('Ошибка: {error}', {'error': '$_error'}),
                        style: const TextStyle(color: _muted),
                      ),
                    ),
                  )
                : RefreshIndicator(
                    onRefresh: _load,
                    child: entries.isEmpty
                        ? ListView(
                            children: [
                              const SizedBox(height: 80),
                              Center(
                                child: Text(
                                  _searchCtrl.text.trim().isEmpty
                                      ? L10n.t('Файлов пока нет')
                                      : L10n.t('Ничего не найдено'),
                                  style: const TextStyle(color: _muted),
                                ),
                              ),
                            ],
                          )
                        : ListView.builder(
                            padding: const EdgeInsets.only(bottom: 24),
                            itemCount: entries.length,
                            itemBuilder: (context, index) =>
                                _entryRow(entries[index]),
                          ),
                  ),
          ),
        ],
      ),
    );
  }

  Widget _entryRow(Map<String, dynamic> entry) {
    final path = entry['path'] as String;
    final isDir = entry['type'] == 'directory';
    final depth = path.split('/').length - 1;
    final collapsed = _collapsed.contains(path);
    final filtering = _searchCtrl.text.trim().isNotEmpty;
    return InkWell(
      onTap: isDir
          ? () => setState(
              () => collapsed ? _collapsed.remove(path) : _collapsed.add(path),
            )
          : () => _openFile(path),
      child: Container(
        padding: EdgeInsets.only(
          left: 10 + depth * 16.0,
          top: 4,
          bottom: 4,
          right: 4,
        ),
        child: Row(
          children: [
            if (isDir)
              Icon(
                collapsed && !filtering
                    ? Icons.chevron_right_rounded
                    : Icons.expand_more_rounded,
                size: 19,
                color: _muted,
              )
            else
              const SizedBox(width: 19),
            const SizedBox(width: 2),
            Icon(
              isDir
                  ? (collapsed && !filtering
                        ? Icons.folder_outlined
                        : Icons.folder_rounded)
                  : _fileIcon(path),
              size: 19,
              color: isDir ? _accent : _muted,
            ),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                entry['name'] as String,
                style: TextStyle(
                  fontSize: 13.5,
                  fontWeight: isDir ? FontWeight.w600 : FontWeight.w400,
                  height: 1.25,
                ),
                overflow: TextOverflow.ellipsis,
              ),
            ),
            if (isDir)
              IconButton(
                tooltip: L10n.t('Файл в папке'),
                visualDensity: VisualDensity.compact,
                icon: const Icon(Icons.add_rounded, size: 19, color: _muted),
                onPressed: () => _newNote(folder: path),
              ),
            PopupMenuButton<String>(
              padding: EdgeInsets.zero,
              icon: const Icon(
                Icons.more_vert_rounded,
                size: 18,
                color: _muted,
              ),
              color: _panel,
              onSelected: (value) {
                if (value == 'rename') _rename(entry);
                if (value == 'delete') _delete(entry);
                if (value == 'new') _newNote(folder: path);
              },
              itemBuilder: (context) => [
                if (isDir)
                  PopupMenuItem(value: 'new', child: Text(L10n.t('Новый файл'))),
                PopupMenuItem(
                  value: 'rename',
                  child: Text(
                    isDir
                        ? L10n.t('Переименовать / переместить')
                        : L10n.t('Переименовать / переместить'),
                  ),
                ),
                PopupMenuItem(
                  value: 'delete',
                  child: Text(L10n.t('Убрать в корзину')),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  IconData _fileIcon(String path) {
    final lower = path.toLowerCase();
    if (lower.endsWith('.md') || lower.endsWith('.markdown')) {
      return Icons.article_rounded;
    }
    if (lower.endsWith('.ipynb')) {
      return Icons.code_rounded;
    }
    if (RegExp(r'\.(png|jpe?g|gif|webp|bmp)$').hasMatch(lower)) {
      return Icons.image_outlined;
    }
    if (lower.endsWith('.json') ||
        lower.endsWith('.yaml') ||
        lower.endsWith('.yml')) {
      return Icons.data_object_rounded;
    }
    return Icons.description_outlined;
  }
}

/// Note viewer/editor with rendered Markdown preview, autosave and file operations.
class FileViewerScreen extends StatefulWidget {
  const FileViewerScreen({
    super.key,
    required this.server,
    required this.initialPath,
    this.startEditing = false,
  });

  final OpenCodeServer server;
  final String initialPath;
  final bool startEditing;

  @override
  State<FileViewerScreen> createState() => _FileViewerScreenState();
}

class _FileViewerScreenState extends State<FileViewerScreen> {
  late String _path;
  final _controller = TextEditingController();
  bool _loading = true;
  bool _editing = false;
  bool _dirty = false;
  bool _saving = false;
  bool _binary = false;
  Timer? _saveTimer;

  @override
  void initState() {
    super.initState();
    _path = widget.initialPath;
    _editing = widget.startEditing;
    unawaited(_load());
  }

  @override
  void dispose() {
    _saveTimer?.cancel();
    if (_dirty) {
      unawaited(widget.server.writeWorkspaceText(_path, _controller.text));
    }
    _controller.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    try {
      final text = await widget.server.readWorkspaceText(_path);
      if (!mounted) return;
      _controller.text = text;
      setState(() {
        _loading = false;
        _dirty = false;
        _binary = false;
      });
    } catch (error) {
      if (!mounted) return;
      setState(() => _loading = false);
      _snack(L10n.t('Не удалось открыть файл: {error}', {'error': '$error'}));
    }
  }

  void _snack(String text) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(text)));
  }

  bool get _isMarkdown {
    final lower = _path.toLowerCase();
    return lower.endsWith('.md') ||
        lower.endsWith('.markdown') ||
        lower.endsWith('.txt');
  }

  Future<void> _save({bool quiet = false}) async {
    _saveTimer?.cancel();
    if (_saving) return;
    setState(() => _saving = true);
    try {
      await widget.server.writeWorkspaceText(_path, _controller.text);
      if (!mounted) return;
      setState(() {
        _dirty = false;
        _saving = false;
      });
      if (!quiet) _snack(L10n.t('Сохранено'));
    } catch (error) {
      if (!mounted) return;
      setState(() => _saving = false);
      _snack(L10n.t('Ошибка сохранения: {error}', {'error': '$error'}));
    }
  }

  void _onChanged(String value) {
    setState(() => _dirty = true);
    _saveTimer?.cancel();
    _saveTimer = Timer(
      const Duration(milliseconds: 900),
      () => unawaited(_save(quiet: true)),
    );
  }

  Future<void> _rename() async {
    final ctrl = TextEditingController(text: _path);
    final ok = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        backgroundColor: _panel,
        title: Text(L10n.t('Переименовать / переместить')),
        content: TextField(
          controller: ctrl,
          autofocus: true,
          decoration: InputDecoration(labelText: L10n.t('Новый путь')),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: Text(L10n.t('Отмена')),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: Text(L10n.t('Переместить')),
          ),
        ],
      ),
    );
    if (ok == true) {
      final newPath = ctrl.text.trim().replaceAll(RegExp(r'^/+'), '');
      if (newPath.isNotEmpty && newPath != _path) {
        try {
          if (_dirty) await _save(quiet: true);
          await widget.server.moveWorkspacePath(_path, newPath);
          if (!mounted) return;
          setState(() => _path = newPath);
          _snack(L10n.t('Перемещено: {path}', {'path': newPath}));
        } catch (error) {
          _snack(L10n.t('Ошибка: {error}', {'error': '$error'}));
        }
      }
    }
    ctrl.dispose();
  }

  Future<void> _delete() async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        backgroundColor: _panel,
        title: Text(L10n.t('Убрать в корзину?')),
        content: Text(
          L10n.t('{path}\n\nФайл переместится в скрытую папку .trash внутри рабочей папки.', {'path': _path}),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: Text(L10n.t('Отмена')),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: Text(L10n.t('Убрать')),
          ),
        ],
      ),
    );
    if (ok == true) {
      _saveTimer?.cancel();
      _dirty = false;
      final result = await widget.server.softDeleteWorkspacePath(_path);
      if (result.isError) {
        _snack(result.output);
      } else if (mounted) {
        Navigator.of(context).pop();
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final name = _path.split('/').last;
    return Scaffold(
      backgroundColor: _bg,
      appBar: AppBar(
        backgroundColor: _bg,
        surfaceTintColor: Colors.transparent,
        title: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              name,
              style: const TextStyle(
                fontSize: 17,
                fontWeight: FontWeight.w700,
                fontFamily: 'serif',
              ),
              overflow: TextOverflow.ellipsis,
            ),
            Text(
              _path,
              style: const TextStyle(
                fontSize: 10.5,
                color: _muted,
                fontFamily: 'monospace',
              ),
              overflow: TextOverflow.ellipsis,
            ),
          ],
        ),
        actions: [
          IconButton(
            tooltip: _editing ? L10n.t('Предпросмотр') : L10n.t('Редактировать'),
            onPressed: _loading
                ? null
                : () {
                    if (_editing && _dirty) unawaited(_save(quiet: true));
                    setState(() => _editing = !_editing);
                  },
            icon: Icon(
              _editing ? Icons.visibility_rounded : Icons.edit_outlined,
              color: _accent,
            ),
          ),
          IconButton(
            tooltip: L10n.t('Сохранить'),
            onPressed: _loading || !_dirty ? null : () => _save(),
            icon: _saving
                ? const SizedBox(
                    width: 18,
                    height: 18,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  )
                : Icon(Icons.save_outlined, color: _dirty ? _accent : _muted),
          ),
          PopupMenuButton<String>(
            color: _panel,
            icon: const Icon(Icons.more_vert_rounded, color: _muted),
            onSelected: (value) {
              if (value == 'rename') _rename();
              if (value == 'delete') _delete();
              if (value == 'copy') {
                unawaited(
                  Clipboard.setData(ClipboardData(text: _controller.text)),
                );
                _snack(L10n.t('Текст скопирован'));
              }
            },
            itemBuilder: (context) => [
              PopupMenuItem(value: 'copy', child: Text(L10n.t('Копировать текст'))),
              PopupMenuItem(
                value: 'rename',
                child: Text(L10n.t('Переименовать / переместить')),
              ),
              PopupMenuItem(value: 'delete', child: Text(L10n.t('Убрать в корзину'))),
            ],
          ),
        ],
      ),
      body: _loading
          ? const Center(child: CircularProgressIndicator())
          : _binary
          ? Center(
              child: Text(L10n.t('Бинарный файл'), style: TextStyle(color: _muted)),
            )
          : _editing
          ? Padding(
              padding: const EdgeInsets.fromLTRB(12, 4, 12, 12),
              child: TextField(
                controller: _controller,
                onChanged: _onChanged,
                maxLines: null,
                expands: true,
                textAlignVertical: TextAlignVertical.top,
                style: const TextStyle(
                  fontFamily: 'monospace',
                  fontSize: 13,
                  height: 1.45,
                ),
                decoration: InputDecoration(
                  border: InputBorder.none,
                  enabledBorder: InputBorder.none,
                  focusedBorder: InputBorder.none,
                  filled: false,
                  hintText: L10n.t('Текст файла (Markdown поддерживается)…'),
                ),
              ),
            )
          : SingleChildScrollView(
              padding: const EdgeInsets.fromLTRB(16, 10, 16, 32),
              child: _isMarkdown
                  ? MarkdownView(_controller.text)
                  : SelectableText(
                      _controller.text,
                      style: const TextStyle(
                        fontFamily: 'monospace',
                        fontSize: 12.5,
                        height: 1.45,
                        color: Palette.ink,
                      ),
                    ),
            ),
    );
  }
}

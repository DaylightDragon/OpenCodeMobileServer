import 'dart:io';

import 'package:flutter/material.dart';

import 'l10n.dart';
import 'palette.dart';
import 'server/open_code_server.dart';

const _panel = Palette.panel;
const _field = Palette.field;
const _border = Palette.border;
const _muted = Palette.muted;
const _danger = Palette.danger;

enum _ImportMode { folder, replace }

/// Asks where to put a file opened from another app: into a workspace folder
/// under a chosen name or by replacing an existing workspace file.
Future<String?> showIncomingFileDialog(
  BuildContext context, {
  required OpenCodeServer server,
  required Map<String, dynamic> file,
}) {
  return showDialog<String>(
    context: context,
    barrierDismissible: false,
    builder: (_) =>
        _IncomingFileDialog(server: server, file: file),
  );
}

class _IncomingFileDialog extends StatefulWidget {
  const _IncomingFileDialog({required this.server, required this.file});

  final OpenCodeServer server;
  final Map<String, dynamic> file;

  @override
  State<_IncomingFileDialog> createState() => _IncomingFileDialogState();
}

class _IncomingFileDialogState extends State<_IncomingFileDialog> {
  _ImportMode _mode = _ImportMode.folder;
  late final TextEditingController _folderCtrl;
  late final TextEditingController _nameCtrl;
  List<String> _files = [];
  String? _selectedFile;
  String? _error;
  bool _loadingFiles = true;
  bool _saving = false;

  String get _tempPath => widget.file['path'] as String? ?? '';
  String get _originalName => widget.file['name'] as String? ?? 'file';

  @override
  void initState() {
    super.initState();
    _folderCtrl = TextEditingController();
    _nameCtrl = TextEditingController(text: _originalName);
    _loadFiles();
  }

  @override
  void dispose() {
    _folderCtrl.dispose();
    _nameCtrl.dispose();
    super.dispose();
  }

  Future<void> _loadFiles() async {
    try {
      final files = await widget.server.workspaceFiles();
      if (!mounted) return;
      setState(() {
        _files = files;
        _loadingFiles = false;
      });
    } catch (_) {
      if (!mounted) return;
      setState(() => _loadingFiles = false);
    }
  }

  String _formatSize(int bytes) {
    if (bytes < 1024) return '$bytes B';
    if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(1)} KB';
    return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
  }

  String? _validateRelative(String raw) {
    final clean = raw.trim().replaceAll('\\', '/');
    if (clean.isEmpty || clean.startsWith('/')) return null;
    for (final segment in clean.split('/')) {
      if (segment.isEmpty ||
          segment == '.' ||
          segment == '..' ||
          segment.startsWith('.')) {
        return null;
      }
    }
    return clean;
  }

  Future<bool> _confirmReplace(String path) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        backgroundColor: _panel,
        title: Text(L10n.t('Файл уже существует')),
        content: Text(
          L10n.t('Заменить файл {path}?', {'path': path}),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: Text(L10n.t('Отмена')),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: Text(L10n.t('Заменить')),
          ),
        ],
      ),
    );
    return ok == true;
  }

  Future<void> _saveFolder() async {
    final folder = _folderCtrl.text.trim().replaceAll('\\', '/');
    var name = _nameCtrl.text.trim().replaceAll('\\', '/');
    while (name.startsWith('/')) {
      name = name.substring(1);
    }
    final folderClean = folder.replaceAll(RegExp(r'^/+|/+$'), '');
    final rel = folderClean.isEmpty ? name : '$folderClean/$name';
    final clean = _validateRelative(rel);
    if (clean == null) {
      setState(() => _error = L10n.t('Некорректный путь'));
      return;
    }
    try {
      final exists = (await widget.server.workspaceFiles()).contains(clean);
      if (exists) {
        final confirmed = await _confirmReplace(clean);
        if (!confirmed) return;
      }
      await _writeBytes(clean);
    } catch (error) {
      if (!mounted) return;
      setState(() => _error = L10n.t('Ошибка: {error}', {'error': '$error'}));
    }
  }

  Future<void> _saveReplace() async {
    final target = _selectedFile;
    if (target == null || target.isEmpty) {
      setState(() => _error = L10n.t('Выберите файл'));
      return;
    }
    try {
      await _writeBytes(target);
    } catch (error) {
      if (!mounted) return;
      setState(() => _error = L10n.t('Ошибка: {error}', {'error': '$error'}));
    }
  }

  Future<void> _writeBytes(String relativePath) async {
    setState(() {
      _saving = true;
      _error = null;
    });
    try {
      final bytes = await File(_tempPath).readAsBytes();
      await widget.server.writeWorkspaceBytes(relativePath, bytes);
      if (!mounted) return;
      Navigator.of(context).pop(relativePath);
    } catch (error) {
      if (!mounted) return;
      setState(() {
        _saving = false;
        _error = L10n.t('Не удалось сохранить: {error}', {'error': '$error'});
      });
    }
  }

  Future<void> _pickReplaceFile() async {
    final picked = await showDialog<String>(
      context: context,
      builder: (_) => _FilePickerDialog(files: _files),
    );
    if (picked == null || !mounted) return;
    setState(() {
      _selectedFile = picked;
      _error = null;
    });
  }

  @override
  Widget build(BuildContext context) {
    final name = _originalName;
    final mime = widget.file['mime'] as String? ?? 'application/octet-stream';
    final size = (widget.file['size'] as num?)?.toInt() ?? 0;
    return AlertDialog(
      backgroundColor: _panel,
      insetPadding: const EdgeInsets.symmetric(horizontal: 22, vertical: 24),
      titlePadding: const EdgeInsets.fromLTRB(18, 16, 18, 6),
      contentPadding: const EdgeInsets.fromLTRB(18, 4, 18, 8),
      title: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(
            L10n.t('Открыть в рабочей папке'),
            style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w600),
          ),
          const SizedBox(height: 4),
          Text(
            '$name · ${_formatSize(size)} · $mime',
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
            style: const TextStyle(fontSize: 11, color: _muted),
          ),
        ],
      ),
      content: SizedBox(
        width: 420,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              SegmentedButton<_ImportMode>(
                segments: [
                  ButtonSegment(
                    value: _ImportMode.folder,
                    icon: const Icon(Icons.folder_outlined, size: 17),
                    label: Text(L10n.t('В папку')),
                  ),
                  ButtonSegment(
                    value: _ImportMode.replace,
                    icon: const Icon(Icons.find_replace_rounded, size: 17),
                    label: Text(L10n.t('Заменить файл')),
                  ),
                ],
                selected: {_mode},
                onSelectionChanged: _saving
                    ? null
                    : (selection) => setState(() {
                        _mode = selection.first;
                        _error = null;
                      }),
              ),
              const SizedBox(height: 14),
              if (_mode == _ImportMode.folder) ...[
                TextField(
                  controller: _folderCtrl,
                  enabled: !_saving,
                  decoration: InputDecoration(
                    labelText: L10n.t('Папка (пусто = корень)'),
                    hintText: L10n.t('например, Учёба/Математика'),
                  ),
                ),
                const SizedBox(height: 10),
                TextField(
                  controller: _nameCtrl,
                  enabled: !_saving,
                  decoration: InputDecoration(
                    labelText: L10n.t('Имя файла'),
                  ),
                ),
              ] else ...[
                if (_loadingFiles)
                  const Padding(
                    padding: EdgeInsets.symmetric(vertical: 12),
                    child: Center(
                      child: SizedBox(
                        width: 20,
                        height: 20,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      ),
                    ),
                  )
                else if (_files.isEmpty)
                  Text(
                    L10n.t('Файлов пока нет'),
                    style: const TextStyle(fontSize: 13, color: _muted),
                  )
                else ...[
                  OutlinedButton.icon(
                    onPressed: _saving ? null : _pickReplaceFile,
                    icon: const Icon(Icons.article_outlined, size: 18),
                    label: Text(
                      _selectedFile == null
                          ? L10n.t('Выбрать файл для замены')
                          : L10n.t('Выбранный файл'),
                    ),
                  ),
                  const SizedBox(height: 8),
                  Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 10,
                      vertical: 8,
                    ),
                    decoration: BoxDecoration(
                      color: _field,
                      border: Border.all(color: _border),
                      borderRadius: BorderRadius.circular(4),
                    ),
                    child: Text(
                      _selectedFile ?? L10n.t('Файл не выбран'),
                      style: TextStyle(
                        fontSize: 12.5,
                        fontFamily: 'monospace',
                        color: _selectedFile == null ? _muted : Palette.ink,
                      ),
                    ),
                  ),
                ],
              ],
              if (_error != null) ...[
                const SizedBox(height: 10),
                Text(
                  _error!,
                  style: const TextStyle(fontSize: 12, color: _danger),
                ),
              ],
            ],
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: _saving ? null : () => Navigator.of(context).pop(),
          child: Text(L10n.t('Отмена')),
        ),
        FilledButton(
          onPressed: _saving
              ? null
              : () {
                  if (_mode == _ImportMode.folder) {
                    _saveFolder();
                  } else {
                    _saveReplace();
                  }
                },
          child: _saving
              ? const SizedBox(
                  width: 16,
                  height: 16,
                  child: CircularProgressIndicator(strokeWidth: 2),
                )
              : Text(
                  _mode == _ImportMode.folder
                      ? L10n.t('Сохранить')
                      : L10n.t('Заменить'),
                ),
        ),
      ],
    );
  }
}

class _FilePickerDialog extends StatefulWidget {
  const _FilePickerDialog({required this.files});

  final List<String> files;

  @override
  State<_FilePickerDialog> createState() => _FilePickerDialogState();
}

class _FilePickerDialogState extends State<_FilePickerDialog> {
  final _searchCtrl = TextEditingController();

  @override
  void dispose() {
    _searchCtrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final query = _searchCtrl.text.trim().toLowerCase();
    final files = query.isEmpty
        ? widget.files
        : widget.files.where((f) => f.toLowerCase().contains(query)).toList();
    return AlertDialog(
      backgroundColor: _panel,
      title: Text(L10n.t('Выбрать файл для замены')),
      content: SizedBox(
        width: 420,
        height: 360,
        child: Column(
          children: [
            TextField(
              controller: _searchCtrl,
              onChanged: (_) => setState(() {}),
              decoration: InputDecoration(
                hintText: L10n.t('Поиск по файлам и папкам…'),
                prefixIcon: const Icon(
                  Icons.search_rounded,
                  size: 18,
                  color: _muted,
                ),
              ),
            ),
            const SizedBox(height: 8),
            Expanded(
              child: files.isEmpty
                  ? Center(
                      child: Text(
                        L10n.t('Ничего не найдено'),
                        style: const TextStyle(color: _muted),
                      ),
                    )
                  : ListView.builder(
                      itemCount: files.length,
                      itemBuilder: (context, index) {
                        final path = files[index];
                        return ListTile(
                          dense: true,
                          contentPadding: const EdgeInsets.symmetric(
                            horizontal: 4,
                          ),
                          title: Text(
                            path,
                            style: const TextStyle(
                              fontSize: 13,
                              fontFamily: 'monospace',
                            ),
                          ),
                          onTap: () => Navigator.of(context).pop(path),
                        );
                      },
                    ),
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: Text(L10n.t('Отмена')),
        ),
      ],
    );
  }
}

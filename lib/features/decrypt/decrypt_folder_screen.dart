import 'dart:io';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:go_router/go_router.dart';
import 'package:path/path.dart' as p;
import '../../core/bulk_plan.dart';
import '../../core/bulk_settings.dart';
import '../../core/saf_bridge.dart';
import '../../core/saf_source.dart';
import '../../shared/theme/app_theme.dart';
import '../../shared/widgets/bulk_destination_section.dart';
import '../../shared/widgets/latch_button.dart';
import '../encrypt/encrypt_folder_screen.dart';

class DecryptFolderScreen extends StatefulWidget {
  final FolderPicker? pickFolder;
  final FolderEnumerator? enumerate;
  final TreePicker? pickTree;
  final TreeEnumerator? enumerateTree;
  final BulkFolderPicker? pickDestination;

  const DecryptFolderScreen({
    super.key,
    this.pickFolder,
    this.enumerate,
    this.pickTree,
    this.enumerateTree,
    this.pickDestination,
  });

  @override
  State<DecryptFolderScreen> createState() => _DecryptFolderScreenState();
}

class _DecryptFolderScreenState extends State<DecryptFolderScreen> {
  BulkInventory? _inv;
  String? _treeUri;
  bool _recursive = false;
  bool _deleteContainers = false;
  bool _confirmedLarge = false;
  BulkDestination? _dest;
  // True while the folder in _dest is the one just granted as the source, so
  // picking another source replaces it but a folder the user chose is kept.
  bool _destFromSource = false;
  bool _busy = false;
  String? _error;

  Future<void> _choose() async {
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      if (_useTree) {
        final tree = await (widget.pickTree ?? SafBridge.pickTree)();
        if (tree == null) return;
        await _scanTree(tree, _recursive);
      } else {
        final root = await (widget.pickFolder ?? _defaultPick)();
        if (root == null) return;
        _treeUri = null;
        await _scan(root, _recursive);
      }
    } catch (_) {
      _error = 'Couldn\'t read that folder. Pick another one.';
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<String?> _defaultPick() => FilePicker.platform.getDirectoryPath();

  // A folder picked as a path cannot be read on Android 11+, so there the
  // folder is a persisted grant and everything goes through it.
  bool get _useTree =>
      widget.pickTree != null ||
      (widget.pickFolder == null && Platform.isAndroid);

  Future<void> _scanTree(String treeUri, bool recursive) async {
    final enumerate =
        widget.enumerateTree ??
        (u, rec) => SafSource.enumerate(u, BulkMode.decrypt, recursive: rec);
    final inv = await enumerate(treeUri, recursive);
    _treeUri = treeUri;
    await _adopt(inv, recursive, sourceTree: treeUri);
  }

  Future<void> _scan(String root, bool recursive) async {
    final enumerate =
        widget.enumerate ??
        (r, rec) => BulkPlan.enumerate(r, BulkMode.decrypt, recursive: rec);
    final inv = await enumerate(root, recursive);
    await _adopt(inv, recursive);
  }

  Future<void> _adopt(
    BulkInventory inv,
    bool recursive, {
    String? sourceTree,
  }) async {
    final placement = _dest == null
        ? await BulkSettings.outputPlacement()
        : null;
    if (!mounted) return;
    setState(() {
      if (placement != null) _dest = BulkDestination(placement: placement);
      final dest = _dest!;
      if (sourceTree != null && (!dest.hasFolder || _destFromSource)) {
        _dest = dest.withFolder(
          treeUri: sourceTree,
          label: p.basename(inv.root),
        );
        _destFromSource = true;
      }
      _inv = inv;
      _recursive = recursive;
      _confirmedLarge = false;
    });
  }

  Future<void> _toggleRecursive(bool v) async {
    final inv = _inv;
    if (inv == null) return;
    // Nothing to add or leave out: flipping the switch cannot change the list,
    // so don't re-walk the folder through the provider.
    if (inv.subfolders == 0 && inv.excludedInSubfolders == 0) {
      setState(() => _recursive = v);
      return;
    }
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final tree = _treeUri;
      if (tree != null) {
        await _scanTree(tree, v);
      } else {
        await _scan(inv.root, v);
      }
    } catch (_) {
      _error = 'Couldn\'t read that folder.';
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  bool get _needsConfirm => (_inv?.items.length ?? 0) > bulkConfirmThreshold;

  bool get _canContinue =>
      !_busy &&
      _inv != null &&
      (_dest?.isReady ?? false) &&
      _inv!.items.isNotEmpty &&
      (!_needsConfirm || _confirmedLarge);

  void _continue() {
    final inv = _inv!;
    context.push(
      '/decrypt/passphrase',
      extra: {
        'files': [for (final i in inv.items) i.sourcePath],
        'bulk': {
          'inventory': inv,
          'deleteSources': _deleteContainers,
          'destination': _dest,
        },
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    final t = Theme.of(context).textTheme;
    final inv = _inv;
    return Scaffold(
      appBar: AppBar(
        leading: BackButton(onPressed: () => context.pop()),
        title: const Text('Unlock a folder'),
      ),
      body: SafeArea(
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 16),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(
                child: inv == null
                    ? Center(
                        child: _busy
                            ? const _ScanSpinner()
                            : Text(
                                _error ??
                                    'Choose a folder. Every .latch file in '
                                        'it is unlocked.',
                                style: t.bodyMedium,
                                textAlign: TextAlign.center,
                              ),
                      )
                    : _Summary(
                        inv: inv,
                        recursive: _recursive,
                        deleteContainers: _deleteContainers,
                        destination: _dest!,
                        pickDestination: widget.pickDestination,
                        onDestination: (d) => setState(() {
                          if (d.treeUri != _dest?.treeUri ||
                              d.dir != _dest?.dir) {
                            _destFromSource = false;
                          }
                          _dest = d;
                        }),
                        confirmedLarge: _confirmedLarge,
                        needsConfirm: _needsConfirm,
                        busy: _busy,
                        error: _error,
                        onRecursive: _toggleRecursive,
                        onDelete: (v) => setState(() => _deleteContainers = v),
                        onConfirm: (v) => setState(() => _confirmedLarge = v),
                      ),
              ),
              const SizedBox(height: 12),
              if (inv == null)
                LatchPrimaryButton(
                  label: 'Choose a folder',
                  semanticsId: 'decrypt_folder_pick',
                  onPressed: _busy ? null : _choose,
                )
              else ...[
                LatchSecondaryButton(
                  label: 'Choose a different folder',
                  semanticsId: 'decrypt_folder_repick',
                  onPressed: _busy ? null : _choose,
                ),
                const SizedBox(height: 8),
                LatchPrimaryButton(
                  label: 'Enter passphrase',
                  semanticsId: 'decrypt_folder_continue',
                  onPressed: _canContinue ? _continue : null,
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}

class _Summary extends StatelessWidget {
  final BulkInventory inv;
  final bool recursive;
  final bool deleteContainers;
  final BulkDestination destination;
  final BulkFolderPicker? pickDestination;
  final ValueChanged<BulkDestination> onDestination;
  final bool confirmedLarge;
  final bool needsConfirm;
  final bool busy;
  final String? error;
  final ValueChanged<bool> onRecursive;
  final ValueChanged<bool> onDelete;
  final ValueChanged<bool> onConfirm;

  const _Summary({
    required this.inv,
    required this.recursive,
    required this.deleteContainers,
    required this.destination,
    required this.pickDestination,
    required this.onDestination,
    required this.confirmedLarge,
    required this.needsConfirm,
    required this.busy,
    required this.error,
    required this.onRecursive,
    required this.onDelete,
    required this.onConfirm,
  });

  @override
  Widget build(BuildContext context) {
    final t = Theme.of(context).textTheme;
    final n = inv.items.length;
    final est = BulkPlan.estimateDuration(
      fileCount: n,
      totalBytes: inv.totalBytes,
      keyMode: BulkKeyMode.perFile,
      verified: deleteContainers,
    );
    return ListView(
      children: [
        Text(p.basename(inv.root), style: t.headlineMedium),
        const SizedBox(height: 4),
        Text(
          '$n locked file${n == 1 ? '' : 's'} · ${describeBytes(inv.totalBytes)}'
          ' · ${describeDuration(est)}',
          style: t.bodyMedium,
        ),
        if (inv.sourceTreeUri != null) ...[
          const SizedBox(height: 8),
          Text(bulkStagingNote, style: t.bodySmall),
        ],
        if (error != null) ...[
          const SizedBox(height: 8),
          Text(error!, style: t.bodySmall?.copyWith(color: LatchColors.danger)),
        ],
        const SizedBox(height: 12),
        SwitchListTile(
          contentPadding: EdgeInsets.zero,
          title: const Text('Include subfolders'),
          subtitle: Text(
            recursive && inv.subfolders > 0
                ? '${inv.subfolders} subfolder${inv.subfolders == 1 ? '' : 's'} included.'
                : inv.excludedInSubfolders > 0
                ? '${inv.excludedInSubfolders} file${inv.excludedInSubfolders == 1 ? '' : 's'} '
                      'in subfolders will be left out.'
                : 'Only files directly in this folder.',
          ),
          value: recursive,
          onChanged: busy ? null : onRecursive,
        ),
        const SizedBox(height: 12),
        BulkDestinationSection(
          value: destination,
          sourceRoot: inv.root,
          decrypt: true,
          enabled: !busy,
          pickFolder: pickDestination,
          onChanged: onDestination,
        ),
        if (inv.skipped.isNotEmpty) ...[
          const SizedBox(height: 12),
          Text(
            '${inv.skipped.length} skipped (not unlockable here)',
            style: t.titleSmall,
          ),
          for (final s in inv.skipped.take(20))
            Text('${s.relativePath} — ${s.reason}', style: t.bodySmall),
          if (inv.skipped.length > 20)
            Text('… and ${inv.skipped.length - 20} more', style: t.bodySmall),
        ],
        const SizedBox(height: 12),
        SwitchListTile(
          contentPadding: EdgeInsets.zero,
          title: const Text('Delete locked files afterwards'),
          subtitle: const Text(
            'Each locked file is removed only after its unlocked copy has '
            'been checked against it by unlocking it a second time. This '
            'reads every file twice, so it takes longer. Empty folders are '
            'left in place. If the app is stopped partway, no locked file is '
            'lost; run the folder again to finish. Files that were already '
            'unlocked are skipped.',
          ),
          value: deleteContainers,
          onChanged: onDelete,
        ),
        const SizedBox(height: 8),
        Container(
          padding: const EdgeInsets.all(12),
          decoration: BoxDecoration(
            border: Border.all(color: LatchColors.border, width: 1.5),
            borderRadius: BorderRadius.circular(12),
          ),
          child: Text(bulkPrivacyDisclosure, style: t.bodySmall),
        ),
        if (needsConfirm)
          CheckboxListTile(
            contentPadding: EdgeInsets.zero,
            controlAffinity: ListTileControlAffinity.leading,
            value: confirmedLarge,
            onChanged: (v) => onConfirm(v ?? false),
            title: Text('I understand this will unlock $n files.'),
          ),
        if (n == 0)
          Padding(
            padding: const EdgeInsets.only(top: 12),
            child: Text(
              'There are no .latch files to unlock here.',
              style: t.bodyMedium,
            ),
          ),
      ],
    );
  }
}

/// Names what the spinner is waiting for: the picker hands back a folder
/// grant first, then every file in it is listed and sniffed.
class _ScanSpinner extends StatelessWidget {
  const _ScanSpinner();

  @override
  Widget build(BuildContext context) {
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        const CircularProgressIndicator(
          semanticsLabel: 'Reading the folder',
          color: LatchColors.ink,
        ),
        const SizedBox(height: 16),
        Text(
          'Looking through the folder…',
          style: Theme.of(context).textTheme.bodyMedium,
        ),
      ],
    );
  }
}

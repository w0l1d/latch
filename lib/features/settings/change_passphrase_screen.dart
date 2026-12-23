import 'dart:async';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:go_router/go_router.dart';
import 'package:path/path.dart' as p;
import '../../core/app_crypto.dart';
import '../../core/saf_bridge.dart';
import '../../shared/theme/app_theme.dart';
import '../../shared/widgets/latch_alert.dart';
import '../../shared/widgets/latch_button.dart';
import '../../shared/widgets/latch_scroll_body.dart';
import '../../shared/error_messages.dart';

/// Change the passphrase of existing .latch files by re-wrapping the DEK —
/// the file body is never re-encrypted, so this is fast even for huge files.
class ChangePassphraseScreen extends StatefulWidget {
  const ChangePassphraseScreen({super.key});

  @override
  State<ChangePassphraseScreen> createState() => _ChangePassphraseScreenState();
}

class _ChangePassphraseScreenState extends State<ChangePassphraseScreen> {
  final _oldController = TextEditingController();
  final _newController = TextEditingController();
  List<String> _files = [];
  bool _busy = false;
  StreamSubscription<double>? _sub;

  @override
  void dispose() {
    _sub?.cancel();
    _oldController.dispose();
    _newController.dispose();
    super.dispose();
  }

  bool get _ready =>
      _files.isNotEmpty &&
      _oldController.text.isNotEmpty &&
      _newController.text.isNotEmpty &&
      !_busy;

  Future<void> _pickFiles() async {
    List<String> paths;
    try {
      final result = await FilePicker.platform.pickFiles(allowMultiple: true);
      if (result == null) return;
      // Keep each real document's content:// URI — the batch rewraps the
      // picker's cache copy, and the result must be written back to the
      // user's actual file.
      for (final f in result.files) {
        if (f.path != null) SafBridge.rememberUri(f.path!, f.identifier);
      }
      paths = result.paths.whereType<String>().toList();
    } catch (_) {
      // The raw platform exception is noise to the user — name what failed
      // and the one route into the app that doesn't need the picker.
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text(
              'Couldn\'t open the file picker on this device. '
              'You can share files into Latch from your Files app instead.',
            ),
          ),
        );
      }
      return;
    }
    if (!mounted) return;
    final latch = paths.where((path) => path.endsWith('.latch')).toList();
    final skipped = paths.length - latch.length;
    setState(() => _files = latch);
    if (skipped > 0) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            '$skipped file${skipped == 1 ? '' : 's'} skipped — only .latch files can be changed here.',
          ),
        ),
      );
    }
  }

  void _run() {
    if (_busy) return; // a double-tap must not submit the same batch twice
    setState(() => _busy = true);
    final results = <BatchResult>[];
    _sub =
        AppCrypto.changePassphraseFiles(
          _files,
          _oldController.text,
          _newController.text,
          onFileResult: (path, ok, error, outPath) {
            results.add(
              BatchResult(
                path: path,
                ok: ok,
                errorMessage: error,
                outPath: outPath,
              ),
            );
          },
        ).listen(
          (_) {},
          onDone: () async {
            await _writeBackOriginals(results);
            if (!mounted) return;
            setState(() => _busy = false);
            _showResults(results);
          },
          onError: (Object e) {
            if (!mounted) return;
            setState(() => _busy = false);
            _showFatal(e.toString());
          },
        );
  }

  /// On Android the batch modified cache copies — push each successful
  /// rewrap back to the real document it was picked from, and downgrade the
  /// result to a failure when that write-back fails.
  Future<void> _writeBackOriginals(List<BatchResult> results) async {
    for (var i = 0; i < results.length; i++) {
      final r = results[i];
      if (!r.ok || !SafBridge.canWriteBack(r.path)) continue;
      try {
        await SafBridge.writeBack(r.path);
      } catch (_) {
        results[i] = BatchResult(
          path: r.path,
          ok: false,
          errorMessage:
              'The change could not be written back to the original file.',
        );
      }
    }
  }

  void _showResults(List<BatchResult> results) {
    final ok = results.where((r) => r.ok).length;
    final bad = results.where((r) => !r.ok).toList();
    if (bad.isEmpty) {
      showLatchAlert(
        context,
        tone: LatchAlertTone.caution,
        icon: Icons.check_circle_outline,
        title: 'Passphrase changed',
        message:
            '$ok file${ok == 1 ? '' : 's'} now open${ok == 1 ? 's' : ''} with the new passphrase.',
        buttonLabel: 'Done',
        onPressed: () {
          if (Navigator.of(context).canPop()) {
            Navigator.pop(context);
          }
          context.pop();
        },
      );
      return;
    }
    final first = bad.first.errorMessage ?? '';
    final wrongPass = first.contains('WrongPassphraseError');
    final listed = bad.take(3).map((r) => p.basename(r.path)).join(', ');
    showLatchAlert(
      context,
      tone: LatchAlertTone.danger,
      icon: wrongPass ? Icons.lock_outline : Icons.error_outline,
      title: wrongPass ? 'Wrong current passphrase' : 'Some files failed',
      message: wrongPass
          ? "The current passphrase didn't open: $listed. Those files were left unchanged."
          : 'Failed: $listed. ${ok > 0 ? '$ok other file${ok == 1 ? ' was' : 's were'} changed.' : 'No files were changed.'}',
      buttonLabel: 'OK',
      onPressed: () => Navigator.pop(context),
    );
  }

  void _showFatal(String message) {
    showLatchAlert(
      context,
      tone: LatchAlertTone.danger,
      icon: Icons.error_outline,
      title: 'Change failed',
      message: userMessageForError(message),
      buttonLabel: 'OK',
      onPressed: () => Navigator.pop(context),
    );
  }

  @override
  Widget build(BuildContext context) {
    return PopScope(
      // Leaving mid-rewrap would hide which files were already changed —
      // block back navigation until the batch reports.
      canPop: !_busy,
      child: Scaffold(
        appBar: AppBar(
          leading: BackButton(
            onPressed: () {
              if (!_busy) context.pop();
            },
          ),
          title: const Text('Change passphrase'),
        ),
        body: SafeArea(
          child: LatchScrollBody(
            padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 16),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Semantics(
                  button: true,
                  label: 'Choose .latch files',
                  child: GestureDetector(
                    onTap: _busy ? null : _pickFiles,
                    child: Container(
                      padding: const EdgeInsets.all(12),
                      decoration: BoxDecoration(
                        border: Border.all(
                          color: LatchColors.border,
                          width: 1.5,
                        ),
                        borderRadius: BorderRadius.circular(12),
                      ),
                      child: Row(
                        children: [
                          const Icon(
                            Icons.insert_drive_file_outlined,
                            color: LatchColors.ink,
                          ),
                          const SizedBox(width: 10),
                          Expanded(
                            child: Text(
                              _files.isEmpty
                                  ? 'Choose .latch files'
                                  : _files.length == 1
                                  ? p.basename(_files.first)
                                  : '${_files.length} files selected',
                              style: Theme.of(context).textTheme.bodyMedium
                                  ?.copyWith(color: LatchColors.ink),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
                const SizedBox(height: 20),
                TextField(
                  controller: _oldController,
                  obscureText: true,
                  enabled: !_busy,
                  onChanged: (_) => setState(() {}),
                  decoration: const InputDecoration(
                    hintText: 'Current passphrase',
                  ),
                  // Theme-derived so the system text-scaling setting applies.
                  style: Theme.of(
                    context,
                  ).textTheme.titleMedium?.copyWith(letterSpacing: 1.5),
                ),
                const SizedBox(height: 12),
                TextField(
                  controller: _newController,
                  obscureText: true,
                  enabled: !_busy,
                  onChanged: (_) => setState(() {}),
                  decoration: const InputDecoration(hintText: 'New passphrase'),
                  // Theme-derived so the system text-scaling setting applies.
                  style: Theme.of(
                    context,
                  ).textTheme.titleMedium?.copyWith(letterSpacing: 1.5),
                ),
                const SizedBox(height: 12),
                Text(
                  'Only the lock changes — file contents are not rewritten, so this is instant even for large files. Files stay where they are.',
                  style: Theme.of(context).textTheme.bodySmall,
                ),
                const Spacer(),
                if (_busy)
                  const Center(
                    child: Padding(
                      padding: EdgeInsets.only(bottom: 16),
                      child: CircularProgressIndicator(
                        strokeWidth: 3,
                        color: LatchColors.ink,
                      ),
                    ),
                  ),
                LatchPrimaryButton(
                  label: 'Change passphrase',
                  onPressed: _ready ? _run : null,
                ),
                const SizedBox(height: 8),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

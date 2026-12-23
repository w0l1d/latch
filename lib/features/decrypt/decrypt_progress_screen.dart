import 'dart:async';
import 'dart:typed_data';
import 'package:flutter/material.dart';
import 'package:go_router/go_router.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
import '../../shared/theme/app_theme.dart';
import '../../shared/widgets/latch_button.dart';
import '../../shared/widgets/latch_scroll_body.dart';
import '../../shared/widgets/latch_alert.dart';
import '../../shared/error_messages.dart';
import '../../core/app_crypto.dart';
import '../../core/background_job.dart';
import '../../core/output_plan.dart';
import '../../core/save_folder_prompt.dart';

class DecryptProgressScreen extends StatefulWidget {
  final List<String> files;
  final String passphrase;

  const DecryptProgressScreen({
    super.key,
    required this.files,
    required this.passphrase,
  });

  @override
  State<DecryptProgressScreen> createState() => _DecryptProgressScreenState();
}

class _DecryptProgressScreenState extends State<DecryptProgressScreen> {
  double _progress = 0;
  StreamSubscription<double>? _sub;
  bool _cancelled = false;
  final _results = <BatchResult>[];
  int _doneCount = 0;
  bool _reported = false;
  bool _jobStarted = false;
  bool _jobStopped = false;
  OutputPlan? _plan;

  @override
  void initState() {
    super.initState();
    _start();
  }

  void _startJob() {
    _jobStarted = true;
    BackgroundJob.start(
      title: 'Unlocking files',
      text: '0 of ${widget.files.length}',
    );
  }

  void _updateJob(String text, {int? percent}) {
    if (!_jobStarted || _jobStopped) return;
    BackgroundJob.update(
      title: 'Unlocking files',
      text: text,
      percent: percent,
    );
  }

  void _stopJob({String? finishedTitle, String? finishedText}) {
    if (_jobStopped) return;
    _jobStopped = true;
    if (!_jobStarted) return;
    BackgroundJob.stop(
      finishedTitle: finishedTitle,
      finishedText: finishedText,
    );
  }

  void _start() {
    // An empty batch would complete instantly with no events, leaving the
    // spinner running forever — fail fast and visibly instead.
    if (widget.files.isEmpty) {
      _reported = true;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) {
          _showError('Nothing to unlock', 'No files were selected.');
        }
      });
      return;
    }
    _loadAndRun();
  }

  Future<void> _loadAndRun() async {
    Uint8List? deviceKey;
    Uint8List? recipientPk;
    Uint8List? recipientSk;
    String? outputDir;
    try {
      final prefs = await SharedPreferences.getInstance();
      if (prefs.getBool('device_bound_recovery') ?? false) {
        deviceKey = await AppCrypto.deviceKeyService?.getOrCreateKey();
      }
      // Files shared TO this install: if a sharing keypair exists, pass it so
      // recipient wraps are tried when the passphrase wrap fails.
      final recipientSvc = AppCrypto.recipientKeys;
      if (recipientSvc != null && await recipientSvc.hasKeyPair()) {
        final kp = await recipientSvc.getOrCreateKeyPair();
        recipientPk = kp.publicKey;
        recipientSk = kp.secretKey;
      }
      // Unlocked files should land where the .latch files live. On Android
      // that means staging in cache then creating the output in the source
      // folder's granted tree (prompting for the grant per distinct folder);
      // Downloads is the fallback when the user declines. Off-Android the
      // worker writes directly beside each original / to the platform default.
      _plan = await OutputPlanner.plan(
        widget.files,
        requestGrant: (folder, sourcePath) async {
          if (!mounted || _cancelled) {
            return const SaveFolderDecision.cancelled();
          }
          return promptSaveFolder(context, folder, sourcePath: sourcePath);
        },
      );
      outputDir = _plan!.outputDir;
    } catch (e) {
      // A pre-batch platform failure (secure storage, prefs) must surface —
      // falling out of this method silently would leave the spinner forever.
      if (!mounted || _cancelled) return;
      _reported = true;
      _showError('Decryption failed', userMessageForError('$e'));
      return;
    }
    // The user backed out of the save-folder prompt without naming a
    // destination. Nothing has been decrypted — planning runs before the worker
    // — so there is no partial plaintext to sweep; go back the way the Cancel
    // button does.
    if (_plan!.cancelled) {
      _cancelled = true;
      if (mounted) context.pop();
      return;
    }
    if (!mounted) return;
    _startJob();
    _sub =
        AppCrypto.decryptFiles(
          widget.files,
          widget.passphrase,
          outputDir: outputDir,
          deviceKey: deviceKey,
          recipientPublicKey: recipientPk,
          recipientSecretKey: recipientSk,
          onFileResult: (path, ok, error, outPath) {
            _results.add(
              BatchResult(
                path: path,
                ok: ok,
                errorMessage: error,
                outPath: outPath,
              ),
            );
            _doneCount++;
          },
        ).listen(
          (prog) {
            if (!mounted || _cancelled) return;
            setState(() => _progress = prog);
            _updateJob(
              '${_doneCount.clamp(0, widget.files.length)} of ${widget.files.length}',
              percent: (prog * 100).round(),
            );
            if (_doneCount >= widget.files.length && !_reported) {
              _reported = true;
              _onDone();
            }
          },
          onError: (Object e) {
            if (!mounted || _cancelled) return;
            // Fatal error (isolate crash, init failure) — not per-file.
            _showError('Decryption failed', userMessageForError(e));
          },
          onDone: () {
            if (!mounted || _cancelled || _reported) return;
            _reported = true;
            if (_doneCount >= widget.files.length) {
              // Normal completion where the terminal progress event was missed
              // (defensive — the worker normally reports 1.0 after the last file).
              _onDone();
            } else {
              // The worker stream ended without reporting every file. Without
              // this the spinner runs forever with Cancel as the only way out.
              _showError(
                'Decryption stopped unexpectedly',
                'Only $_doneCount of ${widget.files.length} files were processed.',
              );
            }
          },
        );
  }

  Future<void> _onDone() async {
    final ok = _results.where((r) => r.ok).length;
    final bad = _results.where((r) => !r.ok).length;
    if (ok > 0) {
      final List<RelocatedOutput> outputs;
      try {
        // Android: move each staged plaintext into its granted source folder
        // (or Downloads). Off-Android returns the paths the worker wrote.
        outputs = await relocateStagedOutputs(
          _results,
          _plan ?? const OutputPlan(),
          displayNameFor: _plainName,
        );
      } catch (e) {
        if (!mounted) return;
        _showError('Decryption failed', userMessageForError('$e'));
        return;
      }
      _stopJob(
        finishedTitle: 'Unlocking finished',
        finishedText: bad == 0
            ? '$ok file${ok == 1 ? '' : 's'} unlocked'
            : '$ok unlocked · $bad failed',
      );
      if (!mounted) return;
      if (bad > 0) {
        _showPartialSuccess(ok, bad, outputs);
        return;
      }
      context.pushReplacement('/decrypt/success', extra: outputs);
    } else {
      // All failed — pick the first error and show the right dialog.
      _stopJob(
        finishedTitle: 'Unlocking failed',
        finishedText: 'Open Latch to see what happened.',
      );
      final first = _results.firstWhere((r) => !r.ok);
      final msg = first.errorMessage ?? '';
      if (msg.contains('WrongPassphraseError')) {
        _showError(
          'Wrong passphrase',
          "That passphrase didn't open these files. Give it another try.",
        );
      } else if (msg.contains('NotALatchFileError')) {
        _showError(
          'Not a Latch file',
          "This doesn't look like a file Latch created. Choose a file ending in .latch.",
        );
      } else if (msg.contains('CorruptedFileError')) {
        _showTampered();
      } else if (msg.contains('VersionTooNewError')) {
        _showError(
          'File too new',
          'A file was made with a newer version of Latch. Please update the app.',
        );
      } else if (msg.contains('StorageFullError')) {
        _showError(
          'Not enough space',
          'There is not enough free storage to write the decrypted file.',
        );
      } else {
        _showError('Decryption failed', userMessageForError(msg));
      }
    }
  }

  /// Destination file name for a decrypted source: the picked `.latch` name
  /// minus its suffix (matches the worker's `withoutSuffix`).
  static String _plainName(String source) {
    final base = p.basename(source);
    return base.endsWith('.latch')
        ? base.substring(0, base.length - '.latch'.length)
        : base;
  }

  /// Wraps an alert button callback so it dismisses the alert and *then*
  /// navigates — at most once. Two unguarded pops in a row are a trap: a rapid
  /// double-tap (or an alert already gone) makes the first pop remove this
  /// screen's route and the second travel one level too far past the intended
  /// destination. So: run once, only pop while the alert really is above us,
  /// and re-check the context before handing over to [next].
  VoidCallback _dismissAlertThen(VoidCallback next) {
    var ran = false;
    return () {
      if (ran) return;
      ran = true;
      final nav = Navigator.of(context);
      if (ModalRoute.of(context)?.isCurrent == false && nav.canPop()) {
        nav.pop();
      }
      if (!context.mounted) return;
      next();
    };
  }

  void _showPartialSuccess(int ok, int bad, List<RelocatedOutput> outputs) {
    final listed = _results
        .where((r) => !r.ok)
        .take(3)
        .map((r) {
          final msg = userMessageForError(r.errorMessage ?? '');
          return '${p.basename(r.path)}: $msg';
        })
        .join('\n');
    final more = bad > 3 ? '\n… and ${bad - 3} more' : '';
    showLatchAlert(
      context,
      tone: LatchAlertTone.caution,
      icon: Icons.check_circle_outline,
      title: '$ok file${ok > 1 ? "s" : ""} opened, $bad failed',
      message: '$listed$more',
      buttonLabel: 'Continue',
      onPressed: _dismissAlertThen(() {
        context.pushReplacement('/decrypt/success', extra: outputs);
      }),
    );
  }

  void _showError(String title, String message) {
    _stopJob(
      finishedTitle: 'Unlocking failed',
      finishedText: 'Open Latch to see what happened.',
    );
    showLatchAlert(
      context,
      tone: LatchAlertTone.danger,
      icon: Icons.lock_outline,
      title: title,
      message: message,
      buttonLabel: 'Try again',
      onPressed: _dismissAlertThen(() {
        context.pop();
      }),
    );
  }

  void _showTampered() {
    showLatchAlert(
      context,
      tone: LatchAlertTone.danger,
      icon: Icons.warning_amber_rounded,
      title: "This file can't be trusted.",
      message:
          'The file has been modified or is incomplete. It may have been tampered with or corrupted in transit. Do not rely on its contents.',
      buttonLabel: 'Back to home',
      onPressed: _dismissAlertThen(() {
        context.go('/home');
      }),
    );
  }

  @override
  void dispose() {
    _sub?.cancel();
    _stopJob(
      finishedTitle: 'Unlocking cancelled',
      finishedText: 'Tap to open Latch.',
    );
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final fileCount = widget.files.length;
    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) {
          _cancelled = true;
          _sub?.cancel();
          _stopJob(
            finishedTitle: 'Unlocking cancelled',
            finishedText: 'Tap to open Latch.',
          );
          context.pop();
        }
      },
      child: Scaffold(
        body: SafeArea(
          child: LatchScrollBody(
            padding: const EdgeInsets.symmetric(horizontal: 28, vertical: 32),
            child: Column(
              children: [
                const Spacer(),
                SizedBox(
                  width: 64,
                  height: 64,
                  child: CircularProgressIndicator(
                    value: _progress < 1.0 ? _progress : null,
                    strokeWidth: 4,
                    backgroundColor: LatchColors.border,
                    color: LatchColors.ink,
                  ),
                ),
                const SizedBox(height: 28),
                Text(
                  fileCount > 1 ? 'Opening $fileCount files…' : 'Opening file…',
                  style: Theme.of(context).textTheme.displayMedium,
                  textAlign: TextAlign.center,
                ),
                const SizedBox(height: 20),
                ClipRRect(
                  borderRadius: BorderRadius.circular(6),
                  child: LinearProgressIndicator(
                    value: _progress,
                    backgroundColor: LatchColors.border,
                    color: LatchColors.ink,
                    minHeight: 10,
                  ),
                ),
                const SizedBox(height: 12),
                Text(
                  fileCount > 1
                      ? '${(_doneCount + 1).clamp(1, fileCount)} of $fileCount'
                      : 'Checking the file is intact, then restoring.',
                  style: Theme.of(context).textTheme.bodySmall,
                  textAlign: TextAlign.center,
                ),
                const Spacer(),
                LatchSecondaryButton(
                  label: 'Cancel',
                  onPressed: () {
                    _cancelled = true;
                    _sub?.cancel();
                    _stopJob(
                      finishedTitle: 'Unlocking cancelled',
                      finishedText: 'Tap to open Latch.',
                    );
                    context.pop();
                  },
                ),
                const SizedBox(height: 16),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

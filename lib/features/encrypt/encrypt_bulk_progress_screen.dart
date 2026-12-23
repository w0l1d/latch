import 'dart:async';
import 'dart:typed_data';
import 'package:flutter/material.dart';
import 'package:go_router/go_router.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
import '../../core/app_crypto.dart';
import '../../core/background_job.dart';
import '../../core/bulk_plan.dart';
import '../../core/bulk_settings.dart';
import '../../core/output_plan.dart';
import '../../core/saf_source.dart';
import '../../core/save_folder_prompt.dart';
import '../../core/verified_delete.dart';
import '../../shared/error_messages.dart';
import '../../shared/theme/app_theme.dart';
import '../../shared/widgets/latch_alert.dart';
import '../../shared/widgets/latch_button.dart';
import '../../shared/widgets/latch_scroll_body.dart';

/// What the result screen needs to tell the truth about a folder run.
class BulkRunSummary {
  final String root;
  final int total;
  final List<BulkFileOutcome> outcomes;
  final List<RelocatedOutput> outputs;
  final bool deleteSources;
  final int skipped;

  /// Where the output was aimed; null means beside the originals.
  final BulkDestination? destination;

  const BulkRunSummary({
    required this.root,
    required this.total,
    required this.outcomes,
    required this.outputs,
    required this.deleteSources,
    required this.skipped,
    this.destination,
  });

  int get okCount => outcomes.where((o) => o.ok).length;
  int get failedCount => total - okCount;
  bool get fellBackToDownloads => outputs.any((o) => o.fellBackToDownloads);
}

class EncryptBulkProgressScreen extends StatefulWidget {
  final BulkInventory inventory;
  final String passphrase;
  final bool deleteSources;
  final String? keyIdHex;

  /// The mode the review step showed. Null reads the saved setting.
  final BulkKeyMode? keyMode;

  /// Where the review step sent the output. Null means beside the originals.
  final BulkDestination? destination;

  const EncryptBulkProgressScreen({
    super.key,
    required this.inventory,
    required this.passphrase,
    required this.deleteSources,
    this.keyIdHex,
    this.keyMode,
    this.destination,
  });

  @override
  State<EncryptBulkProgressScreen> createState() => _State();
}

class _State extends State<EncryptBulkProgressScreen> {
  double _progress = 0;
  StreamSubscription<double>? _sub;
  bool _cancelled = false;
  bool _finished = false;
  bool _preparing = false;
  bool _sourceSwept = false;
  bool _jobStopped = false;
  int _staged = 0;
  int? _saved;
  final _outcomes = <String, BulkFileOutcome>{};
  OutputPlan? _plan;

  late final BulkDestination _dest =
      widget.destination ??
      const BulkDestination(placement: BulkPlacement.besideOriginals);
  late final List<BulkItem> _items = BulkPlan.applyPlacement(
    widget.inventory.items,
    _dest.placement,
  );

  @override
  void initState() {
    super.initState();
    BackgroundJob.start(title: 'Locking files', text: 'Preparing…');
    _run();
  }

  void _updateJob(String text, {int? percent}) {
    if (_jobStopped) return;
    BackgroundJob.update(title: 'Locking files', text: text, percent: percent);
  }

  void _stopJob({String? finishedTitle, String? finishedText}) {
    if (_jobStopped) return;
    _jobStopped = true;
    BackgroundJob.stop(
      finishedTitle: finishedTitle,
      finishedText: finishedText,
    );
  }

  Future<void> _run() async {
    Uint8List? deviceKey;
    try {
      final prefs = await SharedPreferences.getInstance();
      if (prefs.getBool('device_bound_recovery') ?? false) {
        deviceKey = await AppCrypto.deviceKeyService?.getOrCreateKey();
      }
      if (widget.inventory.sourceTreeUri != null) {
        setState(() => _preparing = true);
        await SafSource.stage(
          _items,
          isCancelled: () => _cancelled || !mounted,
          onProgress: (done, _) {
            if (mounted && !_cancelled) setState(() => _staged = done);
            _updateJob(
              'Reading files… $done of ${_items.length}',
              percent: _items.isEmpty ? null : done * 100 ~/ _items.length,
            );
          },
        );
        if (!mounted || _cancelled) return;
        setState(() => _preparing = false);
      }
      _plan = await OutputPlanner.planBulk(
        root: widget.inventory.root,
        items: _items,
        allowDownloadsFallback: true,
        explicitDir: _dest.plannerDir,
        explicitTreeUri: _dest.plannerTreeUri ?? widget.inventory.sourceTreeUri,
        requestGrant: (folder, sourcePath) async {
          if (!mounted || _cancelled) {
            return const SaveFolderDecision.cancelled();
          }
          return promptSaveFolder(context, folder, sourcePath: sourcePath);
        },
      );
    } on SourceStagingError catch (e) {
      if (mounted && !_cancelled) {
        _fail(
          'Could not read ${e.relativePath} from the folder, so nothing was '
          'changed.',
        );
      }
      return;
    } catch (e) {
      if (mounted && !_cancelled) _fail(userMessageForError(e));
      return;
    }
    final plan = _plan!;
    if (plan.cancelled) {
      _cancelled = true;
      _sweepSource();
      if (mounted) context.pop();
      return;
    }
    final keyMode = widget.keyMode ?? await BulkSettings.keyMode();
    if (!mounted) return;
    _sub =
        AppCrypto.encryptFiles(
          [for (final i in _items) i.sourcePath],
          widget.passphrase,
          deleteOriginals: widget.deleteSources,
          verifyDelete: widget.deleteSources,
          keyMode: keyMode,
          outputDir: plan.outputDir,
          stagingDir: plan.stagingDir,
          outRelPaths: [for (final i in _items) i.outRelPath],
          keyIdHex: widget.keyIdHex,
          deviceKey: deviceKey,
          onFileResult: (path, ok, error, outPath) {
            _outcomes[path] = BulkFileOutcome(
              path: path,
              ok: ok,
              errorMessage: error,
              outPath: outPath,
            );
          },
          onFileVerified: (path, verified, removed) {
            final o = _outcomes[path];
            if (o == null) return;
            _outcomes[path] = BulkFileOutcome(
              path: o.path,
              ok: o.ok,
              errorMessage: o.errorMessage,
              outPath: o.outPath,
              verified: verified,
              sourceRemoved: removed,
            );
          },
        ).listen(
          (prog) {
            if (!mounted || _cancelled) return;
            setState(() => _progress = prog);
            _updateJob(
              '${_outcomes.length} of ${_items.length}',
              percent: (prog * 100).round(),
            );
            if (_outcomes.length >= _items.length) _finish();
          },
          onError: (Object e) {
            if (mounted && !_cancelled) _fail(userMessageForError(e));
          },
          onDone: () {
            if (!mounted || _cancelled) return;
            if (_outcomes.length >= _items.length) {
              _finish();
            } else {
              _fail(
                'Locking stopped unexpectedly. '
                '${_outcomes.length} of ${_items.length} files were processed.',
              );
            }
          },
        );
  }

  Future<void> _finish() async {
    if (_finished) return;
    _finished = true;
    _updateJob('Saving files…', percent: 100);
    final results = [
      for (final o in _outcomes.values)
        BatchResult(
          path: o.path,
          ok: o.ok,
          errorMessage: o.errorMessage,
          outPath: o.outPath,
        ),
    ];
    final nameOf = {
      for (final i in _items) i.sourcePath: p.posix.basename(i.outRelPath),
    };
    List<RelocatedOutput> outputs;
    try {
      outputs = await relocateStagedOutputs(
        results,
        _plan ?? const OutputPlan(),
        displayNameFor: (s) => nameOf[s] ?? '${p.basename(s)}.latch',
        onProgress: (done, total) {
          if (mounted) setState(() => _saved = done);
          _updateJob('Saving files… $done of $total', percent: 100);
        },
      );
    } catch (e) {
      if (mounted) _fail(userMessageForError(e));
      return;
    }
    final byPath = {for (final i in _items) i.sourcePath: i};
    if (widget.deleteSources) {
      final removed = await removeVerifiedSources(
        verifiedPaths: [
          for (final o in _outcomes.values)
            if (o.ok && o.verified && !o.sourceRemoved) o.path,
        ],
        relocated: outputs,
        deleteOne: widget.inventory.sourceTreeUri == null
            ? null
            : (path) => SafSource.deleteSource(byPath[path]!),
      );
      for (final path in removed) {
        final o = _outcomes[path]!;
        _outcomes[path] = BulkFileOutcome(
          path: o.path,
          ok: o.ok,
          errorMessage: o.errorMessage,
          outPath: o.outPath,
          verified: true,
          sourceRemoved: true,
        );
      }
    }
    _sweepSource();
    final okCount = _outcomes.values.where((o) => o.ok).length;
    final failedCount = _items.length - okCount;
    _stopJob(
      finishedTitle: failedCount == 0
          ? 'Locking finished'
          : 'Locking finished with errors',
      finishedText: failedCount == 0
          ? '$okCount file${okCount == 1 ? '' : 's'} locked'
          : '$okCount locked · $failedCount failed',
    );
    if (!mounted) return;
    context.pushReplacement(
      '/encrypt/bulk-result',
      extra: BulkRunSummary(
        root: widget.inventory.root,
        total: _items.length,
        outcomes: _outcomes.values.toList(),
        outputs: outputs,
        deleteSources: widget.deleteSources,
        skipped: widget.inventory.skipped.length,
        destination: _dest,
      ),
    );
  }

  void _fail(String message) {
    _sub?.cancel();
    _sweepSource();
    _stopJob(
      finishedTitle: 'Locking failed',
      finishedText: 'Open Latch to see what happened.',
    );
    showLatchAlert(
      context,
      tone: LatchAlertTone.danger,
      icon: Icons.error_outline,
      title: 'Locking failed',
      message: message,
      buttonLabel: 'Go back',
      onPressed: () {
        Navigator.of(context).pop();
        if (mounted) context.pop();
      },
    );
  }

  /// Staged copies of the user's files are removed on every way out; for a
  /// lock run they are plaintext.
  void _sweepSource() {
    if (_sourceSwept || widget.inventory.sourceTreeUri == null) return;
    _sourceSwept = true;
    SafSource.sweep(widget.inventory.root);
  }

  @override
  void dispose() {
    _sub?.cancel();
    _sweepSource();
    _stopJob(
      finishedTitle: 'Locking cancelled',
      finishedText: 'Tap to open Latch.',
    );
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final total = _items.length;
    final done = _outcomes.length;
    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) {
          _cancelled = true;
          _sub?.cancel();
          _sweepSource();
          _stopJob(
            finishedTitle: 'Locking cancelled',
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
                Text(
                  _preparing ? 'Reading your files…' : 'Locking $total files…',
                  style: Theme.of(context).textTheme.displayMedium,
                  textAlign: TextAlign.center,
                ),
                const SizedBox(height: 20),
                LinearProgressIndicator(
                  semanticsLabel: 'Locking files',
                  semanticsValue: '${(_progress * 100).round()}%',
                  value: _progress,
                  backgroundColor: LatchColors.border,
                  color: LatchColors.ink,
                  minHeight: 10,
                ),
                const SizedBox(height: 12),
                Text(
                  _preparing
                      ? '$_staged of $total'
                      : _saved != null
                      ? 'Saving files… $_saved of $total'
                      : '$done of $total',
                  style: Theme.of(context).textTheme.bodySmall,
                ),
                const Spacer(),
                LatchSecondaryButton(
                  label: 'Cancel',
                  onPressed: () {
                    _cancelled = true;
                    _sub?.cancel();
                    _sweepSource();
                    _stopJob(
                      finishedTitle: 'Locking cancelled',
                      finishedText: 'Tap to open Latch.',
                    );
                    context.pop();
                  },
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

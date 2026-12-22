import 'dart:io';
import 'package:flutter/foundation.dart';
import 'package:myenc_adapters/myenc_adapters.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'app_crypto.dart';
import 'bulk_plan.dart';
import 'default_output.dart';
import 'saf_bridge.dart';
import 'staging_sweep.dart';
import 'unresolved_destination.dart';

/// What the user answered when asked where a batch's output should go.
///
/// Three states, not two. "No tree URI" used to mean both "the user declined"
/// and "there is no grant to be had", and the planner could not tell them
/// apart — so declining to choose silently routed every output to Downloads.
/// [useDownloads] is a destination the user picked; [cancelled] is the absence
/// of a decision, and the batch stops rather than guessing on their behalf.
enum SaveFolderOutcome { granted, useDownloads, cancelled }

/// The answer to one save-folder prompt: an outcome, plus the granted tree URI
/// when (and only when) the outcome is [SaveFolderOutcome.granted].
@immutable
class SaveFolderDecision {
  final SaveFolderOutcome outcome;

  /// The granted SAF tree URI; non-null exactly when [outcome] is
  /// [SaveFolderOutcome.granted].
  final String? treeUri;

  const SaveFolderDecision._(this.outcome, this.treeUri);

  /// The user allowed access to a folder; [treeUri] is the grant.
  const SaveFolderDecision.granted(String treeUri)
    : this._(SaveFolderOutcome.granted, treeUri);

  /// The user explicitly chose Downloads over naming a folder.
  const SaveFolderDecision.useDownloads()
    : this._(SaveFolderOutcome.useDownloads, null);

  /// The user backed out without choosing a destination — stop the batch.
  const SaveFolderDecision.cancelled()
    : this._(SaveFolderOutcome.cancelled, null);

  bool get isCancelled => outcome == SaveFolderOutcome.cancelled;
}

/// Where one source file's output should ultimately land (Android only).
class OutputTarget {
  /// Granted folder (tree URI) to create the output in; null means there is no
  /// grant, so the output falls back to Downloads.
  final String? treeUri;

  /// Path from [treeUri]'s folder down to the destination folder, for grants
  /// that cover an ancestor of the source folder rather than the folder itself.
  /// Empty means create directly in the granted folder.
  final String subPath;

  const OutputTarget({this.treeUri, this.subPath = ''});
}

/// A resolved output strategy for a batch.
///
/// On Android the crypto worker can only write to app-private storage under
/// scoped storage, so it stages output in [stagingDir] and the main isolate
/// relocates each file into its [byPath] target afterwards. Off-Android the
/// worker writes the final file directly and [stagingDir] is null.
class OutputPlan {
  /// App-cache dir the worker stages Android output into; null off-Android.
  final String? stagingDir;

  /// Value passed to the worker's `outputDir`. On Android this is [stagingDir];
  /// off-Android it's the real destination (or null = beside each original).
  final String? outputDir;

  /// Per-source-path relocation target (Android only; empty off-Android).
  final Map<String, OutputTarget> byPath;

  /// The user backed out of a save-folder prompt without naming a destination.
  /// The caller must abandon the batch — no crypto has run at this point, so
  /// there is nothing written to undo.
  final bool cancelled;

  const OutputPlan({
    this.stagingDir,
    this.outputDir,
    this.byPath = const {},
    this.cancelled = false,
  });

  const OutputPlan.cancelled()
    : stagingDir = null,
      outputDir = null,
      byPath = const {},
      cancelled = true;

  bool get isStaged => stagingDir != null;
}

/// The final resting place of one output file after relocation.
class RelocatedOutput {
  /// Human-readable destination path the file actually landed at.
  final String path;

  /// True when the file couldn't be placed in the source folder and was saved
  /// to Downloads instead — surfaced to the user as an explicit notice.
  final bool fellBackToDownloads;

  /// The granted SAF tree the file was created in (Android), if any. Lets the
  /// UI open exactly that folder in the system file browser. Null for Downloads
  /// fallback and non-Android outputs, where [path] is used instead.
  final String? treeUri;

  /// The file could not be placed and Downloads was not allowed (decrypt):
  /// the staged copy was deleted and [path] is the intended name, not a file.
  final bool failed;

  /// The input this output came from.
  final String? sourcePath;

  /// The output is still the staged copy in the app cache (no destination
  /// could be found). Its input must not be removed on the strength of it.
  final bool keptInCache;

  const RelocatedOutput(
    this.path, {
    this.fellBackToDownloads = false,
    this.treeUri,
    this.failed = false,
    this.sourcePath,
    this.keptInCache = false,
  });
}

class OutputPlanner {
  /// Builds an [OutputPlan] for [files].
  ///
  /// - [explicitDir]: a real destination folder the user picked (desktop) or
  ///   the iOS default; ignored on Android.
  /// - [explicitTreeUri]: a single folder grant chosen for ALL files (the
  ///   encrypt "choose a folder" button on Android). When set, every file
  ///   targets it and no per-folder prompting happens.
  /// - [requestGrant]: invoked once per distinct source folder that has no
  ///   cached grant, and once for the whole batch with a null folder when the
  ///   source folder can't be resolved at all. Returns a [SaveFolderDecision]:
  ///   a grant, an explicit "use Downloads", or a cancellation — which aborts
  ///   the whole plan (see [OutputPlan.cancelled]). The second argument is one
  ///   source file that lives in that folder, so the prompt can seed the picker
  ///   with the document itself when the folder is unknown.
  ///
  /// Cancelling stops at the first declined prompt: a batch spanning several
  /// unfamiliar folders does not march the user through the rest of them, and
  /// "cancel" means the batch, not just that one folder. Nothing has been
  /// encrypted or written when this returns — planning runs before the worker.
  static Future<OutputPlan> plan(
    List<String> files, {
    String? explicitDir,
    String? explicitTreeUri,
    Future<SaveFolderDecision> Function(String? folder, String? sourcePath)?
    requestGrant,
    @visibleForTesting bool? platformIsAndroid,
  }) async {
    final android = platformIsAndroid ?? Platform.isAndroid;
    if (!android) {
      final dir = explicitDir ?? await DefaultOutput.directoryFor(files);
      return OutputPlan(outputDir: dir);
    }

    final staging = p.join(
      (await getTemporaryDirectory()).path,
      stagedOutputDirName,
    );
    await _resetDir(staging);

    final byPath = <String, OutputTarget>{};

    if (explicitTreeUri != null) {
      for (final f in files) {
        byPath[f] = OutputTarget(treeUri: explicitTreeUri);
      }
      return OutputPlan(
        stagingDir: staging,
        outputDir: staging,
        byPath: byPath,
      );
    }

    // "Same folder as each original": resolve one grant per distinct folder.
    final grantByFolder = <String, OutputTarget>{};
    // Sources whose provider exposes no filesystem folder (cloud, or a document
    // id Android won't map to a path — the picker's Downloads/Images/Videos
    // shortcuts) still get a say in where output lands: ask once for the whole
    // batch rather than silently using Downloads. The answer is remembered
    // across batches so this isn't asked every time, but only as a preference —
    // Android is re-asked whether the grant still holds before it is used.
    var resolvedUnknown = false;
    String? unknownGrant;
    for (final f in files) {
      final folder = await SafBridge.realDirectoryFor(f);
      if (folder == null) {
        if (!resolvedUnknown) {
          resolvedUnknown = true;
          unknownGrant = await UnresolvedDestination.live();
          if (unknownGrant == null && requestGrant != null) {
            // Pass the source file: its folder is unknown, but its document URI
            // still lets the system open the picker in the right place.
            final decision = await requestGrant(null, f);
            if (decision.isCancelled) return const OutputPlan.cancelled();
            unknownGrant = decision.treeUri;
            // Only a real destination is worth remembering — a cancellation is
            // the absence of a preference, and storing it would answer the
            // question wrongly for every later batch.
            if (unknownGrant != null) {
              await UnresolvedDestination.remember(unknownGrant);
            }
          }
        }
        byPath[f] = OutputTarget(treeUri: unknownGrant);
        continue;
      }
      var target = grantByFolder[folder];
      if (target == null) {
        final resolved = await _grantFor(folder, f, requestGrant);
        if (resolved.cancelled) return const OutputPlan.cancelled();
        target = grantByFolder[folder] = resolved.target;
      }
      byPath[f] = target;
    }
    return OutputPlan(stagingDir: staging, outputDir: staging, byPath: byPath);
  }

  /// Plans a folder batch whose outputs mirror the source tree under [root].
  ///
  /// Android: one grant for [root] (an existing one first, including a covering
  /// ancestor; the prompt only as a last resort), then every file's target is
  /// that grant plus the file's own relative folder, so a mirrored tree is
  /// recreated inside the granted folder. Elsewhere the worker mirrors straight
  /// to [explicitDir] (or beside the sources) via each item's relative path.
  ///
  /// [allowDownloadsFallback] is true for encrypt (ciphertext is safe to leave
  /// in Downloads, and the user is told) and false for decrypt: plaintext is
  /// never dropped somewhere the user did not pick, so an unreachable
  /// destination cancels the plan instead.
  static Future<OutputPlan> planBulk({
    required String root,
    required List<BulkItem> items,
    required bool allowDownloadsFallback,
    String? explicitDir,
    String? explicitTreeUri,
    Future<SaveFolderDecision> Function(String? folder, String? sourcePath)?
    requestGrant,
    @visibleForTesting bool? platformIsAndroid,
  }) async {
    final android = platformIsAndroid ?? Platform.isAndroid;
    if (!android) return OutputPlan(outputDir: explicitDir);

    final staging = p.join(
      (await getTemporaryDirectory()).path,
      stagedOutputDirName,
    );
    await _resetDir(staging);

    OutputTarget base;
    if (explicitTreeUri != null) {
      base = OutputTarget(treeUri: explicitTreeUri);
    } else {
      final resolved = await _grantFor(
        root,
        items.isEmpty ? root : items.first.sourcePath,
        requestGrant,
      );
      if (resolved.cancelled) return const OutputPlan.cancelled();
      base = resolved.target;
    }
    if (base.treeUri == null && !allowDownloadsFallback) {
      return const OutputPlan.cancelled();
    }

    final byPath = <String, OutputTarget>{};
    for (final item in items) {
      final dir = p.posix.dirname(item.outRelPath.replaceAll(r'\', '/'));
      final rel = dir == '.' ? '' : dir;
      byPath[item.sourcePath] = OutputTarget(
        treeUri: base.treeUri,
        subPath: [base.subPath, rel].where((s) => s.isNotEmpty).join('/'),
      );
    }
    return OutputPlan(stagingDir: staging, outputDir: staging, byPath: byPath);
  }

  /// Resolves write access to [folder], asking the user only as a last resort:
  ///
  /// 1. any grant Android still holds that covers the folder — the folder
  ///    itself, or an ancestor of it (a grant on `.../Documents` can create
  ///    inside `.../Documents/Work`), so a folder allowed once is never asked
  ///    about again, including in later sessions;
  /// 2. only then the folder prompt. After the picker returns, the grant is
  ///    re-resolved through (1) so a user who picks a parent of the requested
  ///    folder still gets the output in the source folder itself.
  ///
  /// Android's own persisted-permission table is the single record of what the
  /// app may write to. The app deliberately keeps no copy of it: a copy can
  /// outlive the grant it describes, and a stale entry here would skip the
  /// prompt and send every later batch to Downloads with no way back.
  ///
  /// A null target tree URI means no access → the caller uses Downloads.
  /// `cancelled` is a different thing entirely: the user was asked and declined
  /// to answer, so the batch stops instead of picking a folder for them. The
  /// two must stay distinguishable — conflating them is what sent declined
  /// batches to Downloads unannounced.
  static Future<({bool cancelled, OutputTarget target})> _grantFor(
    String folder,
    String sourcePath,
    Future<SaveFolderDecision> Function(String? folder, String? sourcePath)?
    requestGrant,
  ) async {
    const downloads = (cancelled: false, target: OutputTarget());

    final existing = await SafBridge.existingTreeGrantFor(folder);
    if (existing != null) {
      return (
        cancelled: false,
        target: OutputTarget(
          treeUri: existing.treeUri,
          subPath: existing.subPath,
        ),
      );
    }

    // Android forbids ACTION_OPEN_DOCUMENT_TREE grants on the top-level
    // Download directory itself (unlike its subfolders, which are grantable
    // normally). Asking would only show the picker seeded there with no way
    // to actually grant it — skip straight to the Downloads fallback, which
    // is already how DefaultOutput treats this folder (directly writable,
    // no grant needed).
    // This is the platform saying no, not the user — Downloads is the right
    // answer and no one needs to be asked.
    if (_isTopLevelDownloadDir(folder)) return downloads;

    if (requestGrant == null) return downloads;
    final decision = await requestGrant(folder, sourcePath);
    if (decision.isCancelled) {
      return (cancelled: true, target: const OutputTarget());
    }
    final picked = decision.treeUri;
    if (picked == null) return downloads; // explicitly chose Downloads

    final resolved = await SafBridge.existingTreeGrantFor(folder);
    if (resolved == null) {
      // The user picked a folder unrelated to the source, or one the provider
      // can't map to a path — honor their choice at the tree root.
      return (cancelled: false, target: OutputTarget(treeUri: picked));
    }
    return (
      cancelled: false,
      target: OutputTarget(
        treeUri: resolved.treeUri,
        subPath: resolved.subPath,
      ),
    );
  }

  /// True only for the top-level Download directory itself, not a subfolder
  /// inside it — Android's SAF tree-grant restriction applies to the exact
  /// directory, not its contents.
  static bool _isTopLevelDownloadDir(String folder) {
    final normalized = p.normalize(folder);
    return const [
      '/storage/emulated/0/Download',
      '/sdcard/Download',
    ].contains(normalized);
  }

  static Future<void> _resetDir(String dir) async {
    final d = Directory(dir);
    if (await d.exists()) await d.delete(recursive: true);
    await d.create(recursive: true);
  }
}

/// Relocates each successfully-staged output into its target folder (Android),
/// deleting the staged temp as it goes. Off-Android (`plan.isStaged == false`)
/// this is a no-op that just returns each ok result's own `outPath`.
///
/// [displayNameFor] maps a source path to the destination file name (e.g.
/// `<name>.latch` for encrypt, the de-suffixed name for decrypt).
Future<List<RelocatedOutput>> relocateStagedOutputs(
  List<BatchResult> results,
  OutputPlan plan, {
  required String Function(String sourcePath) displayNameFor,
  bool allowDownloadsFallback = true,
  @visibleForTesting Future<String?> Function()? downloadsDir,
  void Function(int done, int total)? onProgress,
}) async {
  final ok = results.where((r) => r.ok && r.outPath != null).toList();
  if (!plan.isStaged) {
    return [
      for (final r in ok) RelocatedOutput(r.outPath!, sourcePath: r.path),
    ];
  }

  final io = FileIoDart();
  final out = <RelocatedOutput>[];
  String? downloads;
  var downloadsResolved = false;

  for (final r in ok) {
    onProgress?.call(out.length + 1, ok.length);
    final staged = r.outPath!;
    final name = displayNameFor(r.path);
    final target = plan.byPath[r.path];

    // 1. Preferred: create the file in the granted source folder.
    if (target?.treeUri != null) {
      try {
        final created = await SafBridge.createInTree(
          treeUri: target!.treeUri!,
          displayName: name,
          srcPath: staged,
          subPath: target.subPath,
        );
        await _deleteQuietly(staged);
        out.add(
          RelocatedOutput(
            created.displayPath,
            // A grant on an ancestor folder would open the wrong folder, so
            // "Open folder" addresses those by path instead.
            treeUri: target.subPath.isEmpty ? target.treeUri : null,
            sourcePath: r.path,
          ),
        );
        continue;
      } catch (_) {
        // Grant revoked or write failed — fall through to Downloads.
      }
    }

    if (!allowDownloadsFallback) {
      await _deleteQuietly(staged);
      out.add(RelocatedOutput(name, failed: true, sourcePath: r.path));
      continue;
    }

    // 2. Fallback: move the staged file into public Downloads.
    if (!downloadsResolved) {
      downloads = await (downloadsDir?.call() ?? DefaultOutput.directory());
      downloadsResolved = true;
    }
    if (downloads == null) {
      // No Downloads folder (shouldn't happen on Android) — leave in cache.
      out.add(RelocatedOutput(staged, sourcePath: r.path, keptInCache: true));
      continue;
    }
    final dest = io.resolveNameCollision(p.join(downloads, name));
    await _move(staged, dest);
    out.add(
      RelocatedOutput(dest, fellBackToDownloads: true, sourcePath: r.path),
    );
  }
  await _pruneEmptyDirs(plan.stagingDir!);
  return out;
}

/// Mirrored runs leave one empty folder per source subfolder in staging; this
/// removes them. The staging root itself and any folder still holding a file
/// (e.g. an output kept in cache) are left alone.
Future<void> _pruneEmptyDirs(String root) async {
  Future<void> prune(Directory dir) async {
    try {
      await for (final e in dir.list(followLinks: false)) {
        if (e is Directory) {
          await prune(e);
          if (await e.list().isEmpty) await e.delete();
        }
      }
    } catch (_) {
      // Best-effort cleanup.
    }
  }

  final dir = Directory(root);
  if (await dir.exists()) await prune(dir);
}

Future<void> _move(String from, String to) async {
  final src = File(from);
  try {
    await src.rename(to);
  } on FileSystemException {
    // Cache and Downloads can be different mounts (EXDEV) — copy then delete.
    await src.copy(to);
    await _deleteQuietly(from);
  }
}

Future<void> _deleteQuietly(String path) async {
  try {
    await File(path).delete();
  } catch (_) {
    // Best-effort cleanup.
  }
}

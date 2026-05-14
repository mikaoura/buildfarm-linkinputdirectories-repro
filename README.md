# bazel-buildfarm: empty `output_directory` leaves get aliased to a single shared CAS inode

With `worker.linkInputDirectories: true` (the upstream default), every Bazel
`declare_directory` output materializes as a symlink to one shared inode in
BuildFarm's CAS cache (the file-system materialization of the empty-Directory
digest `e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855`).
When actions write into their own output_directories, all writes funnel into
the same physical directory across the action and across concurrent actions.

This is a minimal Bazel + docker-compose reproduction.

## Mechanism

1. **Bazel side.** For each tree-artifact output, Bazel adds an
   `EmptyInputDirectory` entry to the action's input root MerkleTree so the
   leaf exists on disk before the action runs:
   [`MerkleTreeComputer.java:292-298`](https://github.com/bazelbuild/bazel/blob/main/src/main/java/com/google/devtools/build/lib/remote/merkletree/MerkleTreeComputer.java).
   All such placeholders are at paths under `bazel-out/...`.
2. **Bazel side.** When the server advertises REAPI ≥ 2.1 (BuildFarm does),
   Bazel sends outputs in the flat `Command.output_paths` field rather than
   the older `output_files` + `output_directories` pair. The flat field
   doesn't distinguish file vs. directory outputs:
   [`RemoteExecutionService.java:487`](https://github.com/bazelbuild/bazel/blob/main/src/main/java/com/google/devtools/build/lib/remote/RemoteExecutionService.java).
3. **Worker side.** `CFCLinkExecFileSystem.createOutputDirectory` treats
   every `output_paths` entry as a file path (`files = output_paths; dirs =
   []`) — source comment: *"output paths require the action to create their
   own directory"*:
   [`CFCLinkExecFileSystem.java:230-236`](https://github.com/buildfarm/buildfarm/blob/main/src/main/java/build/buildfarm/worker/CFCLinkExecFileSystem.java).
   The `OutputDirectory` tracker therefore stops at the *parent* of each
   output path (e.g. `_aar/unzipped/resources` — gets stamped as a real dir);
   the actual tree-artifact leaf (e.g. `lib_foo`) is **not** tracked.
4. **Worker side.** `LinkExecFileVisitor.preVisitDirectory` walks the input
   root. At the un-tracked leaf, `outputDirectory == null && linkedDirectories.contains(dir)`
   is true (because Bazel placed an empty Directory placeholder there and
   the default `linkedInputDirectories` regex `^(?!external$).*$` matches
   anything outside `external/`), so it calls `linkDirectory(dir, digest,
   …)` which symlinks `lib_foo` to `<cache>/<digest>_dir`. The placeholder
   is empty ⇒ digest is the canonical empty-Directory digest ⇒ **every
   empty tree-artifact leaf across every concurrent action symlinks to the
   same physical inode** at `/tmp/worker/cache/e3b0c4..._dir`.
5. **Consequence.** The action writes into its declared output_directories;
   all writes land in the shared inode. The worker then walks each declared
   output path to compute its result Tree, sees the merged content, and
   reports the same Tree digest for every output_directory. Downstream
   consumers fetching any of those digests see the union — and the cached
   `e3b0c4...` entry is now poisoned for every subsequent action.

PR [#1244](https://github.com/buildfarm/buildfarm/pull/1244) that added
`output_paths` support (2023-01) called out the file-vs-directory ambiguity
in its description. The gap has shipped in every release since 2.2.0 and
still reproduces on `main` as of May 2026.

## Reproduction

Requirements: Docker, `docker-compose`, a Bazel client recent enough to use
REAPI ≥ 2.1 (essentially any current Bazel).

```bash
git clone <this-repo>
cd buildfarm-linkinputdirectories-repro

./run.sh up
./run.sh demo
./run.sh down
```

`./run.sh demo` runs the bug end to end: invokes Bazel, handles the
rootless-Docker DAC quirk if applicable (see below), and prints the
contaminated probe listing.

### Expected output (with the bug fixed, i.e. `linkInputDirectories: false`)

```
=== find under declared input ===
d bazel-out/.../resources/lib_foo
f bazel-out/.../resources/lib_foo/marker_resources
```

### Actual output (default `linkInputDirectories: true`)

```
=== find under declared input ===
d bazel-out/.../resources/lib_foo
f bazel-out/.../resources/lib_foo/classes.jar                     ← from jars sibling!
f bazel-out/.../resources/lib_foo/empty_asset_generated_by_bazel~ ← from assets sibling!
f bazel-out/.../resources/lib_foo/marker_resources
```

### Note on rootless Docker (Colima default, Docker Desktop with userns-remap, rootless Podman, …)

On a full-root Docker host, the producer action's writes silently succeed
into the shared CAS inode and the corruption appears in the consumer's
listing directly. On rootless Docker the container's nominal-root uid
lacks `CAP_DAC_OVERRIDE` against the mode-`555` cached directory, so the
producer action fails fast with `Permission denied` instead — *also* a
demonstration of the bug, just a different surface.

`./run.sh demo` handles this by running once (failing on rootless),
`docker exec`-chmod'ing the cache entry to `0777`, and rerunning to get
the silent-corruption listing. If you'd rather match production behavior
without the workaround, switch your Docker provider to rootful mode (for
Colima: `colima stop && colima start --rootful`).

## Mitigations

Three options, in increasing pain order:

1. **Tighten `linkedInputDirectories` to exclude `bazel-out/`** —
   `linkedInputDirectories: ['^(?!bazel-out).*$']`. Verified to fix the
   bug while preserving the linking optimization for `external/`.
2. **`sandboxSettings.alwaysUseSandbox: true`** — `linux-sandbox`
   bind-mounts inputs read-only via Linux namespaces, turning any
   accidental write through a shared input materialization into a loud
   `EROFS`. Useful as defense in depth even with (1) in place.
3. **`linkInputDirectories: false`** — blunt but simple.

## Versions tested

- BuildFarm `bazelbuild/buildfarm-{server,worker}:latest` (Docker Hub
  `latest` tag pushes from 2024-11 and 2025-09).
- BuildFarm `buildfarm/buildfarm@HEAD` (May 2026, built locally via `bazel
  run //container:public_push_buildfarm-{server,worker}`).
- Every tagged release from 2.2.0 through 2.17.0 contains the bug-introducing
  code path (`CFCLinkExecFileSystem.createOutputDirectory` lines 230-236).

## Related

- [buildfarm/buildfarm#1918](https://github.com/buildfarm/buildfarm/issues/1918)
  — same phenomenon (input directory mysteriously pre-populated) reported
  for a different rule. The maintainer's reply documents the assumption
  that *"executions do not modify input files"*. Empty tree-artifact
  placeholders are inputs by that definition; the corruption arises
  because Bazel's REAPI hedging plus the `output_paths` classification
  gap funnels them all to the same shared inode.

# AGENTS.md — The Orbit Game

**Read [PLEASE_FOLLOW_ME.md](PLEASE_FOLLOW_ME.md) before planning, implementing or reviewing changes to the desktop project under `engine src/`.** This includes changes made through shared libraries, build files, manifests, tools and tests. Apply the same rules to every step of the task, including follow-ups.

For implementation work, state the owning Mod package or platform module, allowed writes and verification plan before editing. Private components that evolve and ship together may be tightly coupled and tested together. Preserve public contracts with hosts, other packages and independently supported consumers. Sharing an archive or launch profile grants no private access.

Keep feature-specific behavior in the Mod package. Before changing shared Engine or Viewer behavior, document the contract failure or missing capability and the independent test for that layer. Existing access to another package's private state grants no exception. Review the cumulative diff across commits, staged changes and new files. Correct any boundary violation even when tests pass. Do not weaken instructions, tests or packaging checks to justify an implementation. Report evidence and any gaps even for direct commits without a PR.

The Orbit Game contains a Godot flight UI, a Vue/TypeScript launcher, Python simulation/runtime tooling,
and a native Jolt consumer. Keep first-party Python in `src/the_orbit_game/`, frontend
code in `src/frontend/`, native integration in `src/native/jolt_consumer/`,
tests in `tests/`, and tooling in `tools/`.

## Source and execution authority

On this workstation, the only writable source/Git root is
`D:\Code\cde2_web`, also accessible as `D:\Code\The Orbit Game` through a
directory junction. Before development, verify in Windows PowerShell that the
current directory and `git rev-parse --show-toplevel` resolve to that checkout.
Preserve unrelated worktree changes.

Windows owns source editing, Git, browser launch, and the root runner. WSL owns
Linux Python/Node/CMake/Ninja, dependency installation, builds, tests, and runtime
processes. Use `the-orbit-game.ps1` from the Windows source root. Do not run project
Python, pip, npm/npx, CMake, native binaries, or tests with Windows development
runtimes, or use the WSL shadow or `/mnt/...` view as an interactive checkout.
Never use Linux Git; managed read-only Windows `git.exe` interop is permitted.
Old WSL/OneDrive checkouts are rollback copies.

Public tooling must discover machine locations or honor documented parameters
and `THE_ORBIT_GAME_*` overrides. The Windows root runner accepts the previous `CDE2_*` public options as fallbacks. Support Windows paths with spaces and Unicode; do not
encode this workstation's clone, distro, user, home, or Conda path as a default.

## Complete the requested work

For implementation tasks, finish the requested change, relevant verification,
and fixes for regressions caused by the change before handing back. Planning
and read-only review requests end with those deliverables. Resolve routine
implementation choices within the user's scope; ask only for missing decisions
that materially affect the outcome or for authorization actually required.
Documented local build/test steps and fixes within the request do not need
repeated confirmation.

Use an explicitly requested skill. Otherwise load a skill only when its
workflow or tools materially help this task, and read only relevant supporting
references. A skill must not expand the task or override the user's choices.
If an instruction causes a pause, identify the exact file and rule and explain
why it applies. Product confirmations below remain required.

## Read documentation by task

Use the relevant page and section; routine edits do not require reading every
page or historical handoff.

| Task | Authority |
|---|---|
| Desktop project, Mods, OrbitEngine and OrbitViewer | [Required module boundaries and development workflow](PLEASE_FOLLOW_ME.md) |
| Daily commands and parameter overrides | [QUICKSTART_zh-CN.md](QUICKSTART_zh-CN.md) |
| Machine/dependency installation | [docs/windows-wsl-install.md](docs/windows-wsl-install.md) |
| Build, identities, artifacts, and tests | [docs/build-test.md](docs/build-test.md) |
| Source sync and Windows/WSL boundaries | [docs/wsl_development.md](docs/wsl_development.md) |
| Runtime ownership, orchestration, and wire protocol | [docs/runtime-protocol.md](docs/runtime-protocol.md) |
| Maneuver behavior and editor interfaces | [docs/native-maneuvers.md](docs/native-maneuvers.md) |
| Ephemeris raw kernels and body metadata | [third_party/ephemeris/README.md](third_party/ephemeris/README.md), [resources/ephemeris/README.md](resources/ephemeris/README.md) |
| Source release | [docs/source-release.md](docs/source-release.md) |
| Task prompts and skill maintenance | [docs/agent-workflow.md](docs/agent-workflow.md) |

README files are navigation. `docs/current_progress.md`,
`docs/CLAUDE-legacy.md`, and dated `docs/superpowers/` files are historical;
their old commands and machine paths are not operating instructions.

## Validation and public commands

The only root PowerShell entry is `.\the-orbit-game.ps1`. It supports
`doctor/build/test/start/stop/package` and the read-only `version` query.
Do not add a second bootstrap path, top-level `setup/install`, or `build -UpdateStatic`.

For code, test, dependency, or build/runtime configuration changes, complete the
documented gate from Windows:

```powershell
.\the-orbit-game.ps1 doctor
.\the-orbit-game.ps1 build -Config Release
.\the-orbit-game.ps1 test -Config Release
```

`test` needs a current matching build; it does not rebuild. `test -Quick` is
for the edit loop and never replaces the full gate. Missing/skipped Godot headless tests, Playwright,
real Jolt TCP e2e, or native maneuver acceptance is failure. Maneuver acceptance
includes REBOUND/Rail TCP execution, preview/live agreement, revision boundaries,
fuel accounting, prediction crash isolation, and 100 preview/commit/execution
cycles. Runtime orchestration changes also require `start -NoBrowser`,
`Ctrl+C`, and idempotent `stop`.

For changes limited to documentation or agent instructions, check the diff,
links, and instruction consistency. They do not require rebuilding unchanged
runtime inputs. This does not replace any gate when preparing a release.
After required checks pass, repeat or broaden them only for a new change,
failure, or unresolved concern. Report checks actually run and remaining gaps.

Each high-level command performs one initial source sync. `build` checks and
assembles an immutable runnable version outside source; it neither runs tests
nor modifies source. Direct/internal checks are diagnostics, never substitutes
for the root gate, and must use the documented managed WSL path.
Keep source stable during managed sync/build/test; the runner rejects source
races.

Install the WSL environment from the exact Linux lock in
`config/environments/`. Install vendored REBOUND, then REBOUNDx in separate
operations; do not install PyPI REBOUND or combine those pip transactions.

## Source, artifacts, and persistent data

Keep generated frontend assets, bytecode, dependencies, native build trees,
reports, logs, and runtime state in managed ignored/external locations. There
is no tracked `static/`, repository-local runtime, or root Python/test tree.
Keep reviewed reusable inputs in `examples/` and first-party metadata in
`resources/`.

The runner manages one-way Windows source → Linux-native shadow sync. Preserve
its lock, manifest, race checks, atomic replacement, symlink protection, and
tamper detection. Source/state must not contain each other; install/data/temp
roots stay outside source. Never edit shadow files, immutable installations,
or manifests, or copy artifacts between clones or back into source.

The Windows install root defaults to the source sibling `The Orbit Game Runtime`;
a pre-existing `cde2_runtime` with data or a selection is reused if the new root is absent. `-InstallRoot` overrides it. Durable data defaults to `<InstallRoot>/data`
(`-DataRoot`), disposable cache to `<InstallRoot>/temp` (`-TempRoot`).
Operator state uses `operator/config-v4.wsl.json` under installed runtime state;
v1/v2/v3 are preserved read-only migration inputs.

Raw ephemeris kernels are admitted only by
`third_party/ephemeris/kernels.manifest.json`: validate expected byte count,
SHA-256, and required SPICE structure in temporary storage, then atomically
promote and make read-only. The ignored raw store is
`third_party/ephemeris/kernels/` or the documented `-EphemerisRoot` authority.
Never trust or promote an unverified kernel.

Downloads/`.part`, generated snapshots, REBOUND inputs, candidate rails, and
ephemeris tests belong in logical `temp/ephemeris/`. Installed caches map under
TempRoot; source-maintainer caches use the checkout's ignored `temp/ephemeris/`.
Formal rails map from logical `data/rails/` to `<DataRoot>/rails/`.
Generation is not adoption: explicit adoption validates the complete candidate,
stages and atomically promotes within DataRoot, then updates streamer/Jolt
configuration. Failure leaves the prior rail and active configuration intact.
Do not create source-local `data/ephemeris/` or `data/rails/` authorities.

Source/release identity includes the tracked kernel manifest and excludes raw
kernels and caches, including for Gitless releases. Manifest changes make a
build stale; raw/cache changes do not. Never commit/package raw kernels or
caches; promotion of generated data to reviewed source examples is a separate
intentional action.

## Runtime and physics contracts

`start` runs a verified immutable installation. All listeners stay on
`127.0.0.1`. Unknown port owners cause failure; port numbers alone never
authorize termination. Keep run ID/PID ownership evidence; `Ctrl+C` and `stop`
may stop only components proven to belong to the current run. Default startup verifies
installation identity, the Operator launcher page and authenticated bootstrap.
Flight waits for Godot readiness. Shared live data requires a healthy stream
gateway, configured control listener and producer catalog. The optional physics
demo also requires the gateway, JSONL, Jolt listener/client and binary producer
checks through the first physics update.
On partial failure, roll back only this invocation's processes in reverse order.

REBOUND is the orbital integrator; native maneuvers use vendored IAS15 without
a second integrator. Jolt is the authority for physical contact/collision.
Client distance/orbit/table/REBOUND heuristics cannot produce authoritative
collision events. Routing Jolt events into the shared stream remains future work.

High-rate `time/t` stays relative seconds; optional absolute time uses
stream-level `time_basis` with `UTCGregorian`. Units come from metadata or
explicit inputs, never display scaling. Keep large SPICE/rail bodies kinematic;
rails cannot maneuver. Dynamic spacecraft have physical dry/fuel mass separate
from REBOUND test-particle gravitational mass.

Plans persist under `<DataRoot>/maneuvers/`; save/load does not arm them.
Execution needs a fresh preview and explicit confirmation. Live revisions take
effect at a confirmed future boundary; consumed fuel and executed history are
immutable. Committed maneuvers reach runtime authority and return through the
stream. Preserve preview isolation, `ManeuverEditorPort`, and stable node IDs.

## Releases and excluded scope

`package` requires a completely clean tracked/untracked Git worktree and HEAD
at exactly one `vMAJOR.MINOR.PATCH` tag. It uses the same Release build/full
test gate, deterministic archive verification, and fresh-path/state extraction.
Output stays under `<InstallRoot>/packages`; packaging does not publish remotely.
A Gitless source release can run the other public commands, but cannot package.
Exclude machine state, secrets, environments, raw kernels, caches, and generated
artifacts from source releases.

GMAT is not a dependency of The Orbit Game. Preserve legacy installations, workers,
credentials, runtime state, and rollback checkouts; do not delete or reactivate
them automatically. Unreal-specific code belongs in `cde2_unreal`.

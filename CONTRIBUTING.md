# Contributing to Cater

Build the project with [Zig 0.17.1](docs/getting-started.md) and Git. The
message hook uses Python 3. On a fresh clone, activate the repository hooks.

```sh
zig build setup-hooks
git switch main
git switch -c fix/short-description
```

Keep each change focused. Describe the observed behavior, the expected
result and how a reviewer can reproduce it. Include a regression test with
a bug fix. Discuss changes to the public ABI or lock order before extending
an implementation across layers.

## Code and tests

Follow the [engineering rules](AGENTS.md) and [Zig conventions](docs/development/coding-style.md).
Keep small unit tests next to the code they exercise. Larger module tests may
live in a sibling `*_test.zig`. Cross-module checks belong in [kernel
tests](kernel/tests/) or [guest tests](userspace/tests/). Linux C probes share
[userspace/probes/linux](userspace/probes/linux/). Keep runtime dependencies out of the test tree.

Register each executable and its source in the [program manifest](tools/maintenance/artifacts.zig).
Keep command names stable when moving files. The [Cater SDK](userspace/sdk/)
and [public ABI](abi/) are the interfaces available to user programs.
Check the [dependency rules](docs/architecture/overview.md#3-subsystem-boundaries)
when adding an import. Place program-specific helpers alongside their callers.

The same manifest lists six unit-test roots and a separate graph check. Add imports to
the appropriate root for new modules. Check both guest execution order and
the independent [host report checks](tools/qemu/suite_report.zig) when extending
the guest suites. Run tests sequentially on local machines.

```sh
zig build fmt -j1
zig build fmt-check -j1
zig build test -j1
zig build -j1
zig build test-services -j1
zig build test-qemu -j1
python -B scripts/test_checks.py
python scripts/check_docs.py
```

QEMU is required for kernel changes. Select additional [test configurations](docs/development/testing.md)
for affected devices and protocols. The test runner uses a temporary disk.
Use `zig build run -Dprobes=true -j1` for interactive Linux probes. Service
tests boot the standard archive. Preserve `.cater/`, all existing data images,
installed tools and pinned dependencies. Follow the [local state rules](docs/development/local-state.md).

## Commit messages

Use `type(scope): imperative summary`. Use one lowercase scope for the owning
component. Omit the scope for repository-wide work. Keep the whole title to
72 characters, use an English verb starting in lowercase and omit the final
period. Put a blank line before the body. Explain motivation, ownership,
failure handling or compatibility when the change is nontrivial.

| Type | Purpose |
| --- | --- |
| `feat`, `fix` | Add behavior or correct a defect |
| `refactor`, `perf` | Restructure code or improve measured performance |
| `test`, `docs` | Update coverage or documentation |
| `build`, `ci` | Change the build graph or automation |
| `chore`, `revert` | Maintain the repository or reverse a specific change |

Prefer established scopes such as `abi`, `boot`, `hal`, `ke`, `mm`, `ob`,
`ipc`, `proc`, `procfs`, `net`, `vfs`, `tty`, `posix`, `native`,
`user`, `sdk` and `tools`. Use `user` for commands and `sdk` for the library.

```text
fix(ke): retain the thread stack until the last CPU releases it

A preempted worker can still reference its stack during the switch.
Wait for the owning CPU to publish completion before reclaiming it.
```

Keep milestone numbers out of ordinary titles. End a numbered merge title
with `(M<number>)`. Maintenance merges need no number. For a major module,
add a separate `CI: full` footer to the merge message. The hook checks syntax.
Reviewers assess whether the title and rationale describe the actual diff.

## Integration

Branch from `main` using `feat/`, `fix/`, `refactor/`, `docs/`, `test/`,
`build/` or `ci/`. Keep moves and behavior changes in separate commits.
Update the [roadmap](docs/roadmap.md) with scope, checks, pending work and
remaining limits. Put long acceptance records in [history](docs/history/).

Use a single `git merge --no-ff` for a verified milestone. The maintainer
publishes verified `main` only. Check the [CI result](docs/development/ci.md)
after publishing. Published history is protected against routine rewrites.

# Coding Style, Commenting & Git Workflow

## 1. Formatting & Line Endings

- **Canonical Formatter**: `zig fmt` governs all Zig code (`build.zig`, `src/`, `tools/`). Run `zig build fmt` before committing; `zig build fmt-check` is enforced by both the local Git `pre-commit` hook and GitHub Actions CI.
- **EditorConfig & GitAttributes**: UTF-8 without BOM, LF (`\n`) line endings across all platforms (including Windows), 4-space indentation for Zig/C/Assembly/Linker scripts, 2-space indentation for Markdown/YAML.
- **Activate Local Hook Once**:
  ```sh
  zig build setup-hooks
  ```

## 2. Zig Naming & Idiom Conventions (Zig 0.17.1)

| Construct | Convention | Example |
| :--- | :--- | :--- |
| Files & Directories | `snake_case` | `boot_info.zig`, `ring_buffer.zig` |
| Types (Structs, Enums, Unions, Functions returning `type`) | `PascalCase` | `PageFrame`, `HandleTable`, `RingBuffer` |
| Functions & Methods | `camelCase` | `allocPages`, `switchContext`, `readReg` |
| Variables, Fields, Constants | `snake_case` | `hhdm_offset`, `spinlock_depth`, `page_size` |
| Error Sets | `PascalCase` | `error.AccessDenied`, `error.PeerClosed` |

### Key Zig 0.17.1 Patterns
- Use `std.lang` instead of deprecated `std.builtin`.
- Use lowercase calling conventions: `callconv(.c)`, `callconv(.naked)`.
- Prefer intrusive `std.DoublyLinkedList` and `std.Treap` over heap-allocated node wrappers in kernel hot paths.
- Use strongly typed address wrappers (`mm.PhysAddr`, `mm.VirtAddr`) instead of raw `usize` integers.
- Never reference `builtin.cpu.arch` outside `src/hal/` and `src/boot/`.

## 3. Documentation & Commenting Rules

All documentation (`AGENTS.md`, `docs/*.md`, `README.md`), source comments, log messages, and Git commits are written in **clear, concise English** (`README.zh-CN.md` is the sole Simplified Chinese file).

1. **Module Header (`//!`)**: Required at the top of every `.zig` file explaining responsibility, architectural layer, and synchronization/safety invariants.
2. **Public API Docs (`///`)**: Required on every `pub` declaration documenting contract, error conditions, and lock preconditions where applicable.
3. **Inline Comments (`//`)**: Explain *why* a non-obvious constraint exists (RISC-V CSR ordering, memory fence semantics, FAT32 spec rule, lock rank), never restate self-evident syntax.

## 4. Git Branching & Commit Protocol

1. **Branch Per Milestone / Feature**:
   - Create descriptive topic branches off `main`: `docs/...`, `feat/...`, `fix/...`, `refactor/...`, `test/...`.
2. **Conventional Commits**:
   - Format: `<type>(<scope>): <imperative summary in English>`
   - Examples:
     - `build: add pure-zig GPT+FAT32 UEFI image generator`
     - `feat(mm): implement Sv48/Sv39 page tables and W^X kernel remapping`
     - `test(ipc): verify cross-thread capability handle transfer`
3. **Pre-Merge Gate**:
   Every branch must pass before merging into `main`:
   - `zig build fmt-check`
   - `zig build test`
   - `zig build test-qemu`
4. **Non-Fast-Forward Milestone Merges**:
   - Merge completed topic branches into `main` using `git merge --no-ff <branch>` to preserve clear milestone topology.
   - Local commits are reviewed by the maintainer prior to pushing to `origin`.

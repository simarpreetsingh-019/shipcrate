# Security audit of shipcrate

Date: 2026-11-27 · shipcrate 0.6.0 + unreleased changes · run on macOS (Apple silicon).

This audit looked at the pieces of shipcrate that users run, then attacked each one locally.
The attacks are now checked by `sh tests/test-security.sh`, which the gate (`sh scripts/check.sh`) runs on every commit.

## What was checked

| Piece | Who controls the input | Attacks tried |
|---|---|---|
| `shipcrate init` | the project being set up (Cargo.toml, package.json, Xcode files), command-line options, file names from GitHub releases | quotes, `$(…)`, backticks, `;` and line breaks in the name, description, repo, bundle ID and tap |
| `install.sh` | the release manifest and the downloaded file | wrong or non-hex checksums; `../` or `/` in the file name; archive members with `../` or absolute paths; the program as a symlink; a symlinked folder followed by a file written through it; two candidate programs |
| Updaters (`upgrade`), Rust, Go, Python, Node, Swift | the release manifest and the downloaded file | the same archive tricks; download URLs outside the project's releases; manifest overrides |
| `scripts/release.sh` | the version you type | a version with `;` and shell code |
| MCP server (`mcp/server.js`) | the AI agent calling it | how commands are run; argument checks |
| Release workflows | tag names and release text on GitHub | event data used directly in `run:` lines; actions not pinned to a commit |

## Findings

### 1. Fixed (high): a project name could run code
**What happened:** `shipcrate init` reads a project's name from its own files, such as `Cargo.toml` or `package.json`, and writes it inside `'…'` in `release.conf` and `install.sh`. A name like `x'$(touch PWNED)'` ended the quoted string. Every later shipcrate script that read `release.conf` then ran the rest as shell code. Running `shipcrate init` on a cloned repo you don't control was enough.

**Fix:**
- The product name may use only letters, digits, spaces and `. _ + -`.
- Every value written into the generated files is refused if it contains a quote or a line break.
- Descriptions have their quotes removed instead, because "It's fast" is normal.
- File names read from GitHub releases are kept only if they use safe characters.

### 2. Fixed (medium): an app update signed by someone else was accepted
**What happened:** the Mac app updater checked that the downloaded app had the right bundle ID and a valid signature, but any valid signature passed, including an ad-hoc one. The SHA-256 check from the manifest still applied, so this mattered only if the manifest itself was changed.

**Fix:** when the running app is signed with a team ID, the update must be signed by the same team.

### 3. No issue found
- **`install.sh`:**
  - Bad checksums and unsafe file names are refused.
  - `../`, absolute-path and symlink tricks either fail to unpack or stay inside the temporary folder.
  - A symlinked program is never installed.
  - With the default manifest, downloads must come from `https://github.com/OWNER/REPO/releases/download/`.
- **Updaters:**
  - URLs and checksums are checked, and file names must not contain `/`, `\` or a leading `..`.
  - The Python updater reads the program from the archive in memory and never unpacks to disk.
  - The Rust, Go and Node updaters unpack into a private temporary folder and refuse symlinks (`lstat`).
  - A manifest override must use https, or a local `file://`/loopback address only when the matching option is on.
- **`release.sh`:** versions must look like `1.2.3`, so a version containing `;` is refused.
- **MCP server:** it runs commands with `execFile` and never through a shell. Versions and repo names are checked against strict patterns.
- **Workflows:**
  - The default permissions are `contents: read`.
  - Tag names reach scripts through environment variables, not pasted into `run:` lines.
  - Third-party actions are pinned to a commit SHA. GitHub's own `actions/*` are pinned by version tag.

## Known limits (by design)
- **Trust in GitHub:** the manifest's checksum proves the download matches what was published. It doesn't protect against a compromised GitHub account that publishes both the file and the manifest. Build provenance (`gh attestation verify`), which `install.sh` checks when `gh` is installed, is the protection for that case.
- **First install of a Mac app:** `install.sh` has no earlier copy of the app to compare a team ID against. It checks the checksum, bundle ID and signature.
- **MCP tools run the project's scripts:** the `shipcrate_check` and `shipcrate_release_preview` tools are marked read-only because they publish nothing. They do run the project's own `scripts/`, so only point them at projects you trust.
- **Your own commands:** `BUILD_CMD` and `VERSION_CMD` in `release.conf` are commands you write, and shipcrate runs them as given.

## Run it yourself

```sh
sh tests/test-security.sh
```

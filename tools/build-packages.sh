#!/bin/sh
# Build the updaters as packages (learned from axoupdater), so projects can get updater fixes from their package
# manager instead of a copied file. Builds into dist/packages/ and checks each one; publishing is a separate,
# manual step by the maintainer (npm publish / twine upload / cargo publish), never done by this script.
#   sh tools/build-packages.sh
# Packages (same code as templates/updaters/, configured at run time instead of by `shipcrate init`):
#   npm    shipcrate-update     const u = require("shipcrate-update"); u.configure({ repo: "o/r", binary: "mycli" })
#   PyPI   shipcrate-update     import shipcrate_update as u; u.configure(repo="o/r", binary="mycli")
#   crate  shipcrate-updater    shipcrate_updater::updater!(repo: "o/r", binary: "mycli", env: "MYCLI", token: "mycli", public_key: "");
set -eu
cd "$(dirname "$0")/.."
KIT=$PWD; V=$(sed -n 's/^KIT_VERSION=//p' bin/shipcrate); OUT="$KIT/dist/packages"
rm -rf "$OUT"; mkdir -p "$OUT/node" "$OUT/python/shipcrate_update" "$OUT/rust/src"
python3 - "$KIT" "$OUT" "$V" <<'EOF'
import re, sys, pathlib
kit, out, ver = pathlib.Path(sys.argv[1]), pathlib.Path(sys.argv[2]), sys.argv[3]
T = kit / "templates/updaters"
generic = {"{{BINARY}}": "your-cli", "{{PRODUCT}}": "your app", "{{ENV}}": "YOURCLI", "{{TOKEN}}": "your-cli", "{{REPO}}": "owner/repo"}
def docs(s):  # placeholders left in comments become generic words
    for k, v in generic.items(): s = s.replace(k, v)
    return s
def sub(s, old, new):
    assert old in s, old; return s.replace(old, new, 1)

# ---------- npm
js = (T / "node/update-check.js").read_text()
js = sub(js, 'const REPO = "{{REPO}}";', 'let REPO = "";')
js = sub(js, 'const PUBLIC_KEY = "";', 'let PUBLIC_KEY = "";')
js = sub(js, 'const BINARY = "{{BINARY}}";', 'let BINARY = "";')
js = sub(js, 'const OPT_OUT = "{{ENV}}_NO_UPDATE_CHECK";', 'let OPT_OUT = "";')
js = sub(js, 'const MANIFEST_ENV = "{{ENV}}_UPDATE_MANIFEST";', 'let MANIFEST_ENV = "";')
js = sub(js, 'const CHANNEL_ENV = "{{ENV}}_CHANNEL";', 'let CHANNEL_ENV = "";')
js = sub(js, 'const TOKEN = "{{TOKEN}}";', 'let TOKEN = "";')
js = sub(js, 'let BETA_MANIFEST = "{{BETA_MANIFEST}}";', 'let BETA_MANIFEST = "";')
js = sub(js, 'let STABLE_MANIFEST = "{{STABLE_MANIFEST}}";', 'let STABLE_MANIFEST = "";')
js = sub(js, 'let PACKAGE = "{{NPM_PACKAGE}}";', 'let PACKAGE = "";')
js = sub(js, 'function policy(opts = {}) {', 'function policy(opts = {}) {\n  if (!REPO) throw new Error("shipcrate-update: call configure({ repo, binary }) first");')
js = sub(js, 'module.exports = { ', '''// Package API: configure once at startup (what `shipcrate init` fills in for a copied file).
function configure({ repo, binary, env, token, publicKey = "", npmPackage = "" } = {}) {
  PACKAGE = npmPackage;
  if (!/^[\\w.-]+\\/[\\w.-]+$/.test(String(repo || ""))) throw new Error("configure: repo must look like owner/name");
  if (!/^[\\w.-]+$/.test(String(binary || ""))) throw new Error("configure: binary is the command name, e.g. mycli");
  const e = String(env || binary).toUpperCase().replace(/[^A-Z0-9]/g, "_");
  BETA_MANIFEST = `https://github.com/${repo}/releases/download/channel/beta.json`;
  STABLE_MANIFEST = `https://github.com/${repo}/releases/latest/download/latest.json`;
  REPO = repo; BINARY = binary; TOKEN = String(token || binary).toLowerCase(); PUBLIC_KEY = publicKey;
  OPT_OUT = `${e}_NO_UPDATE_CHECK`; MANIFEST_ENV = `${e}_UPDATE_MANIFEST`; CHANNEL_ENV = `${e}_CHANNEL`;
}

module.exports = { configure, ''')
assert "{{" not in re.sub(r"//.*", "", js), "placeholder left in code"
(out / "node/index.js").write_text(docs(js))
(out / "node/package.json").write_text(f'''{{
  "name": "shipcrate-update",
  "version": "{ver}",
  "description": "Update notices and a verified self-upgrade for Node CLIs released with shipcrate: signed manifests, staged rollout, yank, required updates, announcements. No dependencies, no telemetry.",
  "main": "index.js",
  "files": ["index.js", "README.md", "LICENSE"],
  "engines": {{ "node": ">=18" }},
  "license": "MIT",
  "repository": {{ "type": "git", "url": "https://github.com/simarpreetsingh-019/shipcrate" }},
  "keywords": ["update", "self-update", "cli", "release", "rollout", "shipcrate"]
}}
''')

# ---------- PyPI
py = (T / "python/update_check.py").read_text()
py = sub(py, 'REPO = "{{REPO}}"', 'REPO = ""')
py = sub(py, 'BINARY = "{{BINARY}}"', 'BINARY = ""')
py = sub(py, 'OPT_OUT = "{{ENV}}_NO_UPDATE_CHECK"', 'OPT_OUT = ""')
py = sub(py, 'MANIFEST_ENV = "{{ENV}}_UPDATE_MANIFEST"', 'MANIFEST_ENV = ""')
py = sub(py, 'CHANNEL_ENV = "{{ENV}}_CHANNEL"', 'CHANNEL_ENV = ""')
py = sub(py, 'TOKEN = "{{TOKEN}}"', 'TOKEN = ""')
py = sub(py, 'BETA_MANIFEST = "{{BETA_MANIFEST}}"', 'BETA_MANIFEST = ""')
py = sub(py, 'STABLE_MANIFEST = "{{STABLE_MANIFEST}}"', 'STABLE_MANIFEST = ""')
py = sub(py, 'class Policy:', '''def configure(repo, binary, env=None, token=None, public_key=""):
    """Package API: call once at startup (what `shipcrate init` fills in for a copied file)."""
    global REPO, BINARY, TOKEN, PUBLIC_KEY, OPT_OUT, MANIFEST_ENV, CHANNEL_ENV, BETA_MANIFEST, STABLE_MANIFEST
    STABLE_MANIFEST = f"https://github.com/{repo}/releases/latest/download/latest.json"
    BETA_MANIFEST = f"https://github.com/{repo}/releases/download/channel/beta.json"
    import re as _re
    if not _re.fullmatch(r"[\\w.-]+/[\\w.-]+", repo or ""):
        raise ValueError("configure: repo must look like owner/name")
    if not _re.fullmatch(r"[\\w.-]+", binary or ""):
        raise ValueError("configure: binary is the command name, e.g. mycli")
    e = _re.sub(r"[^A-Z0-9]", "_", (env or binary).upper())
    REPO, BINARY, TOKEN, PUBLIC_KEY = repo, binary, (token or binary).lower(), public_key
    OPT_OUT, MANIFEST_ENV, CHANNEL_ENV = f"{e}_NO_UPDATE_CHECK", f"{e}_UPDATE_MANIFEST", f"{e}_CHANNEL"


class Policy:''')
py = sub(py, '        env = os.environ.get(MANIFEST_ENV, "")', '        if not REPO:\n            raise RuntimeError("shipcrate_update: call configure(repo=..., binary=...) first")\n        env = os.environ.get(MANIFEST_ENV, "")')
body = py[py.index('"""', 3) + 3:]   # after the module docstring
assert "{{" not in "\n".join(l.split("#")[0] for l in body.splitlines()), "placeholder left in code"
(out / "python/shipcrate_update/__init__.py").write_text(docs(py))
(out / "python/pyproject.toml").write_text(f'''[build-system]
requires = ["setuptools>=61"]
build-backend = "setuptools.build_meta"

[project]
name = "shipcrate-update"
version = "{ver}"
description = "Update notices and a verified self-upgrade for Python CLIs released with shipcrate. Standard library only, no telemetry."
readme = "README.md"
requires-python = ">=3.9"
license = {{ text = "MIT" }}
urls = {{ Homepage = "https://github.com/simarpreetsingh-019/shipcrate" }}

[tool.setuptools]
packages = ["shipcrate_update"]
''')

# ---------- crate: a macro that creates the update module inside your crate, with your values as constants
rs = (T / "rust/update.rs").read_text()
rs = rs[:rs.index("#[cfg(test)]")].rstrip() + "\n"          # the template's tests stay in shipcrate
assert "$" not in rs, "macro_rules bodies can't contain $"
rs = "\n".join(("// " + l[3:].lstrip() if l.startswith("//!") else l) for l in rs.splitlines())
rs = sub(rs, 'pub const REPO: &str = "{{REPO}}";', 'pub const REPO: &str = $repo;')
rs = sub(rs, 'pub const PUBLIC_KEY: &str = "";', 'pub const PUBLIC_KEY: &str = $pk;')
rs = sub(rs, 'pub const BINARY: &str = "{{BINARY}}";', 'pub const BINARY: &str = $bin;')
rs = sub(rs, 'pub const NPM_PACKAGE: &str = "{{NPM_PACKAGE}}";', 'pub const NPM_PACKAGE: &str = $bin;')   # crate users: npm package named like the program
rs = sub(rs, 'const OPT_OUT: &str = "{{ENV}}_NO_UPDATE_CHECK";', 'const OPT_OUT: &str = concat!($env, "_NO_UPDATE_CHECK");')
rs = sub(rs, 'const MANIFEST_ENV: &str = "{{ENV}}_UPDATE_MANIFEST";', 'const MANIFEST_ENV: &str = concat!($env, "_UPDATE_MANIFEST");')
rs = sub(rs, 'const CHANNEL_ENV: &str = "{{ENV}}_CHANNEL";', 'const CHANNEL_ENV: &str = concat!($env, "_CHANNEL");')
rs = sub(rs, 'const CACHE_DIR: &str = "{{TOKEN}}";', 'const CACHE_DIR: &str = $tok;')
rs = sub(rs, 'const USER_AGENT: &str = "{{TOKEN}}-update-check";', 'const USER_AGENT: &str = concat!($tok, "-update-check");')
rs = sub(rs, 'const STABLE_MANIFEST: &str = "{{STABLE_MANIFEST}}";', 'const STABLE_MANIFEST: &str = concat!("https://github.com/", $repo, "/releases/latest/download/latest.json");')
rs = sub(rs, 'const BETA_MANIFEST: &str = "{{BETA_MANIFEST}}";', 'const BETA_MANIFEST: &str = concat!("https://github.com/", $repo, "/releases/download/channel/beta.json");')
code = "\n".join(l for l in rs.splitlines() if not l.lstrip().startswith("//"))
assert "{{" not in code, [l for l in code.splitlines() if "{{" in l][:3]
lib = f'''//! shipcrate's Rust updater as a crate (learned from axoupdater): update notices, a verified `upgrade`
//! (checksums, optional Ed25519-signed manifest), staged rollout, yank, required updates and announcements.
//! Standard library only (shells out to `curl` and `tar`). No telemetry: one anonymous GET a day at most.
//!
//! ```ignore
//! shipcrate_updater::updater!(repo: "owner/mycli", binary: "mycli", env: "MYCLI", token: "mycli", public_key: "");
//! // creates `mod update` here, with the same API as shipcrate's copied file:
//! update::notify(env!("CARGO_PKG_VERSION"));
//! ```
#[macro_export]
macro_rules! updater {{
    (repo: $repo:literal, binary: $bin:literal, env: $env:literal, token: $tok:literal, public_key: $pk:literal $(,)?) => {{
        #[allow(dead_code)]
        pub mod update {{
{docs(rs)}
        }}
    }};
}}
'''
(out / "rust/src/lib.rs").write_text(lib)
(out / "rust/Cargo.toml").write_text(f'''[package]
name = "shipcrate-updater"
version = "{ver}"
edition = "2021"
description = "Update notices and a verified self-upgrade for Rust CLIs released with shipcrate: signed manifests, staged rollout, yank, required updates. Std only, no telemetry."
license = "MIT"
repository = "https://github.com/simarpreetsingh-019/shipcrate"
keywords = ["update", "self-update", "cli", "release", "rollout"]
categories = ["command-line-utilities"]
''')
EOF
for d in node python rust; do cp LICENSE "$OUT/$d/" 2>/dev/null || true
  printf '# shipcrate %s updater\n\nThe updater from [shipcrate](https://github.com/simarpreetsingh-019/shipcrate) as a package. See the comment at the top of the source for the API, and shipcrate'"'"'s docs for the release side (latest.json, signing, rollout, yank).\n' "$d" > "$OUT/$d/README.md"; done

# ---------- check each package works from outside
say() { printf '%s\n' "$*"; }
T=$(mktemp -d); trap 'rm -rf "${T:?}"' EXIT
(cd "$OUT/node" && npm pack --silent --pack-destination "$T" >/dev/null) && mkdir -p "$T/use" && (cd "$T/use" && npm init -y >/dev/null && npm install --silent --no-audit --no-fund "$T"/shipcrate-update-*.tgz >/dev/null) \
  && node -e 'const u=require(process.argv[1]+"/use/node_modules/shipcrate-update"); let threw=false; try{u.policy()}catch{threw=true}; if(!threw) throw "no configure guard";
      u.configure({repo:"o/r",binary:"mycli"}); const p=u.policy(); if(!p.manifest.includes("github.com/o/r/")) throw p.manifest; if(!u.isNewer("1.10.0","1.9.0")) throw "order";' "$T" \
  && say "✓ npm   shipcrate-update $V ($(ls "$T"/shipcrate-update-*.tgz | xargs basename))" || { say "✗ npm package"; exit 1; }
PYTHONPATH="$OUT/python" python3 -I -c '
import sys; sys.path.insert(0, sys.argv[1]); import shipcrate_update as u
try: u.Policy(); raise SystemExit("no configure guard")
except RuntimeError: pass
u.configure(repo="o/r", binary="mycli"); p = u.Policy(); assert "github.com/o/r/" in p.manifest and u.CHANNEL_ENV == "MYCLI_CHANNEL"' "$OUT/python" \
  && say "✓ PyPI  shipcrate-update $V (import check)" || { say "✗ Python package"; exit 1; }
(cd "$OUT/python" && python3 -m pip wheel --no-deps --no-build-isolation -q -w "$OUT/python/dist" . >/dev/null 2>&1) || true
W1=$(ls "$OUT/python/dist" 2>/dev/null | head -1)
case "$W1" in shipcrate_update-*.whl) say "  wheel: $W1" ;;
  *) rm -rf "$OUT/python/dist"; say "  • no wheel here (setuptools too old for pyproject.toml): build it with python -m build, which fetches a current one" ;; esac
mkdir -p "$T/rs/src" && printf '[package]\nname = "use-updater"\nversion = "0.1.0"\nedition = "2021"\n\n[dependencies]\nshipcrate-updater = { path = "%s" }\n' "$OUT/rust" > "$T/rs/Cargo.toml"
printf 'shipcrate_updater::updater!(repo: "o/r", binary: "mycli", env: "MYCLI", token: "mycli", public_key: "");\nfn main() { assert!(update::is_newer("1.10.0", "1.9.0")); assert_eq!(update::REPO, "o/r"); println!("ok"); }\n' > "$T/rs/src/main.rs"
(cd "$T/rs" && CARGO_TARGET_DIR="$T/rs/target" cargo run -q --offline 2>"$T/rs.err") | grep -q ok && say "✓ crate shipcrate-updater $V (used from a test crate)" || { say "✗ Rust crate"; tail -20 "$T/rs.err"; exit 1; }
say "Built in dist/packages/. Publishing is manual: npm publish (node), python -m build && twine upload (python), cargo publish (rust)."

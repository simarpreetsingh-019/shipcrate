"""Update notice and `hello-py upgrade` for hello-py (from shipcrate). Standard library only.

Privacy: at most once a day, one anonymous GET of the release manifest (latest.json on GitHub Releases).
Nothing about the user or machine is sent; no telemetry. Off with HELLO_PY_NO_UPDATE_CHECK=1; never runs in CI
or without a terminal.

Put this file inside your package (e.g. src/yourtool/update_check.py; it starts in updater/).
API: notify(current) · check(current) -> dict|None · announcement(current) · upgrade(current, rollback=False) -> str

Use:
    from . import update_check
    update_check.notify(__version__)                 # built-in one-line notice after an interactive command
    latest = update_check.check(__version__)         # or feed your own notification system
    print(update_check.upgrade(__version__))         # `hello-py upgrade` (rollback=True for --rollback)
Announcements (scripts/announce.sh) print once per message inside notify(); or read them with announcement().
Beta channel: HELLO_PY_CHANNEL=beta reads the beta manifest (pre-releases plus every stable release).
Staged rollouts ("rollout": N), pulled versions ("yanked") and required updates ("min_version") are handled for you.
A mirror or your own update server: HELLO_PY_UPDATE_MANIFEST=https://…/latest.json (same format).
"""
import hashlib, io, json, os, platform, shutil, sys, tarfile, tempfile, time, urllib.request, zipfile
from pathlib import Path

REPO = "you/hello-py"
PUBLIC_KEY = ""  # shipcrate:public-key  (signed updates: the publisher's Ed25519 key, set by scripts/keygen.sh)
BINARY = "hello-py"
OPT_OUT = "HELLO_PY_NO_UPDATE_CHECK"
MANIFEST_ENV = "HELLO_PY_UPDATE_MANIFEST"
CHANNEL_ENV = "HELLO_PY_CHANNEL"
TOKEN = "hello-py"  # User-Agent and cache folder name
STABLE_MANIFEST = "https://github.com/you/hello-py/releases/latest/download/latest.json"  # the latest stable release (a product's own folder in a monorepo)
BETA_MANIFEST = "https://github.com/you/hello-py/releases/download/channel/beta.json"  # beta channel (HELLO_PY_CHANNEL=beta): every release, pre-releases included
# Your brand on the notice (optional). The template is used for normal updates; security, required and pulled-version
# notices keep fixed wording. Placeholders: {binary} {version} {current} {command} {page}.
NOTICE_TEMPLATE = ""  # e.g. "✨ {binary} {version} is out (you have {current}) · run {command}"
NOTICE_COLOR = ""     # "" | red | green | yellow | blue | magenta | cyan (off with NO_COLOR or without a terminal)
_COLORS = {"red": 31, "green": 32, "yellow": 33, "blue": 34, "magenta": 35, "cyan": 36}
DAY = 86400


def checks_allowed():
    return not os.environ.get(OPT_OUT) and not os.environ.get("CI") and sys.stderr.isatty() and sys.stdout.isatty()


def is_newer(a, b):
    """Semantic-versioning order: 1.10.0 > 1.9.3; 1.0.0 > 1.0.0-rc.1 > 1.0.0-beta.2 > 1.0.0-beta.1; v ignored."""
    def parse(s):
        s = s.strip().lstrip("v").split("+")[0]
        core, _, pre = s.partition("-")
        return [int(p) if p.isdigit() else 0 for p in core.split(".")], (pre.split(".") if pre else [])
    (x, xp), (y, yp) = parse(a), parse(b)
    n = max(len(x), len(y))
    x, y = x + [0] * (n - len(x)), y + [0] * (n - len(y))
    if x != y:
        return x > y
    if not xp or not yp:
        return bool(yp) and not xp          # a release beats its pre-releases
    for p, q in zip(xp, yp):
        if p == q:
            continue
        if p.isdigit() and q.isdigit():
            return int(p) > int(q)
        if p.isdigit() != q.isdigit():
            return not p.isdigit()          # numbers sort before words
        return p > q
    return len(xp) > len(yp)


def platform_key():
    s = sys.platform
    os_ = "macos" if s == "darwin" else "windows" if s.startswith("win") else "linux"
    m = platform.machine().lower()
    arch = "arm64" if m in ("arm64", "aarch64") else "x64" if m in ("x86_64", "amd64") else m
    return f"{os_}-{arch}"


def loopback_origin(url):
    """'http://127.0.0.1:8000/' for a loopback http URL (demos, local testing), else None. Never the network."""
    if not url.startswith("http://"):
        return None
    host = url[7:].split("/")[0]
    name = host.rsplit(":", 1)[0] if ":" in host and not host.endswith("]") else host
    return f"http://{host}/" if name in ("127.0.0.1", "localhost", "[::1]") else None


class Policy:
    """Where downloads may come from. The default manifest only allows this project's GitHub releases."""
    def __init__(self, manifest=None, url_prefix=None, allow_file=False):
        env = os.environ.get(MANIFEST_ENV, "")
        self.local = None
        if manifest is None and env.startswith("https://"):
            manifest, url_prefix = env, "https://"
        elif manifest is None and loopback_origin(env):
            manifest, url_prefix = env, loopback_origin(env)
            self.local = url_prefix
        beta = os.environ.get(CHANNEL_ENV) == "beta"
        self.manifest = manifest or (BETA_MANIFEST if beta
                                     else STABLE_MANIFEST)
        self.url_prefix = url_prefix or f"https://github.com/{REPO}/releases/download/"
        self.allow_file = allow_file  # tests only
        # Immutable releases: a release's latest.json may point ("live") to the editable copy on this repo's
        # shipcrate-channel branch. Only that exact place is followed, and only once.
        self.live_prefix = f"https://raw.githubusercontent.com/{REPO}/shipcrate-channel/" if url_prefix is None and not self.local else None

    def get(self, url, timeout=15):
        if not (url.startswith("https://") or (self.allow_file and url.startswith("file://"))
                or (self.local and url.startswith(self.local))):
            raise ValueError(f"refusing {url}")
        req = urllib.request.Request(url, headers={"User-Agent": f"{TOKEN}-update-check"})
        with urllib.request.urlopen(req, timeout=timeout) as r:  # noqa: S310 (scheme checked above)
            return r.read()


def clean(text, limit):
    """Strip control characters (terminal escape sequences) and cap length: messages come from the network."""
    text = str(text or "").replace("\n", " ").replace("\t", " ")
    return "".join(c for c in text if c.isprintable())[:limit]


def _announcement(a):
    if not isinstance(a, dict):
        return None
    url = str(a.get("url") or "")
    ann = {"id": clean(a.get("id"), 64), "level": clean(a.get("level"), 16), "message": clean(a.get("message"), 280),
           "url": clean(url, 300) if url.startswith("https://") else "", "below": clean(a.get("below"), 32)}
    return ann if ann["id"] and ann["message"] else None


# ---------- signed updates: Ed25519 verification (RFC 8032), standard library only ----------
_P = 2 ** 255 - 19
_L = 2 ** 252 + 27742317777372353535851937790883648493
_D = -121665 * pow(121666, _P - 2, _P) % _P
_I = pow(2, (_P - 1) // 4, _P)


def _xrecover(y, sign):
    x2 = (y * y - 1) * pow(_D * y * y + 1, _P - 2, _P) % _P
    if x2 == 0:
        return None if sign else 0
    x = pow(x2, (_P + 3) // 8, _P)
    if (x * x - x2) % _P:
        x = x * _I % _P
    if (x * x - x2) % _P:
        return None
    return _P - x if (x & 1) != sign else x


def _decode(b):
    y = int.from_bytes(b, "little") & ((1 << 255) - 1)
    if len(b) != 32 or y >= _P:
        return None
    x = _xrecover(y, b[31] >> 7)
    return None if x is None else (x, y, 1, x * y % _P)


def _add(p, q):
    a = (p[1] - p[0]) * (q[1] - q[0]) % _P
    b = (p[1] + p[0]) * (q[1] + q[0]) % _P
    c = 2 * _D * p[3] * q[3] % _P
    d = 2 * p[2] * q[2] % _P
    e, f, g, h = b - a, d - c, d + c, b + a
    return (e * f % _P, g * h % _P, f * g % _P, e * h % _P)


def _mul(s, p):
    q = (0, 1, 1, 0)
    while s:
        if s & 1:
            q = _add(q, p)
        p = _add(p, p)
        s >>= 1
    return q


def _encode(p):
    zi = pow(p[2], _P - 2, _P)
    x, y = p[0] * zi % _P, p[1] * zi % _P
    return (y | ((x & 1) << 255)).to_bytes(32, "little")


_B = _decode((4 * pow(5, _P - 2, _P) % _P).to_bytes(32, "little"))


def ed25519_verify(public, msg, sig):
    if len(public) != 32 or len(sig) != 64:
        return False
    a, r = _decode(public), _decode(sig[:32])
    s = int.from_bytes(sig[32:], "little")
    if a is None or r is None or s >= _L:
        return False
    k = int.from_bytes(hashlib.sha512(sig[:32] + public + msg).digest(), "little") % _L
    return _encode(_mul(s, _B)) == _encode(_add(r, _mul(k, a)))


def signature_ok(body, sig_b64, public_b64):
    import base64, binascii
    try:
        return ed25519_verify(base64.b64decode(public_b64), body, base64.b64decode(sig_b64.strip()))
    except (binascii.Error, ValueError):
        return False


def _signed_get(policy, url):
    """Fetch a manifest and, when signed updates are on, its signature; refuse anything unsigned or tampered."""
    body = policy.get(url)
    if PUBLIC_KEY:
        sig = policy.get(url + ".sig").decode("ascii", "replace")
        if not signature_ok(body, sig, PUBLIC_KEY):
            raise ValueError("the release manifest's signature is invalid")
    return body


def live_url(body, policy):
    """The editable manifest a release points to (immutable releases), if it's this repo's channel branch."""
    try:
        live = json.loads(body).get("live")
    except (ValueError, AttributeError):
        return None
    prefix = getattr(policy, "live_prefix", None)
    if isinstance(live, str) and prefix and live.startswith(prefix) and ".." not in live:
        return live
    return None


def _manifest_body(policy):
    body = _signed_get(policy, policy.manifest)
    live = live_url(body, policy)
    return _signed_get(policy, live) if live else body   # one hop only


def parse_manifest(body, key, policy):
    j = json.loads(body)
    asset = None
    for k in (key, key.split("-")[0], "any"):
        a = (j.get("assets") or {}).get(k)
        if not a:
            continue
        name, url, sha = a.get("name", ""), a.get("url", ""), a.get("sha256", "").lower()
        ok_url = url.startswith(policy.url_prefix) or (policy.allow_file and url.startswith("file://"))
        ok_sha = len(sha) == 64 and all(c in "0123456789abcdef" for c in sha)
        ok_name = name and "/" not in name and "\\" not in name and not name.startswith("..")
        if ok_url and ok_sha and ok_name:
            asset = {"name": name, "url": url, "sha256": sha}
        break
    notes = j.get("notes") or ""
    return {"version": str(j["version"]).lstrip("v"), "page": j.get("page") or f"https://github.com/{REPO}/releases",
            "notes": notes, "security": bool(j.get("security")) or "[security]" in notes.lower(), "asset": asset,
            "announcement": _announcement(j.get("announcement")),
            "min_version": clean(j["min_version"], 32).lstrip("v") if isinstance(j.get("min_version"), str) else "",
            "yanked": [clean(v, 32).lstrip("v") for v in (j.get("yanked") or []) if isinstance(v, str)],
            "rollout": _rollout_start(j),
            "rollout_days": max(0, min(365, int(j["rollout_days"]))) if isinstance(j.get("rollout_days"), (int, float)) else 0,
            "published": _parse_utc(j.get("published"))}


def _rollout_start(j):
    r = j.get("rollout")
    if isinstance(r, (int, float)):
        return max(0, min(100, int(r)))
    return 0 if isinstance(j.get("rollout_days"), (int, float)) and j["rollout_days"] > 0 else 100


def _parse_utc(s):
    """'2026-11-20T09:30:00Z' → seconds since 1970, or 0."""
    import calendar
    try:
        return calendar.timegm(time.strptime(str(s), "%Y-%m-%dT%H:%M:%SZ"))
    except (TypeError, ValueError):
        return 0


def effective_rollout(latest, at=None):
    """The rollout percent right now: fixed, or growing linearly to 100% over rollout_days."""
    start, days, pub = latest.get("rollout", 100), latest.get("rollout_days", 0), latest.get("published", 0)
    if not days or not pub:
        return start
    span = days * DAY
    done = min(max(0, (at if at is not None else time.time()) - pub), span)
    return min(100, int(start + (100 - start) * done // span))


def is_yanked(latest, current):
    return current.lstrip("v") in (latest.get("yanked") or [])


def is_required(latest, current):
    """Below the publisher's minimum version (scripts/min-version.sh): this copy must update."""
    m = latest.get("min_version") or ""
    return bool(m) and is_newer(m, current) and is_newer(latest["version"], current)


def offered_to(latest, current, bucket):
    """Yanked → always (if there's somewhere to go); required or security → always; otherwise by rollout bucket."""
    if is_yanked(latest, current):
        return latest["version"] != current.lstrip("v")
    return is_newer(latest["version"], current) and bool(
        latest.get("security") or is_required(latest, current) or bucket < effective_rollout(latest))


def rollout_bucket():
    """This copy's bucket, 0-99: random once, kept locally, never sent anywhere."""
    f = _cache_file().with_name("rollout-bucket")
    try:
        b = int(f.read_text().strip())
        if 0 <= b < 100:
            return b
    except (OSError, ValueError):
        pass
    import random
    b = random.SystemRandom().randrange(100)
    try:
        f.parent.mkdir(parents=True, exist_ok=True)
        f.write_text(str(b))
    except OSError:
        pass
    return b


def fetch_latest(policy=None):
    policy = policy or Policy()
    try:
        return parse_manifest(_manifest_body(policy), platform_key(), policy)
    except Exception:
        return None


def _cache_file():
    base = os.environ.get("XDG_CACHE_HOME") or os.environ.get("LOCALAPPDATA") or Path.home() / ".cache"
    return Path(base) / TOKEN / "update-check.json"


def is_homebrew():
    p = str(Path(sys.argv[0]).resolve())
    return any(s in p for s in ("/Cellar/", "/homebrew/", "/linuxbrew/"))


def _package_managed():
    return "site-packages" in __file__ or "dist-packages" in __file__


def _how():
    if is_homebrew():
        return f"brew upgrade {BINARY}"
    if _package_managed():
        return f"pipx upgrade {BINARY}  (or pip install -U {BINARY})"
    return f"{BINARY} upgrade"


def _latest_cached():
    """The manifest, fetched at most once a day. None when checks aren't allowed."""
    if not checks_allowed():
        return None
    f = _cache_file()
    try:
        cached = json.loads(f.read_text(encoding="utf-8"))
    except Exception:
        cached = {}
    if time.time() - cached.get("checked", 0) < DAY:
        return cached.get("latest")
    latest = fetch_latest()
    try:
        f.parent.mkdir(parents=True, exist_ok=True)
        f.write_text(json.dumps({"checked": time.time(), "latest": latest}), encoding="utf-8")
    except OSError:
        pass
    return latest


def check(current):
    """Cached daily check for interactive use. Returns the newer release (dict) or None."""
    latest = _latest_cached()
    return latest if latest and offered_to(latest, current, rollout_bucket()) else None


def announcement(current):
    """The publisher's announcement if it applies to this version and wasn't shown yet; marks it shown."""
    a = (_latest_cached() or {}).get("announcement")
    if not a or (a.get("below") and not is_newer(a["below"], current)):
        return None
    seen = _cache_file().with_name("announcement-seen")
    try:
        if seen.read_text(encoding="utf-8").strip() == a["id"]:
            return None
    except OSError:
        pass
    try:
        seen.write_text(a["id"], encoding="utf-8")
    except OSError:
        pass
    return a


def announcement_line(a):
    tag = {"security": "⚠️  SECURITY NOTICE", "warning": "⚠️  NOTICE"}.get(a["level"], "ℹ️ ")
    return f"{tag} {BINARY}: {a['message']}" + (f" · {a['url']}" if a["url"] else "")


def notice_line(latest, current):
    if is_yanked(latest, current):
        return (f"⚠️  {BINARY} {current} was pulled by its publisher. Run `{_how()}` to move to {latest['version']} · "
                f"{latest['page']}")
    if is_required(latest, current):
        return (f"⚠️  UPDATE REQUIRED: {BINARY} {current} is no longer supported (minimum {latest['min_version']}). "
                f"Run `{_how()}` to get {latest['version']} · {latest['page']}")
    if latest["security"]:
        return (f"⚠️  SECURITY UPDATE: {BINARY} {latest['version']} fixes a security issue (you have {current}). "
                f"Run `{_how()}` · {latest['page']}")
    if NOTICE_TEMPLATE:
        return fill_template(NOTICE_TEMPLATE, latest, current)
    return f"{BINARY} {latest['version']} is available (you have {current}) · `{_how()}` · what's new: {latest['page']}"


def fill_template(t, latest, current):
    import re as _re
    v = {"binary": BINARY, "version": latest["version"], "current": str(current), "command": f"`{_how()}`", "page": latest["page"]}
    return clean(_re.sub(r"\{(binary|version|current|command|page)\}", lambda m: v[m.group(1)], str(t)), 400)


def paint(text, urgent=False):
    c = _COLORS["red"] if urgent else _COLORS.get(NOTICE_COLOR)
    if not c or os.environ.get("NO_COLOR") or not sys.stderr.isatty():
        return text
    return f"\x1b[{c}m{text}\x1b[0m"


def theme(template=None, color=None):
    """Or edit NOTICE_TEMPLATE / NOTICE_COLOR above."""
    global NOTICE_TEMPLATE, NOTICE_COLOR
    if template is not None:
        NOTICE_TEMPLATE = str(template)
    if color is not None:
        if color and color not in _COLORS:
            raise ValueError("theme: color must be one of " + ", ".join(_COLORS))
        NOTICE_COLOR = color


def notify(current):
    latest = check(current)
    if latest:
        urgent = latest["security"] or is_required(latest, current) or is_yanked(latest, current)
        print("\n" + paint(notice_line(latest, current), urgent), file=sys.stderr)
    a = announcement(current)
    if a:
        print(announcement_line(a), file=sys.stderr)


def upgrade(current, rollback=False):
    """For single-file installs (install.sh / release archive). pip/pipx/Homebrew installs are told what to run."""
    if is_homebrew() or _package_managed():
        return f"Installed with a package manager: run `{_how()}`."
    return upgrade_at(Path(sys.argv[0]).resolve(), current, rollback, Policy())


def _member_ok(name, binary):
    """The program at the top of the archive, or one folder down (dist and others pack NAME-TARGET/NAME)."""
    parts = [p for p in name.split("/") if p not in ("", ".")]
    # (or in a bin/ folder: gh_2.6.0_macOS_arm64/bin/gh)
    # (or usr/bin: fastfetch-macos-universal/usr/bin/fastfetch)
    return parts[-1:] == [binary] and (len(parts) <= 2 or (len(parts) == 3 and parts[1] == "bin")
                                       or (len(parts) == 4 and parts[1:3] == ["usr", "bin"])) and ".." not in parts


def _payload(asset_name, data, binary):
    """The program's bytes from a .zip or tar archive (gz, xz…): exactly one regular file named like it, else None.
    A release file that isn't an archive is the program itself."""
    if asset_name.endswith(".pkg"):   # a Mac package (hugo): opened with pkgutil, no admin rights, nothing run
        import subprocess
        with tempfile.TemporaryDirectory() as d:
            ar = Path(d) / "a.pkg"
            ar.write_bytes(data)
            if subprocess.run(["pkgutil", "--expand-full", str(ar), str(Path(d) / "x")], capture_output=True).returncode:
                return None
            c = Path(d) / "x" / "Payload" / binary
            return c.read_bytes() if c.is_file() and not c.is_symlink() else None
    if asset_name.endswith(".gz") and not asset_name.endswith(".tar.gz"):
        import gzip   # one compressed program (tree-sitter-macos-arm64.gz)
        return gzip.decompress(data)
    if asset_name.endswith(".bz2") and not asset_name.endswith(".tar.bz2"):
        import bz2    # (restic_0.20.0_darwin_arm64.bz2)
        return bz2.decompress(data)
    if not asset_name.endswith((".tar.gz", ".tgz", ".tar.xz", ".zip")):
        return data
    if asset_name.endswith(".zip"):
        with zipfile.ZipFile(io.BytesIO(data)) as z:
            names = [n for n in z.namelist() if _member_ok(n, binary) and not n.endswith("/")]
            if not names:   # exactly one file in the archive: that's the program
                files = [n for n in z.namelist() if not n.endswith("/") and n.count("/") <= 1 and ".." not in n]
                names = files if len(files) == 1 else []
            return z.read(names[0]) if len(names) == 1 else None
    with tarfile.open(fileobj=io.BytesIO(data)) as t:
        ms = [m for m in t.getmembers() if _member_ok(m.name, binary) and m.isfile()]
        if not ms:   # exactly one file in the archive (named by version or commit): that's the program
            files = [m for m in t.getmembers() if m.isfile() and len([p for p in m.name.split("/") if p not in ("", ".")]) <= 2 and ".." not in m.name]
            ms = files if len(files) == 1 else []
        f = t.extractfile(ms[0]) if len(ms) == 1 else None
        return f.read() if f else None


def upgrade_at(exe, current, rollback, policy):
    exe = Path(exe)
    old = exe.with_name(f".{exe.name}.old")
    if rollback:
        if not old.exists():
            return "No previous version kept."
        os.replace(old, exe)
        return "Rolled back to the previous version."
    try:
        latest = parse_manifest(_manifest_body(policy), platform_key(), policy)
    except ValueError as e:
        return f"Refused: {e}."
    except Exception:
        return "Couldn't read the release manifest."
    # An explicit upgrade ignores staged rollout; a pulled (yanked) version may move back to an older good one.
    if not is_newer(latest["version"], current) and not (is_yanked(latest, current) and latest["version"] != current.lstrip("v")):
        return f"{BINARY} {current} is the latest version."
    a = latest["asset"]
    if not a:
        return f"Release {latest['version']} has no build for {platform_key()}."
    data = policy.get(a["url"], timeout=120)
    if hashlib.sha256(data).hexdigest() != a["sha256"]:
        return "Checksum mismatch: download rejected, nothing changed."
    payload = _payload(a["name"], data, exe.name)
    if payload is None:
        return "Couldn't unpack the release."
    staged = exe.with_name(f".{exe.name}.new")
    staged.write_bytes(payload)
    staged.chmod(0o755)
    if old.exists():
        old.unlink()
    os.replace(exe, old)          # keep the previous version for --rollback
    try:
        os.replace(staged, exe)   # atomic on the same filesystem
    except OSError:
        os.replace(old, exe)
        return "Swap failed; nothing changed."
    return f"Upgraded {BINARY} {current} → {latest['version']}. Undo with `{BINARY} upgrade --rollback`."

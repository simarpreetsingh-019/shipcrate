// Package update: update notice and `{{BINARY}} upgrade` for {{PRODUCT}} (from shipcrate). Standard library only.
//
// Privacy: at most once a day, one anonymous GET of the release manifest (latest.json on GitHub Releases).
// Nothing about the user or machine is sent; no telemetry. Off with {{ENV}}_NO_UPDATE_CHECK=1; never runs in CI
// or without a terminal.
//
// Put this file in your module (e.g. internal/update/update.go), then in main:
//
//	update.Notify(version)                       // one line on stderr when there's news; never blocks a pipe
//	if r := update.Check(version); r != nil {}   // or feed your own notification system
//	msg, err := update.Upgrade(version, false)   // `{{BINARY}} upgrade` (true = --rollback)
//
// Staged rollouts, pulled versions ("yanked"), required updates ("min_version"), announcements, signed manifests
// (Ed25519) and immutable releases ("live") are handled for you. Beta channel: {{ENV}}_CHANNEL=beta.
// A mirror or your own update server: {{ENV}}_UPDATE_MANIFEST=https://…/latest.json (same format).
package update

import (
	"archive/tar"
	"archive/zip"
	"bytes"
	"compress/bzip2"
	"compress/gzip"
	"crypto/ed25519"
	"crypto/rand"
	"crypto/sha256"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"math/big"
	"net/http"
	"os"
	"os/exec"
	"path"
	"path/filepath"
	"regexp"
	"runtime"
	"strconv"
	"strings"
	"time"
)

const (
	Repo        = "{{REPO}}"
	PublicKey   = "" // shipcrate:public-key  (signed updates: the publisher's Ed25519 key, set by scripts/keygen.sh)
	Binary      = "{{BINARY}}"
	NpmPackage  = "{{NPM_PACKAGE}}" // the npm package that delivers this program, if any (esbuild)
	optOut      = "{{ENV}}_NO_UPDATE_CHECK"
	manifestEnv = "{{ENV}}_UPDATE_MANIFEST"
	channelEnv  = "{{ENV}}_CHANNEL"
	token       = "{{TOKEN}}" // User-Agent and cache folder name
	stableURL   = "{{STABLE_MANIFEST}}" // the latest stable release (a product's own folder in a monorepo)
	betaURL     = "{{BETA_MANIFEST}}" // beta channel ({{ENV}}_CHANNEL=beta): every release, pre-releases included
	day         = 24 * time.Hour
)

// Your brand on the notice (optional): used for normal updates; security, required and pulled-version notices keep
// fixed wording. Placeholders: {binary} {version} {current} {command} {page}. Color: "" | red | green | yellow |
// blue | magenta | cyan (off with NO_COLOR or without a terminal).
var (
	NoticeTemplate = ""
	NoticeColor    = ""
)

// Announcement is a one-off message from the publisher (scripts/announce.sh). Display-only.
type Announcement struct {
	ID, Level, Message, URL, Below string
}

// Asset is the build for this machine.
type Asset struct{ Name, URL, SHA256 string }

// Latest is the parsed manifest.
type Latest struct {
	Version, Page, Notes, MinVersion string
	Security                         bool
	Asset                            *Asset
	Announcement                     *Announcement
	Yanked                           []string
	Rollout, RolloutDays             int
	Published                        int64
}

// Policy says where manifests and downloads may come from.
type Policy struct {
	Manifest, URLPrefix, LivePrefix string
	AllowFile                       bool // tests only
	Local                           string
}

var ctrl = regexp.MustCompile(`[\x00-\x1f\x7f-\x9f]`)

// Clean strips control characters (terminal escapes) and caps the length: text comes from the network.
func Clean(s string, n int) string {
	s = ctrl.ReplaceAllString(strings.NewReplacer("\n", " ", "\t", " ").Replace(s), "")
	if r := []rune(s); len(r) > n {
		return string(r[:n])
	}
	return s
}

// IsNewer: semantic-versioning order. 1.10.0 > 1.9.3; 1.0.0 > 1.0.0-rc.1 > 1.0.0-beta.2; a leading v is ignored.
func IsNewer(a, b string) bool {
	parse := func(s string) ([]int, []string) {
		s = strings.SplitN(strings.TrimPrefix(strings.TrimSpace(s), "v"), "+", 2)[0]
		core, pre, _ := strings.Cut(s, "-")
		var nums []int
		for _, p := range strings.Split(core, ".") {
			n, _ := strconv.Atoi(p)
			nums = append(nums, n)
		}
		var pr []string
		if pre != "" {
			pr = strings.Split(pre, ".")
		}
		return nums, pr
	}
	x, xp := parse(a)
	y, yp := parse(b)
	for i := 0; i < len(x) || i < len(y); i++ {
		var p, q int
		if i < len(x) {
			p = x[i]
		}
		if i < len(y) {
			q = y[i]
		}
		if p != q {
			return p > q
		}
	}
	if len(xp) == 0 || len(yp) == 0 {
		return len(yp) > 0 && len(xp) == 0
	}
	for i := 0; i < len(xp) && i < len(yp); i++ {
		p, q := xp[i], yp[i]
		if p == q {
			continue
		}
		pn, e1 := strconv.Atoi(p)
		qn, e2 := strconv.Atoi(q)
		if e1 == nil && e2 == nil {
			return pn > qn
		}
		if (e1 == nil) != (e2 == nil) {
			return e1 != nil
		}
		return p > q
	}
	return len(xp) > len(yp)
}

// PlatformKey is this machine's target, e.g. macos-arm64.
func PlatformKey() string {
	o := map[string]string{"darwin": "macos", "windows": "windows", "linux": "linux"}[runtime.GOOS]
	if o == "" {
		o = runtime.GOOS
	}
	a := map[string]string{"arm64": "arm64", "amd64": "x64"}[runtime.GOARCH]
	if a == "" {
		a = runtime.GOARCH
	}
	return o + "-" + a
}

var loopback = regexp.MustCompile(`^http://((127\.0\.0\.1|localhost|\[::1\])(:\d+)?)/`)

// DefaultPolicy: this project's GitHub releases, a mirror ({{ENV}}_UPDATE_MANIFEST=https://…), or a manifest on this
// machine (http://127.0.0.1…, demos and local testing). The beta channel reads beta.json.
func DefaultPolicy() Policy {
	env := os.Getenv(manifestEnv)
	if strings.HasPrefix(env, "https://") {
		return Policy{Manifest: env, URLPrefix: "https://"}
	}
	if m := loopback.FindStringSubmatch(env); m != nil {
		o := "http://" + m[1] + "/"
		return Policy{Manifest: env, URLPrefix: o, Local: o}
	}
	manifest := stableURL
	if os.Getenv(channelEnv) == "beta" {
		manifest = betaURL
	}
	return Policy{Manifest: manifest, URLPrefix: "https://github.com/" + Repo + "/releases/download/",
		LivePrefix: "https://raw.githubusercontent.com/" + Repo + "/shipcrate-channel/"}
}

func (p Policy) get(url string, timeout time.Duration) ([]byte, error) {
	if p.AllowFile && strings.HasPrefix(url, "file://") {
		return os.ReadFile(strings.TrimPrefix(url, "file://"))
	}
	if !strings.HasPrefix(url, "https://") && !(p.Local != "" && strings.HasPrefix(url, p.Local)) {
		return nil, fmt.Errorf("refusing %s", url)
	}
	req, _ := http.NewRequest("GET", url, nil)
	req.Header.Set("User-Agent", token+"-update-check")
	resp, err := (&http.Client{Timeout: timeout}).Do(req)
	if err != nil {
		return nil, err
	}
	defer resp.Body.Close()
	if resp.StatusCode/100 != 2 {
		return nil, fmt.Errorf("HTTP %d for %s", resp.StatusCode, url)
	}
	return io.ReadAll(io.LimitReader(resp.Body, 1<<30))
}

// SignatureOK verifies an Ed25519 signature (base64) with the publisher's key (base64).
func SignatureOK(body []byte, sigB64, pubB64 string) bool {
	pub, err1 := base64.StdEncoding.DecodeString(pubB64)
	sig, err2 := base64.StdEncoding.DecodeString(strings.TrimSpace(sigB64))
	return err1 == nil && err2 == nil && len(pub) == ed25519.PublicKeySize && ed25519.Verify(pub, body, sig)
}

func (p Policy) signedGet(url string) ([]byte, error) {
	body, err := p.get(url, 15*time.Second)
	if err != nil || PublicKey == "" {
		return body, err
	}
	sig, err := p.get(url+".sig", 15*time.Second)
	if err != nil || !SignatureOK(body, string(sig), PublicKey) {
		return nil, errors.New("the release manifest's signature is invalid")
	}
	return body, nil
}

// LiveURL: immutable releases point ("live") to the editable copy on this repo's shipcrate-channel branch.
// Only that exact place is followed (not with a mirror), and only once.
func LiveURL(body []byte, p Policy) string {
	var j struct{ Live string `json:"live"` }
	if json.Unmarshal(body, &j) != nil || p.LivePrefix == "" || !strings.HasPrefix(j.Live, p.LivePrefix) || strings.Contains(j.Live, "..") {
		return ""
	}
	return j.Live
}

func (p Policy) manifestBody() ([]byte, error) {
	body, err := p.signedGet(p.Manifest)
	if err != nil {
		return nil, err
	}
	if live := LiveURL(body, p); live != "" {
		return p.signedGet(live) // one hop only
	}
	return body, nil
}

// ParseManifest picks this machine's asset (os-arch, then os, then any) and checks where it comes from.
func ParseManifest(body []byte, key string, p Policy) (*Latest, error) {
	var j struct {
		Version, Page, Notes, Published string
		MinVersion                      string          `json:"min_version"`
		Security                        bool            `json:"security"`
		Assets                          map[string]struct{ Name, URL, Sha256 string } `json:"assets"`
		Announcement                    *struct{ ID, Level, Message, URL, Below string } `json:"announcement"`
		Yanked                          []string        `json:"yanked"`
		Rollout                         *float64        `json:"rollout"`
		RolloutDays                     float64         `json:"rollout_days"`
	}
	if err := json.Unmarshal(body, &j); err != nil || j.Version == "" {
		return nil, errors.New("bad manifest")
	}
	l := &Latest{Version: strings.TrimPrefix(j.Version, "v"), Page: j.Page, Notes: j.Notes,
		MinVersion: strings.TrimPrefix(Clean(j.MinVersion, 32), "v")}
	if l.Page == "" {
		l.Page = "https://github.com/" + Repo + "/releases"
	}
	l.Security = j.Security || strings.Contains(strings.ToLower(j.Notes), "[security]")
	hexsha := regexp.MustCompile(`^[0-9a-f]{64}$`)
	for _, k := range []string{key, strings.SplitN(key, "-", 2)[0], "any"} {
		a, ok := j.Assets[k]
		if !ok {
			continue
		}
		sha := strings.ToLower(a.Sha256)
		okURL := strings.HasPrefix(a.URL, p.URLPrefix) || (p.AllowFile && strings.HasPrefix(a.URL, "file://"))
		okName := a.Name != "" && !strings.ContainsAny(a.Name, `/\`) && !strings.HasPrefix(a.Name, "..")
		if okURL && hexsha.MatchString(sha) && okName {
			l.Asset = &Asset{Name: a.Name, URL: a.URL, SHA256: sha}
		}
		break
	}
	if a := j.Announcement; a != nil {
		ann := Announcement{ID: Clean(a.ID, 64), Level: Clean(a.Level, 16), Message: Clean(a.Message, 280), Below: Clean(a.Below, 32)}
		if strings.HasPrefix(a.URL, "https://") {
			ann.URL = Clean(a.URL, 300)
		}
		if ann.ID != "" && ann.Message != "" {
			l.Announcement = &ann
		}
	}
	for _, y := range j.Yanked {
		l.Yanked = append(l.Yanked, strings.TrimPrefix(Clean(y, 32), "v"))
	}
	l.RolloutDays = int(min(365, max(0, j.RolloutDays)))
	switch {
	case j.Rollout != nil:
		l.Rollout = int(min(100, max(0, *j.Rollout)))
	case l.RolloutDays > 0:
		l.Rollout = 0
	default:
		l.Rollout = 100
	}
	if t, err := time.Parse(time.RFC3339, j.Published); err == nil {
		l.Published = t.Unix()
	}
	return l, nil
}

// EffectiveRollout: the percent right now, fixed or growing to 100% over RolloutDays.
func (l *Latest) EffectiveRollout(at time.Time) int {
	if l.RolloutDays == 0 || l.Published == 0 {
		return l.Rollout
	}
	span := float64(l.RolloutDays) * day.Seconds()
	done := min(max(0, float64(at.Unix()-l.Published)), span)
	return min(100, l.Rollout+int(float64(100-l.Rollout)*done/span))
}

func (l *Latest) IsYanked(current string) bool {
	for _, y := range l.Yanked {
		if y == strings.TrimPrefix(current, "v") {
			return true
		}
	}
	return false
}

// IsRequired: this copy is older than the publisher's minimum version (scripts/min-version.sh).
func (l *Latest) IsRequired(current string) bool {
	return l.MinVersion != "" && IsNewer(l.MinVersion, current) && IsNewer(l.Version, current)
}

// OfferedTo: yanked → always (if there's somewhere to go); required or security → always; else by rollout bucket.
func (l *Latest) OfferedTo(current string, bucket int) bool {
	if l.IsYanked(current) {
		return l.Version != strings.TrimPrefix(current, "v")
	}
	return IsNewer(l.Version, current) && (l.Security || l.IsRequired(current) || bucket < l.EffectiveRollout(time.Now()))
}

func cacheDir() string {
	base := os.Getenv("XDG_CACHE_HOME")
	if base == "" {
		base = os.Getenv("LOCALAPPDATA")
	}
	if base == "" {
		h, _ := os.UserHomeDir()
		base = filepath.Join(h, ".cache")
	}
	return filepath.Join(base, token)
}

// RolloutBucket: this copy's bucket, 0-99, random once, kept locally, never sent anywhere.
func RolloutBucket() int {
	f := filepath.Join(cacheDir(), "rollout-bucket")
	if b, err := os.ReadFile(f); err == nil {
		if n, err := strconv.Atoi(strings.TrimSpace(string(b))); err == nil && n >= 0 && n < 100 {
			return n
		}
	}
	n, _ := rand.Int(rand.Reader, big.NewInt(100))
	_ = os.MkdirAll(cacheDir(), 0o755)
	_ = os.WriteFile(f, []byte(n.String()), 0o644)
	return int(n.Int64())
}

func isTerminal(f *os.File) bool {
	st, err := f.Stat()
	return err == nil && st.Mode()&os.ModeCharDevice != 0
}

func checksAllowed() bool {
	return os.Getenv(optOut) == "" && os.Getenv("CI") == "" && isTerminal(os.Stderr) && isTerminal(os.Stdout)
}

// latestCached: the manifest, fetched at most once a day. nil when checks aren't allowed.
func latestCached() *Latest {
	if !checksAllowed() {
		return nil
	}
	f := filepath.Join(cacheDir(), "update-check.json")
	var c struct {
		Checked int64
		Latest  *Latest
	}
	if b, err := os.ReadFile(f); err == nil && json.Unmarshal(b, &c) == nil && time.Since(time.Unix(c.Checked, 0)) < day {
		return c.Latest
	}
	p := DefaultPolicy()
	var l *Latest
	if body, err := p.manifestBody(); err == nil {
		l, _ = ParseManifest(body, PlatformKey(), p)
	}
	c.Checked, c.Latest = time.Now().Unix(), l
	if b, err := json.Marshal(c); err == nil {
		_ = os.MkdirAll(cacheDir(), 0o755)
		_ = os.WriteFile(f, b, 0o644)
	}
	return l
}

// Check: the newer release this copy should hear about, or nil (cached daily check).
func Check(current string) *Latest {
	if l := latestCached(); l != nil && l.OfferedTo(current, RolloutBucket()) {
		return l
	}
	return nil
}

// GetAnnouncement: the publisher's message if it applies to this version and wasn't shown yet; marks it shown.
func GetAnnouncement(current string) *Announcement {
	l := latestCached()
	if l == nil || l.Announcement == nil {
		return nil
	}
	a := l.Announcement
	if a.Below != "" && !IsNewer(a.Below, current) {
		return nil
	}
	seen := filepath.Join(cacheDir(), "announcement-seen")
	if b, _ := os.ReadFile(seen); strings.TrimSpace(string(b)) == a.ID {
		return nil
	}
	_ = os.WriteFile(seen, []byte(a.ID), 0o644)
	return a
}

func exePath() string {
	p, err := os.Executable()
	if err != nil {
		return ""
	}
	if r, err := filepath.EvalSymlinks(p); err == nil {
		return r
	}
	return p
}

// How: the command that updates this copy, for the way it was installed.
func How() string {
	e := filepath.ToSlash(exePath())
	switch {
	case strings.Contains(e, "/Cellar/") || strings.Contains(e, "/homebrew/") || strings.Contains(e, "/linuxbrew/"):
		return "brew upgrade " + Binary
	case strings.Contains(e, "/node_modules/"): // delivered by npm: npm owns it
		return "npm install -g " + NpmPackage + "@latest"
	case strings.Contains(e, "/pipx/venvs/") || strings.Contains(e, "/site-packages/") || fileExists(filepath.Join(filepath.Dir(filepath.Dir(exePath())), "pyvenv.cfg")):
		return "pipx upgrade " + Binary + "  (or pip install -U " + Binary + ")"
	case strings.Contains(e, "/go/bin/"):
		return "go install " + "github.com/" + Repo + "@latest"
	default:
		return Binary + " upgrade"
	}
}

// NoticeLine: the one-line notice for this release and this copy.
func NoticeLine(l *Latest, current string) string {
	how := How()
	switch {
	case l.IsYanked(current):
		return fmt.Sprintf("⚠️  %s %s was pulled by its publisher. Run `%s` to move to %s · %s", Binary, current, how, l.Version, l.Page)
	case l.IsRequired(current):
		return fmt.Sprintf("⚠️  UPDATE REQUIRED: %s %s is no longer supported (minimum %s). Run `%s` to get %s · %s", Binary, current, l.MinVersion, how, l.Version, l.Page)
	case l.Security:
		return fmt.Sprintf("⚠️  SECURITY UPDATE: %s %s fixes a security issue (you have %s). Run `%s` · %s", Binary, l.Version, current, how, l.Page)
	case NoticeTemplate != "":
		return FillTemplate(NoticeTemplate, l, current, how)
	}
	return fmt.Sprintf("%s %s is available (you have %s) · `%s` · what's new: %s", Binary, l.Version, current, how, l.Page)
}

func FillTemplate(t string, l *Latest, current, how string) string {
	return Clean(strings.NewReplacer("{binary}", Binary, "{version}", l.Version, "{current}", current,
		"{command}", "`"+how+"`", "{page}", l.Page).Replace(t), 400)
}

func paint(s string, urgent bool) string {
	code := map[string]int{"red": 31, "green": 32, "yellow": 33, "blue": 34, "magenta": 35, "cyan": 36}[NoticeColor]
	if urgent {
		code = 31
	}
	if code == 0 || os.Getenv("NO_COLOR") != "" || !isTerminal(os.Stderr) {
		return s
	}
	return fmt.Sprintf("\x1b[%dm%s\x1b[0m", code, s)
}

func AnnouncementLine(a *Announcement) string {
	tag := map[string]string{"security": "⚠️  SECURITY NOTICE", "warning": "⚠️  NOTICE"}[a.Level]
	if tag == "" {
		tag = "ℹ️ "
	}
	s := fmt.Sprintf("%s %s: %s", tag, Binary, a.Message)
	if a.URL != "" {
		s += " · " + a.URL
	}
	return s
}

// Notify prints the update notice and any new announcement on stderr. Silent in CI, pipes, or when opted out.
func Notify(current string) {
	if l := Check(current); l != nil {
		fmt.Fprintf(os.Stderr, "\n%s\n", paint(NoticeLine(l, current), l.Security || l.IsRequired(current) || l.IsYanked(current)))
	}
	if a := GetAnnouncement(current); a != nil {
		fmt.Fprintln(os.Stderr, AnnouncementLine(a))
	}
}

// Upgrade (`{{BINARY}} upgrade`): download, verify the checksum, swap, keep the previous copy for rollback.
func Upgrade(current string, rollback bool) (string, error) {
	if h := How(); h != Binary+" upgrade" {
		return "Installed with a package manager: run `" + h + "`.", nil
	}
	return UpgradeAt(exePath(), current, rollback, DefaultPolicy())
}

func UpgradeAt(exe, current string, rollback bool, p Policy) (string, error) {
	dir, file := filepath.Dir(exe), filepath.Base(exe)
	old := filepath.Join(dir, "."+file+".old")
	if rollback {
		if _, err := os.Stat(old); err != nil {
			return "No previous version kept.", nil
		}
		return "Rolled back to the previous version.", os.Rename(old, exe)
	}
	body, err := p.manifestBody()
	if err != nil {
		return "", err
	}
	l, err := ParseManifest(body, PlatformKey(), p)
	if err != nil {
		return "", err
	}
	if !IsNewer(l.Version, current) && !(l.IsYanked(current) && l.Version != strings.TrimPrefix(current, "v")) {
		return fmt.Sprintf("%s %s is the latest version.", Binary, current), nil
	}
	if l.Asset == nil {
		return "", fmt.Errorf("release %s has no build for %s", l.Version, PlatformKey())
	}
	data, err := p.get(l.Asset.URL, 10*time.Minute)
	if err != nil {
		return "", err
	}
	if sum := sha256.Sum256(data); hex.EncodeToString(sum[:]) != l.Asset.SHA256 {
		return "", errors.New("checksum mismatch: download rejected, nothing changed")
	}
	payload, err := Payload(l.Asset.Name, data, file)
	if err != nil {
		return "", err
	}
	staged := filepath.Join(dir, "."+file+".new")
	if err := os.WriteFile(staged, payload, 0o755); err != nil {
		return "", err
	}
	_ = os.Remove(old)
	if err := os.Rename(exe, old); err != nil {
		return "", err
	}
	if err := os.Rename(staged, exe); err != nil {
		_ = os.Rename(old, exe)
		return "", errors.New("swap failed; nothing changed")
	}
	return fmt.Sprintf("Upgraded %s %s → %s. Undo with `%s upgrade --rollback`.", Binary, current, l.Version, Binary), nil
}

// memberOK: the program at the top of the archive, or one folder down (NAME-TARGET/NAME); never deeper or upward.
func memberOK(name, binary string) bool {
	var parts []string
	for _, p := range strings.Split(path.Clean("/"+name), "/") {
		if p != "" {
			parts = append(parts, p)
		}
	}
	// (or in a bin/ folder: gh_2.6.0_macOS_arm64/bin/gh)
	// (or usr/bin: fastfetch-macos-universal/usr/bin/fastfetch)
	return len(parts) >= 1 && (len(parts) <= 2 || (len(parts) == 3 && parts[1] == "bin") || (len(parts) == 4 && parts[1] == "usr" && parts[2] == "bin")) && (binary == "*" || parts[len(parts)-1] == binary) && !strings.Contains(name, "..")
}

// Payload: the program's bytes from a .tar.gz, .tar.xz (via tar) or .zip; a file that isn't an archive is the program.
// Exactly one regular file named like it, else an error.
func Payload(assetName string, data []byte, binary string) ([]byte, error) {
	var found [][]byte
	switch {
	case strings.HasSuffix(assetName, ".zip"):
		z, err := zip.NewReader(bytes.NewReader(data), int64(len(data)))
		if err != nil {
			return nil, err
		}
		for _, f := range z.File {
			if f.Mode().IsRegular() && memberOK(f.Name, binary) {
				rc, err := f.Open()
				if err != nil {
					return nil, err
				}
				b, _ := io.ReadAll(rc)
				rc.Close()
				found = append(found, b)
			}
		}
	case strings.HasSuffix(assetName, ".tar.gz") || strings.HasSuffix(assetName, ".tgz"):
		gz, err := gzip.NewReader(bytes.NewReader(data))
		if err != nil {
			return nil, err
		}
		found, err = tarMembers(tar.NewReader(gz), binary)
		if err != nil {
			return nil, err
		}
	case strings.HasSuffix(assetName, ".pkg"): // a Mac package (hugo): opened with pkgutil, no admin rights, nothing run
		d, err := os.MkdirTemp("", token+"-pkg-")
		if err != nil {
			return nil, err
		}
		defer os.RemoveAll(d)
		ar := filepath.Join(d, assetName)
		if err := os.WriteFile(ar, data, 0o600); err != nil {
			return nil, err
		}
		if err := exec.Command("pkgutil", "--expand-full", ar, filepath.Join(d, "x")).Run(); err != nil {
			return nil, errors.New("couldn't open the .pkg")
		}
		c := filepath.Join(d, "x", "Payload", binary)
		if st, err := os.Lstat(c); err == nil && st.Mode().IsRegular() {
			b, _ := os.ReadFile(c)
			found = append(found, b)
		}
		if len(found) == 0 {
			return nil, errors.New("no " + binary + " in the .pkg")
		}
	case strings.HasSuffix(assetName, ".tar.xz"): // no xz in Go's standard library: let the system tar read it
		d, err := os.MkdirTemp("", token+"-xz-")
		if err != nil {
			return nil, err
		}
		defer os.RemoveAll(d)
		ar := filepath.Join(d, assetName)
		if err := os.WriteFile(ar, data, 0o600); err != nil {
			return nil, err
		}
		if err := exec.Command("tar", "-xf", ar, "-C", d).Run(); err != nil {
			return nil, errors.New("couldn't unpack the release")
		}
		for _, c := range []string{filepath.Join(d, binary)} {
			if st, err := os.Lstat(c); err == nil && st.Mode().IsRegular() {
				b, _ := os.ReadFile(c)
				found = append(found, b)
			}
		}
		if len(found) == 0 {
			ents, _ := os.ReadDir(d)
			for _, e := range ents {
				c := filepath.Join(d, e.Name(), binary)
				if st, err := os.Lstat(c); err == nil && e.IsDir() && st.Mode().IsRegular() {
					b, _ := os.ReadFile(c)
					found = append(found, b)
				}
			}
		}
	case strings.HasSuffix(assetName, ".bz2"): // one compressed program (restic_0.20.0_darwin_arm64.bz2)
		return io.ReadAll(bzip2.NewReader(bytes.NewReader(data)))
	case strings.HasSuffix(assetName, ".gz"): // one gzipped program (tree-sitter-macos-arm64.gz)
		g, err := gzip.NewReader(bytes.NewReader(data))
		if err != nil {
			return nil, err
		}
		defer g.Close()
		return io.ReadAll(g)
	default:
		return data, nil // the release file is the program itself
	}
	if len(found) == 0 && binary != "*" {
		return Payload(assetName, data, "*") // exactly one file in the archive (named by version or commit): the program
	}
	if len(found) != 1 {
		return nil, errors.New("couldn't unpack the release")
	}
	return found[0], nil
}


func tarMembers(t *tar.Reader, binary string) ([][]byte, error) {
	var found [][]byte
	for {
		h, err := t.Next()
		if err == io.EOF {
			return found, nil
		}
		if err != nil {
			return nil, err
		}
		if h.Typeflag == tar.TypeReg && memberOK(h.Name, binary) {
			b, err := io.ReadAll(io.LimitReader(t, 1<<30))
			if err != nil {
				return nil, err
			}
			found = append(found, b)
		}
	}
}

func fileExists(p string) bool { st, err := os.Stat(p); return err == nil && !st.IsDir() }

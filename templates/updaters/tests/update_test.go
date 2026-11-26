// Tests for the Go updater (shipped by shipcrate). Offline: fake releases on disk via file:// URLs.
package update

import (
	"archive/tar"
	"bytes"
	"compress/gzip"
	"crypto/sha256"
	"encoding/hex"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

func TestVersions(t *testing.T) {
	for _, c := range [][2]string{{"1.10.0", "1.9.9"}, {"v2.0.0", "1.99"}, {"1.0.0", "1.0.0-beta"}, {"1.10.0-beta.10", "1.10.0-beta.9"},
		{"1.10.0-rc.1", "1.10.0-beta.3"}, {"1.10.0", "1.10.0-rc.1"}, {"1.0.0-beta.1", "1.0.0-beta"}} {
		if !IsNewer(c[0], c[1]) || IsNewer(c[1], c[0]) {
			t.Errorf("%s should be newer than %s", c[0], c[1])
		}
	}
	if IsNewer("1.0.0", "1.0.0") {
		t.Error("same version isn't newer")
	}
}

func gh() Policy {
	return Policy{Manifest: "x", URLPrefix: "https://github.com/" + Repo + "/releases/download/", LivePrefix: "https://raw.githubusercontent.com/" + Repo + "/shipcrate-channel/"}
}

func TestManifestRules(t *testing.T) {
	good := "https://github.com/" + Repo + "/releases/download/v9.9.9/x.tar.gz"
	body := `{"version":"9.9.9","security":true,"assets":{"` + PlatformKey() + `":{"name":"x.tar.gz","url":"` + good + `","sha256":"` + strings.Repeat("a", 64) + `"}}}`
	l, err := ParseManifest([]byte(body), PlatformKey(), gh())
	if err != nil || l.Asset == nil || !l.Security {
		t.Fatalf("good manifest refused: %v %+v", err, l)
	}
	evil := strings.Replace(body, good, "https://evil.example/x.tar.gz", 1)
	if l, _ := ParseManifest([]byte(evil), PlatformKey(), gh()); l.Asset != nil {
		t.Error("accepted a download from another host")
	}
	l, _ = ParseManifest([]byte(`{"version":"1.2.0","rollout":25,"yanked":["1.3.0"]}`), "k", gh())
	if !l.OfferedTo("1.0.0", 10) || l.OfferedTo("1.0.0", 60) || !l.OfferedTo("1.3.0", 99) || !strings.Contains(NoticeLine(l, "1.3.0"), "pulled") {
		t.Error("rollout / yank rules")
	}
	req, _ := ParseManifest([]byte(`{"version":"2.0.0","rollout":0,"min_version":"v1.5.0"}`), "k", gh())
	if !req.OfferedTo("1.4.9", 99) || req.OfferedTo("1.5.0", 99) || !strings.Contains(NoticeLine(req, "1.4.9"), "UPDATE REQUIRED") {
		t.Error("required update")
	}
	ann, _ := ParseManifest([]byte(`{"version":"1","announcement":{"id":"a","level":"warning","message":"hi\u001b[31m","url":"javascript:x"}}`), "k", gh())
	if ann.Announcement == nil || ann.Announcement.Message != "hi[31m" || ann.Announcement.URL != "" {
		t.Errorf("announcement not cleaned: %+v", ann.Announcement)
	}
	timed, _ := ParseManifest([]byte(`{"version":"2.0.0","published":"2026-11-20T00:00:00Z","rollout_days":4}`), "k", gh())
	t0, _ := time.Parse(time.RFC3339, "2026-11-20T00:00:00Z")
	if timed.EffectiveRollout(t0) != 0 || timed.EffectiveRollout(t0.Add(48*time.Hour)) != 50 || timed.EffectiveRollout(t0.Add(240*time.Hour)) != 100 {
		t.Error("timed rollout")
	}
}

func TestSignaturesAndLive(t *testing.T) {
	pk, msg := "MsAhEo6wDmN12G+ny87AFJjVvz611LJ3tvW4QaLBGyo=", []byte(`{"version":"9.9.9","assets":{}}`)
	sig := "lQbyJHY1BoYikkMnQdtFJZijL+YVBpR9Mv0X7vvoOjdip0r88LEPjqV2V8S1MYjn2tvlca+mn5FoEh0zosxCCg=="
	if !SignatureOK(msg, sig, pk) || SignatureOK([]byte(`{"version":"9.9.8","assets":{}}`), sig, pk) || SignatureOK(msg, "AAAA", pk) {
		t.Error("Ed25519 signature checks")
	}
	p := gh()
	if LiveURL([]byte(`{"live":"`+p.LivePrefix+`latest.json"}`), p) == "" {
		t.Error("should follow this repo's channel branch")
	}
	for _, bad := range []string{"https://evil.example/x", strings.Replace(p.LivePrefix, "shipcrate-channel", "main", 1) + "x", p.LivePrefix + "../x"} {
		if LiveURL([]byte(`{"live":"`+bad+`"}`), p) != "" {
			t.Errorf("followed %s", bad)
		}
	}
}

func targz(t *testing.T, entries map[string]string) []byte {
	var buf bytes.Buffer
	gz := gzip.NewWriter(&buf)
	tw := tar.NewWriter(gz)
	for name, body := range entries {
		_ = tw.WriteHeader(&tar.Header{Name: name, Mode: 0o755, Size: int64(len(body)), Typeflag: tar.TypeReg})
		_, _ = tw.Write([]byte(body))
	}
	tw.Close()
	gz.Close()
	return buf.Bytes()
}

func TestPayloadLayouts(t *testing.T) {
	b := Binary
	for name, want := range map[string]string{b: "top", b + "-darwin-arm64/" + b: "nested"} {
		got, err := Payload("x.tar.gz", targz(t, map[string]string{name: want, "README.md": "r"}), b)
		if err != nil || string(got) != want {
			t.Errorf("%s: %v %q", name, err, got)
		}
	}
	if _, err := Payload("x.tar.gz", targz(t, map[string]string{"a/" + b: "1", "c/" + b: "2"}), b); err == nil {
		t.Error("two candidates must be refused")
	}
	if _, err := Payload("x.tar.gz", targz(t, map[string]string{"a/b/" + b: "deep"}), b); err == nil {
		t.Error("deeper than one folder must be refused")
	}
	if got, err := Payload("x.tar.gz", targz(t, map[string]string{"gh_2.6.0/bin/" + b: "inbin"}), b); err != nil || string(got) != "inbin" {
		t.Errorf("FOLDER/bin/NAME (cli/cli layout): %v %q", err, got)
	}
	if got, err := Payload("x.tar.gz", targz(t, map[string]string{"ff-macos/usr/bin/" + b: "usr"}), b); err != nil || string(got) != "usr" {
		t.Errorf("FOLDER/usr/bin/NAME (fastfetch layout): %v %q", err, got)
	}
	if got, _ := Payload(b+"-linux-amd64", []byte("raw"), b); string(got) != "raw" {
		t.Error("a file that isn't an archive is the program")
	}
}

func TestUpgradeEndToEnd(t *testing.T) {
	d := t.TempDir()
	exe := filepath.Join(d, Binary)
	_ = os.WriteFile(exe, []byte("old"), 0o755)
	ar := filepath.Join(d, "x.tar.gz")
	data := targz(t, map[string]string{Binary: "new"})
	_ = os.WriteFile(ar, data, 0o644)
	sum := sha256.Sum256(data)
	m := filepath.Join(d, "latest.json")
	write := func(sha string) {
		_ = os.WriteFile(m, []byte(`{"version":"9.9.9","page":"https://p","assets":{"`+PlatformKey()+`":{"name":"x.tar.gz","url":"file://`+ar+`","sha256":"`+sha+`"}}}`), 0o644)
	}
	p := Policy{Manifest: "file://" + m, URLPrefix: "https://github.com/", AllowFile: true}
	write(strings.Repeat("0", 64))
	if _, err := UpgradeAt(exe, "1.0.0", false, p); err == nil || !strings.Contains(err.Error(), "checksum") {
		t.Fatalf("tampered download accepted: %v", err)
	}
	write(hex.EncodeToString(sum[:]))
	if msg, err := UpgradeAt(exe, "1.0.0", false, p); err != nil || !strings.Contains(msg, "9.9.9") {
		t.Fatalf("upgrade: %v %s", err, msg)
	}
	if b, _ := os.ReadFile(exe); string(b) != "new" {
		t.Fatal("not swapped")
	}
	_, _ = UpgradeAt(exe, "9.9.9", true, p)
	if b, _ := os.ReadFile(exe); string(b) != "old" {
		t.Fatal("rollback didn't restore")
	}
}

func TestTheme(t *testing.T) {
	l, _ := ParseManifest([]byte(`{"version":"2.0.0","page":"https://p"}`), "k", gh())
	NoticeTemplate = "✨ {binary} {version} (you have {current})\x1b[31m"
	defer func() { NoticeTemplate = "" }()
	if s := NoticeLine(l, "1.0.0"); !strings.HasPrefix(s, "✨ ") || strings.Contains(s, "\x1b") {
		t.Errorf("template: %q", s)
	}
	sec, _ := ParseManifest([]byte(`{"version":"2.0.0","security":true}`), "k", gh())
	if !strings.Contains(NoticeLine(sec, "1.0.0"), "SECURITY UPDATE") {
		t.Error("security wording must stay fixed")
	}
}

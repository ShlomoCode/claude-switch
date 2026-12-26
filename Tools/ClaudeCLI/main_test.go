package main

import (
	"os"
	"os/exec"
	"path/filepath"
	"testing"
)

const a = "11111111-1111-1111-1111-111111111111"
const b = "22222222-2222-2222-2222-222222222222"
const org = "33333333-3333-3333-3333-333333333333"

func put(t *testing.T, path, value string) {
	t.Helper()
	if err := os.MkdirAll(filepath.Dir(path), 0700); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(path, []byte(value), 0700); err != nil {
		t.Fatal(err)
	}
}

func TestSwitchIsolatesLoginsAndSharesHistory(t *testing.T) {
	home := t.TempDir()
	desktop := filepath.Join(home, "Desktop")
	put(t, filepath.Join(home, ".claude.json"), `{"oauthAccount":{"accountUuid":"`+a+`","organizationUuid":"`+org+`"}}`)
	put(t, filepath.Join(home, ".claude/projects/repo/transcript"), "session")
	selectFor := func(user, organization string) string {
		put(t, filepath.Join(desktop, "config.json"), `{"lastKnownAccountUuid":"`+user+`","lastActiveOrgUuid":"`+organization+`"}`)
		path, err := selectConfig(home, desktop, []string{"auth", "login"})
		if err != nil {
			t.Fatal(err)
		}
		return path
	}
	if selectFor(a, org) != "" {
		t.Fatal("lost standard login")
	}
	next := selectFor(b, org)
	if next == "" || next == selectFor(b, a) {
		t.Fatal("same directory for distinct accounts or organizations")
	}
	if selectFor(a, org) != "" {
		t.Fatal("did not switch back")
	}
	data, err := os.ReadFile(filepath.Join(next, "projects/repo/transcript"))
	if err != nil || string(data) != "session" {
		t.Fatal("lost shared history")
	}
	put(t, filepath.Join(next, ".claude.json"), `{"oauthAccount":{"accountUuid":"`+a+`","organizationUuid":"`+org+`"}}`)
	selectFor(b, org)
	if _, err := selectConfig(home, desktop, []string{"-p", "prompt"}); err == nil {
		t.Fatal("accepted another account")
	}
}

func TestVersionSelectionSurvivesSwitch(t *testing.T) {
	home := t.TempDir()
	desktop := filepath.Join(home, "Desktop")
	for _, v := range []string{"2.1.99", "2.1.100"} {
		put(t, filepath.Join(desktop, "claude-code", v, "hash/claude.app/Contents/MacOS/claude"), "cli")
	}
	native := filepath.Join(home, ".local/share/claude/versions/2.1.98")
	put(t, native, "native")
	got, err := executable(home, desktop)
	if err != nil || got != filepath.Join(desktop, "claude-code/2.1.100/hash/claude.app/Contents/MacOS/claude") {
		t.Fatal(got, err)
	}
	got, err = executable(home, filepath.Join(home, "new"))
	if err != nil || got != native {
		t.Fatal(got, err)
	}
}

func TestNewHistoryAndPrivateSettingsSurviveNextLaunch(t *testing.T) {
	home := t.TempDir()
	dir := filepath.Join(home, "CLI")
	if err := sharedFiles(home, dir); err != nil {
		t.Fatal(err)
	}
	put(t, filepath.Join(dir, "history.jsonl"), "shared")
	path := filepath.Join(dir, "settings.json")
	if err := os.Remove(path); err != nil {
		t.Fatal(err)
	}
	put(t, path, "private")
	put(t, filepath.Join(home, ".claude/settings.json"), "standard")
	if err := sharedFiles(home, dir); err != nil {
		t.Fatal(err)
	}
	for path, want := range map[string]string{path: "private", filepath.Join(home, ".claude/history.jsonl"): "shared"} {
		data, err := os.ReadFile(path)
		if err != nil || string(data) != want {
			t.Fatal(path, err)
		}
	}
}

func TestProviderSelectionWithoutDesktop(t *testing.T) {
	home := t.TempDir()
	put(t, filepath.Join(home, ".local/share/claude/versions/2.1.0"), "#!/bin/sh\nprintf '%s' \"$1\"\n")
	for _, key := range []string{"CLAUDE_CODE_USE_ANTHROPIC_AWS", "CLAUDE_CODE_USE_ANTHROPIC_GOOGLE_CLOUD", "CLAUDE_CODE_USE_MANTLE"} {
		cmd := exec.Command(os.Args[0], "-test.run=^TestProviderProcess$")
		cmd.Env = []string{"HOME=" + home, key + "=1", "LAUNCH_CLI_HELPER=1"}
		if out, err := cmd.CombinedOutput(); err != nil || string(out) != "prompt" {
			t.Fatal(key, string(out), err)
		}
	}
}

func TestProviderProcess(t *testing.T) {
	if os.Getenv("LAUNCH_CLI_HELPER") != "1" {
		t.SkipNow()
	}
	os.Args = []string{"claude", "prompt"}
	main()
}

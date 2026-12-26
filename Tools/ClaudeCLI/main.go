package main

import (
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"regexp"
	"sort"
	"strconv"
	"strings"
	"syscall"
)

type account struct {
	User string `json:"accountUuid"`
	Org  string `json:"organizationUuid"`
}

var uuid = regexp.MustCompile(`(?i)^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$`)

func readJSON(path string, out any) error {
	data, err := os.ReadFile(path)
	if err != nil {
		return err
	}
	return json.Unmarshal(data, out)
}

func desktopAccount(desktop string) (account, error) {
	var settings struct {
		User     string `json:"lastKnownAccountUuid"`
		Org      string `json:"lastActiveOrgUuid"`
		PriorOrg string `json:"lastKnownOrgUuid"`
	}
	if err := readJSON(filepath.Join(desktop, "config.json"), &settings); err != nil {
		return account{}, err
	}
	if settings.Org == "" {
		settings.Org = settings.PriorOrg
	}
	if !uuid.MatchString(settings.User) || !uuid.MatchString(settings.Org) {
		return account{}, errors.New("לא ניתן לזהות את החשבון והארגון. יש להיכנס תחילה ל־‪Claude Desktop‬.")
	}
	return account{strings.ToLower(settings.User), strings.ToLower(settings.Org)}, nil
}

func login(path string) (account, error) {
	var state struct {
		Account account `json:"oauthAccount"`
	}
	err := readJSON(path, &state)
	if errors.Is(err, os.ErrNotExist) {
		return account{}, nil
	}
	return account{strings.ToLower(state.Account.User), strings.ToLower(state.Account.Org)}, err
}

func sharedFiles(home, dir string) error {
	if err := os.MkdirAll(dir, 0700); err != nil {
		return err
	}
	shared := filepath.Join(home, ".claude")
	directories := []string{"projects", "file-history", "skills", "commands", "rules", "hooks", "plugins", "mods", "output-styles", "agents", "tasks"}
	for _, name := range directories {
		if err := os.MkdirAll(filepath.Join(shared, name), 0700); err != nil {
			return err
		}
	}
	for _, name := range append(directories, "CLAUDE.md", "settings.json", "settings.local.json", "keybindings.json", "history.jsonl") {
		src, dst := filepath.Join(shared, name), filepath.Join(dir, name)
		if err := os.Symlink(src, dst); err != nil && !errors.Is(err, os.ErrExist) {
			return err
		}
	}
	return nil
}

func selectConfig(home, desktop string, args []string) (string, error) {
	want, err := desktopAccount(desktop)
	if err != nil {
		return "", err
	}
	dir := filepath.Join(home, "Library", "Application Support", "Claude Switch", "CLI", want.User, want.Org)
	local, err := login(filepath.Join(dir, ".claude.json"))
	if err != nil {
		return "", err
	}
	if local == (account{}) {
		standard, err := login(filepath.Join(home, ".claude.json"))
		if err == nil && standard == want {
			return "", nil
		}
	}
	if err := sharedFiles(home, dir); err != nil {
		return "", err
	}
	auth := len(args) > 0 && args[0] == "auth"
	if !auth && local == (account{}) && !(len(args) == 1 && (args[0] == "--version" || args[0] == "--help" || args[0] == "-v" || args[0] == "-h")) {
		return "", errors.New("נדרשת כניסה חד־פעמית לחשבון שנבחר ב־‪Claude Switch‬ באמצעות ‪claude auth login‬.")
	}
	if !auth && local != (account{}) && local != want {
		return "", errors.New("חשבון המסוף שונה מהחשבון שנבחר. יש להפעיל ‪claude auth login‬ ולהיכנס לחשבון הנכון.")
	}
	return dir, nil
}

func explicitConfig() bool {
	for _, key := range []string{"CLAUDE_CONFIG_DIR", "CLAUDE_CODE_OAUTH_TOKEN", "ANTHROPIC_API_KEY", "ANTHROPIC_AUTH_TOKEN", "ANTHROPIC_BASE_URL", "CLAUDE_CODE_USE_BEDROCK", "CLAUDE_CODE_USE_VERTEX", "CLAUDE_CODE_USE_FOUNDRY", "CLAUDE_CODE_USE_ANTHROPIC_AWS", "CLAUDE_CODE_USE_ANTHROPIC_GOOGLE_CLOUD", "CLAUDE_CODE_USE_MANTLE"} {
		if os.Getenv(key) != "" {
			return true
		}
	}
	return false
}

func executable(home, desktop string) (string, error) {
	type candidate struct {
		path    string
		version [3]int
	}
	var choices []candidate
	add := func(path, version string) {
		parts := strings.Split(version, ".")
		if len(parts) != 3 {
			return
		}
		c := candidate{path: path}
		for i, p := range parts {
			n, err := strconv.Atoi(p)
			if err != nil || n < 0 {
				return
			}
			c.version[i] = n
		}
		choices = append(choices, c)
	}
	root := filepath.Join(desktop, "claude-code")
	versions, _ := os.ReadDir(root)
	for _, version := range versions {
		if !version.IsDir() {
			continue
		}
		folder := filepath.Join(root, version.Name())
		builds, _ := os.ReadDir(folder)
		for _, build := range builds {
			if !build.IsDir() {
				continue
			}
			add(filepath.Join(folder, build.Name(), "claude.app", "Contents", "MacOS", "claude"), version.Name())
		}
	}
	native := filepath.Join(home, ".local", "share", "claude", "versions")
	installed, _ := os.ReadDir(native)
	for _, file := range installed {
		add(filepath.Join(native, file.Name()), file.Name())
	}
	sort.SliceStable(choices, func(i, j int) bool {
		for k, v := range choices[i].version {
			if w := choices[j].version[k]; v != w {
				return v > w
			}
		}
		return false
	})
	for _, c := range choices {
		if info, err := os.Stat(c.path); err == nil && info.Mode().IsRegular() && info.Mode().Perm()&0111 != 0 {
			return c.path, nil
		}
	}
	return "", errors.New("לא נמצאה התקנה של ‪Claude Code‬.")
}

func run() error {
	home, err := os.UserHomeDir()
	if err != nil {
		return err
	}
	link := filepath.Join(home, "Library", "Application Support", "Claude")
	desktop, err := filepath.EvalSymlinks(link)
	if err != nil && !explicitConfig() {
		return err
	}
	if err != nil {
		desktop = link
	}
	binary, err := executable(home, desktop)
	if err != nil {
		return err
	}
	if len(os.Args) == 2 && os.Args[1] == "--claude-switch-check-install" {
		return nil
	}
	if !explicitConfig() && desktop != link {
		dir, err := selectConfig(home, desktop, os.Args[1:])
		if err != nil {
			return err
		}
		if dir != "" {
			if err := os.Setenv("CLAUDE_CONFIG_DIR", dir); err != nil {
				return err
			}
		}
	}
	return syscall.Exec(binary, append([]string{binary}, os.Args[1:]...), os.Environ())
}

func main() {
	if err := run(); err != nil {
		fmt.Fprintln(os.Stderr, err)
		os.Exit(1)
	}
}

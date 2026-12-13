package main

import (
	"bytes"
	"encoding/json"
	"os"
	"path/filepath"
	"reflect"
	"testing"

	"github.com/syndtr/goleveldb/leveldb"
	"github.com/syndtr/goleveldb/leveldb/opt"
)

func fixtureDB(t *testing.T, dir string, data []byte) {
	t.Helper()
	db, err := leveldb.OpenFile(dir, nil)
	if err != nil {
		t.Fatal(err)
	}
	if data != nil {
		if err := db.Put([]byte(storageKey), data, nil); err != nil {
			t.Fatal(err)
		}
	}
	if err := db.Put([]byte("unrelated-key"), []byte("unchanged"), nil); err != nil {
		t.Fatal(err)
	}
	if err := db.Close(); err != nil {
		t.Fatal(err)
	}
}

func utf8Value(payload string) []byte { return append([]byte{1}, payload...) }

func stored(t *testing.T, dir string) slice {
	t.Helper()
	raw, err := inspect(dir)
	if err != nil {
		t.Fatal(err)
	}
	s, err := parseSlice(raw[storageKey], "value")
	if err != nil {
		t.Fatal(err)
	}
	return s
}

func TestRestoreKeepsOtherTargetState(t *testing.T) {
	base := t.TempDir()
	source, target := filepath.Join(base, "source"), filepath.Join(base, "target")
	sourceData := utf8Value(`{"value":{"pinnedOrder":["code:local_two","remote-not-copied","code:local_complete","code:local_one","code:local_two"],"sourceOnly":true}}`)
	fixtureDB(t, source, sourceData)
	oldTarget, err := parseSlice(utf8Value(`{"value":{"pinnedOrder":["cowork:keep-first","code:local_old","project:keep-second"],"homeProjectsPinnedOrder":["פרויקט 🌱"]},"timestamp":2000,"tabId":"target"}`), "value")
	if err != nil {
		t.Fatal(err)
	}
	oldTarget.encoding = 0
	targetData, err := oldTarget.encode(oldTarget.pins)
	if err != nil {
		t.Fatal(err)
	}
	fixtureDB(t, target, targetData)

	idsPath := filepath.Join(base, "ids.json")
	if err := os.WriteFile(idsPath, []byte(`["local_one","local_two"]`), 0600); err != nil {
		t.Fatal(err)
	}
	count, err := run([]string{"-from", source, "-to", target, "-ids", idsPath})
	if err != nil || count != 2 {
		t.Fatalf("restore = %d, %v", count, err)
	}
	updated := stored(t, target)
	want := []string{"cowork:keep-first", "code:local_two", "project:keep-second", "code:local_one"}
	if !reflect.DeepEqual(updated.pins, want) || updated.encoding != oldTarget.encoding {
		t.Fatalf("pins and encoding = %v, %d", updated.pins, updated.encoding)
	}
	if !bytes.Equal(updated.root["timestamp"], oldTarget.root["timestamp"]) || !bytes.Equal(updated.root["tabId"], oldTarget.root["tabId"]) ||
		!bytes.Equal(updated.value["homeProjectsPinnedOrder"], oldTarget.value["homeProjectsPinnedOrder"]) || updated.value["sourceOnly"] != nil {
		t.Fatal("changed unrelated per-profile fields")
	}
	if after, err := inspect(source); err != nil || !bytes.Equal(after[storageKey], sourceData) {
		t.Fatal("source was modified", err)
	}
	db, err := leveldb.OpenFile(target, &opt.Options{ReadOnly: true, ErrorIfMissing: true})
	if err != nil {
		t.Fatal(err)
	}
	unrelated, err := db.Get([]byte("unrelated-key"), nil)
	if err != nil || string(unrelated) != "unchanged" {
		t.Fatal("changed an unrelated storage key", err)
	}
	if err = db.Close(); err != nil {
		t.Fatal(err)
	}
	if count, err = restore(source, target, []string{"local_one", "local_two"}); err != nil || count != 0 {
		t.Fatalf("retry = %d, %v", count, err)
	}
}

func TestRestoreIntoMissingOrEmptyEnvelope(t *testing.T) {
	for _, tc := range []struct {
		name  string
		value []byte
	}{
		{"missing", nil},
		{"empty", utf8Value(`{}`)},
	} {
		t.Run(tc.name, func(t *testing.T) {
			base := t.TempDir()
			source, target := filepath.Join(base, "source"), filepath.Join(base, "target")
			fixtureDB(t, source, utf8Value(`{"value":{"pinnedOrder":["code:local_one"],"sourceOnly":true},"tabId":"source","timestamp":1}`))
			fixtureDB(t, target, tc.value)
			count, err := restore(source, target, []string{"local_one"})
			if err != nil || count != 1 {
				t.Fatalf("restore = %d, %v", count, err)
			}
			updated := stored(t, target)
			if !reflect.DeepEqual(updated.pins, []string{"code:local_one"}) || updated.value["sourceOnly"] != nil {
				t.Fatal("did not create a pin-only local slice")
			}
			if tc.value == nil {
				var stamp int64
				if json.Unmarshal(updated.root["timestamp"], &stamp) != nil || stamp <= 1 || string(updated.root["tabId"]) != `""` {
					t.Fatal("new local slice has invalid envelope fields")
				}
			}
		})
	}
}

func TestRestoreUpdatesTheStoreHydratedOnStartup(t *testing.T) {
	base := t.TempDir()
	source, target := filepath.Join(base, "source"), filepath.Join(base, "target")
	key := []byte("_https://claude.ai\x00\x01dframe-store")
	fixtureDB(t, source, utf8Value(`{"value":{"pinnedOrder":["code:local_one"]}}`))
	fixtureDB(t, target, utf8Value(`{"value":{"pinnedOrder":["code:local_one"]}}`))
	for _, dir := range []string{source, target} {
		mainDB, err := leveldb.OpenFile(dir, nil)
		if err != nil {
			t.Fatal(err)
		}
		if err := mainDB.Put(key, utf8Value(`{"state":{"pinnedOrder":[],"homeProjectsPinnedOrder":["keep"]},"version":1}`), nil); err != nil {
			t.Fatal(err)
		}
		if err := mainDB.Close(); err != nil {
			t.Fatal(err)
		}
	}

	count, err := restore(source, target, []string{"local_one"})
	if err != nil || count != 1 {
		t.Fatalf("restore = %d, %v", count, err)
	}
	db, err := leveldb.OpenFile(target, &opt.Options{ReadOnly: true, ErrorIfMissing: true})
	if err != nil {
		t.Fatal(err)
	}
	defer db.Close()
	raw, err := db.Get(key, nil)
	if err != nil {
		t.Fatal(err)
	}
	var hydrated struct {
		State struct {
			PinnedOrder, HomeProjectsPinnedOrder []string
		}
		Version int
	}
	if err := json.Unmarshal(raw[1:], &hydrated); err != nil {
		t.Fatal(err)
	}
	if !reflect.DeepEqual(hydrated.State.PinnedOrder, []string{"code:local_one"}) ||
		!reflect.DeepEqual(hydrated.State.HomeProjectsPinnedOrder, []string{"keep"}) || hydrated.Version != 1 {
		t.Fatalf("unexpected startup state: %+v", hydrated)
	}
}

func TestNoEligiblePinsLeavesTargetAlone(t *testing.T) {
	base := t.TempDir()
	source, target := filepath.Join(base, "source"), filepath.Join(base, "target")
	fixtureDB(t, source, utf8Value(`{"value":{"pinnedOrder":["code:local_not_transferred"]}}`))
	if count, err := restore(source, target, []string{"local_other"}); err != nil || count != 0 {
		t.Fatalf("ineligible restore = %d, %v", count, err)
	}
	if _, err := os.Stat(target); !os.IsNotExist(err) {
		t.Fatal("opened the target despite having no eligible pins")
	}
}

func TestRejectsAliasedTarget(t *testing.T) {
	base := t.TempDir()
	source, alias := filepath.Join(base, "source"), filepath.Join(base, "alias")
	fixtureDB(t, source, utf8Value(`{"value":{"pinnedOrder":["code:local_one"]}}`))
	if err := os.Symlink(source, alias); err != nil {
		t.Fatal(err)
	}
	if _, err := restore(source, alias, []string{"local_one"}); err == nil {
		t.Fatal("accepted a target that aliases the source")
	}
}

func TestCreatesFirstStageDatabaseOnlyInEmptyDirectory(t *testing.T) {
	base := t.TempDir()
	source := filepath.Join(base, "source")
	fixtureDB(t, source, utf8Value(`{"value":{"pinnedOrder":["code:local_one"]}}`))

	empty := filepath.Join(base, "empty")
	if err := os.Mkdir(empty, 0700); err != nil {
		t.Fatal(err)
	}
	if count, err := restore(source, empty, []string{"local_one"}); err != nil || count != 1 {
		t.Fatalf("first transfer = %d, %v", count, err)
	}
	if updated := stored(t, empty); !reflect.DeepEqual(updated.pins, []string{"code:local_one"}) {
		t.Fatalf("first staged database pins = %v", updated.pins)
	}

	broken := filepath.Join(base, "broken")
	if err := os.Mkdir(broken, 0700); err != nil {
		t.Fatal(err)
	}
	file := filepath.Join(broken, "unexpected")
	if err := os.WriteFile(file, []byte("keep"), 0600); err != nil {
		t.Fatal(err)
	}
	if _, err := restore(source, broken, []string{"local_one"}); err == nil {
		t.Fatal("created a database in a nonempty directory without CURRENT")
	}
	entries, err := os.ReadDir(broken)
	if err != nil || len(entries) != 1 || entries[0].Name() != "unexpected" {
		t.Fatalf("altered the incomplete stage: %v, %v", entries, err)
	}
}

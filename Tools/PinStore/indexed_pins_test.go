package main

import (
	"bytes"
	"os"
	"testing"

	"github.com/syndtr/goleveldb/leveldb"
	"github.com/syndtr/goleveldb/leveldb/comparer"
	"github.com/syndtr/goleveldb/leveldb/opt"
)

type chromiumTestComparator struct{ comparer.Comparer }

func (chromiumTestComparator) Name() string { return "idb_cmp1" }

func TestIndexedPinsCreatesNativeSidebarMembership(t *testing.T) {
	dir := t.TempDir()
	options := &opt.Options{Comparer: chromiumTestComparator{comparer.DefaultComparer}}
	db, err := leveldb.OpenFile(dir, options)
	if err != nil {
		t.Fatal(err)
	}
	var batch leveldb.Batch
	batch.Put(append([]byte{0, 0, 0, 0, 201, 0, 12}, idbString("keyval-store")...), []byte{1})
	batch.Put([]byte{0, 1, 0, 0, 50, 1, 0}, idbString("keyval"))
	batch.Put([]byte{0, 1, 0, 0, 50, 1, 4}, []byte{126})
	batch.Put([]byte("unrelated"), []byte("keep"))
	if err := db.Write(&batch, &opt.WriteOptions{Sync: true}); err != nil {
		t.Fatal(err)
	}
	if err := db.Close(); err != nil {
		t.Fatal(err)
	}

	changed, err := updateIndexedPins(dir, []string{"local_old", "local_other"}, nil)
	if err != nil || !changed {
		t.Fatalf("initial update = %v, %v", changed, err)
	}
	pins := []string{"local_new"}
	owned := map[string]bool{"local_old": true, "local_new": true}
	changed, err = updateIndexedPins(dir, pins, owned)
	if err != nil || !changed {
		t.Fatalf("update = %v, %v", changed, err)
	}
	changed, err = updateIndexedPins(dir, pins, owned)
	if err != nil || changed {
		t.Fatalf("retry = %v, %v", changed, err)
	}
	db, err = leveldb.OpenFile(dir, &opt.Options{ReadOnly: true, Comparer: options.Comparer})
	if err != nil {
		t.Fatal(err)
	}
	defer db.Close()
	key := append([]byte{0, 1, 1, 1, 1, 35}, codeStarName...)
	value, err := db.Get(key, nil)
	if err != nil || !bytes.Contains(value, []byte(`"starredIds":["local_new","local_other"]`)) {
		t.Fatalf("saved sidebar entry = %q, %v", value, err)
	}
	version, err := db.Get([]byte{0, 1, 0, 0, 50, 1, 4}, nil)
	if err != nil || !bytes.Equal(version, []byte{128}) {
		t.Fatalf("object store version = %v, %v", version, err)
	}
	key[3] = 2
	if version, err := db.Get(key, nil); err != nil || !bytes.Equal(version, []byte{128}) {
		t.Fatalf("existence version = %v, %v", version, err)
	}
	if value, err := db.Get([]byte("unrelated"), nil); err != nil || string(value) != "keep" {
		t.Fatalf("unrelated value = %q, %v", value, err)
	}
}

func TestJournalBatchCrossesBlockBoundary(t *testing.T) {
	input := bytes.Repeat([]byte{0xab}, 120)
	prefix := bytes.Repeat([]byte{0x42}, 32750)
	framed := append(frameJournalBatch(prefix, 0), frameJournalBatch(input, 32757)...)
	file := t.TempDir() + "/test.log"
	if err := os.WriteFile(file, framed, 0600); err != nil {
		t.Fatal(err)
	}
	var records [][]byte
	if err := journalRecords(file, func(data []byte) error {
		records = append(records, data)
		return nil
	}); err != nil || len(records) != 2 || !bytes.Equal(records[0], prefix) || !bytes.Equal(records[1], input) {
		t.Fatalf("journal failed to read back two complete records: %v", err)
	}
}

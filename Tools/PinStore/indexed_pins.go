package main

import (
	"bytes"
	"encoding/binary"
	"encoding/json"
	"errors"
	"fmt"
	"hash/crc32"
	"io"
	"os"
	"path/filepath"
	"slices"
	"strconv"
	"strings"
	"time"
	"unicode/utf16"

	"github.com/syndtr/goleveldb/leveldb/journal"
	"github.com/syndtr/goleveldb/leveldb/opt"
	"github.com/syndtr/goleveldb/leveldb/storage"
	"github.com/syndtr/goleveldb/leveldb/table"
)

var codeStarName = idbString("store:pin-state:dframe-starred-code")
var v8StringHeader = []byte("\xff\x15\xfe\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\xff\x10\x22")
var errUninitializedSidebar = errors.New("Chromium sidebar database has not been initialized")

func idbString(value string) []byte {
	var out []byte
	for _, c := range utf16.Encode([]rune(value)) {
		out = binary.BigEndian.AppendUint16(out, c)
	}
	return out
}

func updateIndexedPins(dir string, pins []string, owned map[string]bool) (bool, error) {
	values, err := readIndexedEntries(dir)
	if err != nil {
		return false, err
	}
	dbName := append([]byte{byte(len("keyval-store"))}, idbString("keyval-store")...)
	var database byte
	for key, value := range values {
		if bytes.HasPrefix([]byte(key), []byte{0, 0, 0, 0, 201}) &&
			bytes.HasSuffix([]byte(key), dbName) && len(value.data) == 1 && !value.deleted {
			if database != 0 && database != value.data[0] {
				return false, errors.New("ambiguous Chromium sidebar database")
			}
			database = value.data[0]
		}
	}
	if database == 0 {
		return false, errUninitializedSidebar
	}
	var store byte
	for key, value := range values {
		key := []byte(key)
		if len(key) == 7 && key[0] == 0 && key[1] == database && key[2] == 0 && key[3] == 0 &&
			key[4] == 50 && key[5] != 0 && key[6] == 0 && !value.deleted && bytes.Equal(value.data, idbString("keyval")) {
			if store != 0 {
				return false, errors.New("ambiguous Chromium pin store")
			}
			store = key[5]
		}
	}
	if store == 0 {
		return false, errUninitializedSidebar
	}
	counterKey := []byte{0, database, 0, 0, 50, store, 4}
	dataKey := append([]byte{0, database, store, 1, 1, byte(len(codeStarName) / 2)}, codeStarName...)
	existsKey := bytes.Clone(dataKey)
	existsKey[3] = 2
	counter := values[string(counterKey)].data
	previous := values[string(dataKey)].data
	if len(counter) == 0 || len(counter) > 7 {
		return false, errors.New("invalid Chromium pin store version")
	}
	var padded [8]byte
	copy(padded[:], counter)
	nextVersion := binary.LittleEndian.Uint64(padded[:]) + 1

	var state = map[string]json.RawMessage{}
	envelope := map[string]json.RawMessage{"version": json.RawMessage("0")}
	var current []string
	if previous != nil {
		_, size := binary.Uvarint(previous)
		if size <= 0 || !bytes.HasPrefix(previous[size:], v8StringHeader) {
			return false, errors.New("unrecognized Chromium pin format")
		}
		encoded := previous[size+len(v8StringHeader):]
		length, prefix := binary.Uvarint(encoded)
		if prefix <= 0 || length != uint64(len(encoded)-prefix) ||
			json.Unmarshal(encoded[prefix:], &envelope) != nil || envelope == nil ||
			json.Unmarshal(envelope["state"], &state) != nil || state == nil ||
			json.Unmarshal(state["starredIds"], &current) != nil {
			return false, errors.New("invalid Chromium pin state")
		}
	}
	updated := replaceLocalEntries(current, pins, "local_", owned)
	if slices.Equal(current, updated) {
		return false, nil
	}
	state["starredIds"], err = json.Marshal(updated)
	if err != nil {
		return false, err
	}
	envelope["state"], err = json.Marshal(state)
	if err != nil {
		return false, err
	}
	envelope["updatedAt"], err = json.Marshal(time.Now().UnixMilli())
	if err != nil {
		return false, err
	}
	jsonBytes, err := json.Marshal(envelope)
	if err != nil {
		return false, err
	}
	version := binary.AppendUvarint(nil, nextVersion)
	data := append(bytes.Clone(version), v8StringHeader...)
	data = binary.AppendUvarint(data, uint64(len(jsonBytes)))
	data = append(data, jsonBytes...)
	counter = binary.LittleEndian.AppendUint64(nil, nextVersion)
	for counter[len(counter)-1] == 0 {
		counter = counter[:len(counter)-1]
	}
	return true, appendChromiumBatch(dir, [][2][]byte{{counterKey, counter}, {dataKey, data}, {existsKey, counter}})
}

func journalRecords(path string, visit func([]byte) error) error {
	file, err := os.Open(path)
	if err != nil {
		return err
	}
	defer file.Close()
	reader := journal.NewReader(file, nil, true, true)
	for {
		record, err := reader.Next()
		if errors.Is(err, io.EOF) {
			return nil
		}
		if err != nil {
			return err
		}
		data, err := io.ReadAll(record)
		if err != nil {
			return err
		}
		if err = visit(data); err != nil {
			return err
		}
	}
}

func manifestSequence(record []byte, tables map[uint64]bool) (uint64, error) {
	r := bytes.NewReader(record)
	var sequence uint64
	for r.Len() != 0 {
		tag, err := binary.ReadUvarint(r)
		if err != nil {
			return 0, err
		}
		var numbers, strings int
		switch tag {
		case 1:
			strings = 1
		case 2, 3, 4, 9:
			numbers = 1
		case 5:
			numbers, strings = 1, 1
		case 6:
			numbers = 2
		case 7:
			numbers, strings = 3, 2
		default:
			return 0, errors.New("unrecognized Chromium manifest")
		}
		for i := 0; i < numbers; i++ {
			value, err := binary.ReadUvarint(r)
			if err != nil {
				return 0, err
			}
			if tag == 4 {
				sequence = value
			}
			if tables != nil && i == 1 {
				if tag == 7 {
					tables[value] = true
				}
				if tag == 6 {
					delete(tables, value)
				}
			}
		}
		for i := 0; i < strings; i++ {
			length, err := binary.ReadUvarint(r)
			if err != nil || length > uint64(r.Len()) {
				return 0, errors.New("invalid Chromium manifest")
			}
			if _, err = r.Seek(int64(length), io.SeekCurrent); err != nil {
				return 0, err
			}
		}
	}
	return sequence, nil
}

func appendChromiumBatch(dir string, pairs [][2][]byte) error {
	current, err := os.ReadFile(filepath.Join(dir, "CURRENT"))
	if err != nil {
		return err
	}
	name := strings.TrimSpace(string(current))
	if !strings.HasPrefix(name, "MANIFEST-") || filepath.Base(name) != name {
		return errors.New("invalid Chromium manifest path")
	}
	var sequence uint64
	if err := journalRecords(filepath.Join(dir, name), func(record []byte) error {
		value, err := manifestSequence(record, nil)
		sequence = max(sequence, value)
		return err
	}); err != nil {
		return err
	}
	logs, err := filepath.Glob(filepath.Join(dir, "*.log"))
	if err != nil || len(logs) != 1 {
		return errors.New("expected one active Chromium journal")
	}
	if err := journalRecords(logs[0], func(batch []byte) error {
		if len(batch) < 12 {
			return errors.New("truncated Chromium batch")
		}
		sequence = max(sequence, binary.LittleEndian.Uint64(batch)+uint64(binary.LittleEndian.Uint32(batch[8:])))
		return nil
	}); err != nil {
		return err
	}

	batch := binary.LittleEndian.AppendUint64(nil, sequence+1)
	batch = binary.LittleEndian.AppendUint32(batch, uint32(len(pairs)))
	for _, pair := range pairs {
		batch = append(batch, 1)
		for _, item := range pair {
			batch = binary.AppendUvarint(batch, uint64(len(item)))
			batch = append(batch, item...)
		}
	}
	file, err := os.OpenFile(logs[0], os.O_WRONLY|os.O_APPEND, 0)
	if err != nil {
		return err
	}
	defer file.Close()
	stat, err := file.Stat()
	if err != nil {
		return err
	}
	if _, err := file.Write(frameJournalBatch(batch, int(stat.Size()%32768))); err != nil {
		return err
	}
	return file.Sync()
}

func frameJournalBatch(batch []byte, offset int) []byte {
	const block, header = 32768, 7
	table := crc32.MakeTable(crc32.Castagnoli)
	var framed []byte
	first := true
	for len(batch) > 0 {
		if block-offset < header {
			framed = append(framed, make([]byte, block-offset)...)
			offset = 0
		}
		length := min(len(batch), block-offset-header)
		last := length == len(batch)
		kind := byte(3)
		if first && last {
			kind = 1
		} else if first {
			kind = 2
		} else if last {
			kind = 4
		}
		checksum := crc32.Update(crc32.Checksum([]byte{kind}, table), table, batch[:length])
		framed = binary.LittleEndian.AppendUint32(framed, ((checksum>>15)|(checksum<<17))+0xa282ead8)
		framed = binary.LittleEndian.AppendUint16(framed, uint16(length))
		framed = append(framed, kind)
		framed = append(framed, batch[:length]...)
		batch = batch[length:]
		offset = 0
		first = false
	}
	return framed
}

type indexedEntry struct {
	data     []byte
	sequence uint64
	deleted  bool
}

// Iterate the physical blocks and merge by sequence. The LevelDB user-key
// iterator would apply a bytewise ordering to Chromium's typed keys.
func readIndexedEntries(dir string) (map[string]indexedEntry, error) {
	current, err := os.ReadFile(filepath.Join(dir, "CURRENT"))
	if err != nil {
		return nil, err
	}
	name := strings.TrimSpace(string(current))
	if !strings.HasPrefix(name, "MANIFEST-") || filepath.Base(name) != name {
		return nil, errors.New("invalid Chromium manifest path")
	}
	tables := map[uint64]bool{}
	if err := journalRecords(filepath.Join(dir, name), func(data []byte) error {
		_, err := manifestSequence(data, tables)
		return err
	}); err != nil {
		return nil, err
	}
	values := map[string]indexedEntry{}
	keep := func(key, data []byte, sequence uint64, deleted bool) {
		metadata := len(key) >= 5 && key[0] == 0 && key[2] == 0 && key[3] == 0 && (key[4] == 50 || key[4] == 201)
		if !metadata && !bytes.HasSuffix(key, codeStarName) {
			return
		}
		if old, ok := values[string(key)]; ok && old.sequence > sequence {
			return
		}
		entry := indexedEntry{sequence: sequence, deleted: deleted}
		if !deleted {
			entry.data = bytes.Clone(data)
		}
		values[string(key)] = entry
	}
	for number := range tables {
		if err := scanIndexedTable(dir, number, keep); err != nil {
			return nil, err
		}
	}
	logs, err := filepath.Glob(filepath.Join(dir, "*.log"))
	if err != nil || len(logs) != 1 {
		return nil, errors.New("expected one active Chromium journal")
	}
	if err := journalRecords(logs[0], func(batch []byte) error {
		if len(batch) < 12 {
			return errors.New("truncated Chromium batch")
		}
		sequence := binary.LittleEndian.Uint64(batch)
		count := binary.LittleEndian.Uint32(batch[8:])
		input := bytes.NewReader(batch[12:])
		readBytes := func() ([]byte, error) {
			length, err := binary.ReadUvarint(input)
			if err != nil || length > uint64(input.Len()) {
				return nil, errors.New("invalid Chromium batch length")
			}
			data := make([]byte, length)
			_, err = io.ReadFull(input, data)
			return data, err
		}
		for index := uint32(0); index < count; index++ {
			kind, err := input.ReadByte()
			if err != nil || kind > 1 {
				return errors.New("invalid Chromium batch kind")
			}
			key, err := readBytes()
			if err != nil {
				return err
			}
			var data []byte
			if kind == 1 {
				data, err = readBytes()
				if err != nil {
					return err
				}
			}
			keep(key, data, sequence+uint64(index), kind == 0)
		}
		if input.Len() != 0 {
			return errors.New("unexpected trailing Chromium batch bytes")
		}
		return nil
	}); err != nil {
		return nil, err
	}
	return values, nil
}

func scanIndexedTable(dir string, number uint64, keep func([]byte, []byte, uint64, bool)) error {
	path := filepath.Join(dir, fmt.Sprintf("%06d.ldb", number))
	file, err := os.Open(path)
	if errors.Is(err, os.ErrNotExist) {
		file, err = os.Open(strings.TrimSuffix(path, ".ldb") + ".sst")
	}
	if err != nil {
		return err
	}
	defer file.Close()
	stat, err := file.Stat()
	if err != nil {
		return err
	}
	r, err := table.NewReader(file, stat.Size(), storage.FileDesc{Type: storage.TypeTable, Num: int64(number)}, nil, nil,
		&opt.Options{Strict: opt.StrictBlockChecksum})
	if err != nil {
		return err
	}
	defer r.Release()
	it := r.NewIterator(nil, nil)
	defer it.Release()
	for it.Next() {
		raw := it.Key()
		if len(raw) < 8 {
			return errors.New("invalid Chromium table key " + strconv.FormatUint(number, 10))
		}
		key, trailer := raw[:len(raw)-8], binary.LittleEndian.Uint64(raw[len(raw)-8:])
		keep(key, it.Value(), trailer>>8, byte(trailer) == 0)
	}
	return it.Error()
}

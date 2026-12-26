package main

import (
	"bytes"
	"encoding/binary"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"time"
	"unicode/utf16"
	"unicode/utf8"

	"github.com/syndtr/goleveldb/leveldb"
	"github.com/syndtr/goleveldb/leveldb/opt"
)

const storageKey = "_https://claude.ai\x00\x01LSS-persisted.dframe-local-slice"
const startupKey = "_https://claude.ai\x00\x01dframe-store"
const localPinPrefix = "code:local_"

// Desktop hydrates its main sidebar store before synchronizing the shared local slice.
var pinFields = map[string]string{storageKey: "value", startupKey: "state"}

type slice struct {
	root     map[string]json.RawMessage
	value    map[string]json.RawMessage
	pins     []string
	encoding byte
	field    string
}

func parseSlice(data []byte, field string) (slice, error) {
	result := slice{root: make(map[string]json.RawMessage), value: make(map[string]json.RawMessage), encoding: 1, field: field}
	if data == nil {
		result.root["tabId"] = json.RawMessage(`""`)
		result.root["timestamp"] = json.RawMessage(fmt.Sprint(time.Now().UnixMilli()))
		return result, nil
	}
	if len(data) == 0 {
		return slice{}, errors.New("empty stored value")
	}
	result.encoding = data[0]
	payload := data[1:]
	switch result.encoding {
	case 0:
		if len(payload)%2 != 0 {
			return slice{}, errors.New("truncated UTF-16 value")
		}
		units := make([]uint16, len(payload)/2)
		for i := range units {
			units[i] = binary.LittleEndian.Uint16(payload[2*i:])
		}
		runes := utf16.Decode(units)
		if !slices.Equal(units, utf16.Encode(runes)) {
			return slice{}, errors.New("invalid UTF-16 value")
		}
		payload = []byte(string(runes))
	case 1:
		if !utf8.Valid(payload) {
			return slice{}, errors.New("invalid UTF-8 value")
		}
	default:
		return slice{}, errors.New("unsupported encoding")
	}
	if err := json.Unmarshal(payload, &result.root); err != nil || result.root == nil {
		return slice{}, errors.New("invalid storage envelope")
	}
	if value, ok := result.root[field]; ok {
		if err := json.Unmarshal(value, &result.value); err != nil || result.value == nil {
			return slice{}, errors.New("invalid local slice")
		}
	}
	if pins, ok := result.value["pinnedOrder"]; ok {
		if err := json.Unmarshal(pins, &result.pins); err != nil {
			return slice{}, errors.New("invalid pinned order")
		}
	}
	return result, nil
}

func (s slice) encode(pins []string) ([]byte, error) {
	pinnedOrder, err := json.Marshal(pins)
	if err != nil {
		return nil, err
	}
	s.value["pinnedOrder"] = pinnedOrder
	return s.serialize()
}

func (s slice) serialize() ([]byte, error) {
	value, err := json.Marshal(s.value)
	if err != nil {
		return nil, err
	}
	s.root[s.field] = value
	payload, err := json.Marshal(s.root)
	if err != nil {
		return nil, err
	}
	if s.encoding == 1 && ascii(payload) {
		return append([]byte{1}, payload...), nil
	}
	encoded := []byte{0}
	for _, unit := range utf16.Encode([]rune(string(payload))) {
		encoded = binary.LittleEndian.AppendUint16(encoded, unit)
	}
	return encoded, nil
}

func eligiblePins(source, incoming []string) []string {
	available := make(map[string]bool, len(incoming))
	for _, id := range incoming {
		available[id] = true
	}
	var pins []string
	for _, pin := range source {
		if !strings.HasPrefix(pin, localPinPrefix) {
			continue
		}
		id := strings.TrimPrefix(pin, "code:")
		if available[id] {
			pins = append(pins, pin)
			delete(available, id)
		}
	}
	return pins
}

func replaceLocalPins(current, restored []string) []string {
	return replaceLocalEntries(current, restored, localPinPrefix, nil)
}

func replaceLocalEntries(current, restored []string, prefix string, owned map[string]bool) []string {
	result := make([]string, 0, len(current)+len(restored))
	for _, pin := range current {
		if !strings.HasPrefix(pin, prefix) || (owned != nil && !owned[strings.TrimPrefix(pin, "code:")]) {
			result = append(result, pin)
		} else if len(restored) > 0 {
			result = append(result, restored[0])
			restored = restored[1:]
		}
	}
	return append(result, restored...)
}

func readPinStores(db *leveldb.DB) (map[string][]byte, error) {
	stores := make(map[string][]byte, len(pinFields))
	for _, key := range storeKeys {
		value, err := db.Get([]byte(key), nil)
		if errors.Is(err, leveldb.ErrNotFound) {
			continue
		}
		if err != nil {
			return nil, err
		}
		stores[key] = value
	}
	return stores, nil
}

func inspect(path string) (map[string][]byte, error) {
	db, err := leveldb.OpenFile(path, &opt.Options{ReadOnly: true, ErrorIfMissing: true})
	if err != nil {
		return nil, err
	}
	value, readErr := readPinStores(db)
	return value, errors.Join(readErr, db.Close())
}

func save(path string, previous, rewritten map[string][]byte, create bool) error {
	if create {
		entries, err := os.ReadDir(path)
		if err != nil || len(entries) != 0 {
			return errors.New("stage is no longer empty")
		}
	}
	db, err := leveldb.OpenFile(path, &opt.Options{ErrorIfMissing: !create, ErrorIfExist: create})
	if err != nil {
		return err
	}
	current, err := readPinStores(db)
	for _, key := range storeKeys {
		if err == nil && ((current[key] == nil) != (previous[key] == nil) || !bytes.Equal(current[key], previous[key])) {
			err = errors.New("staged target changed")
		}
	}
	if err == nil {
		var batch leveldb.Batch
		for key, value := range rewritten {
			batch.Put([]byte(key), value)
		}
		err = db.Write(&batch, &opt.WriteOptions{Sync: true})
	}
	return errors.Join(err, db.Close())
}

func restore(sourcePath, stagedPath string, incoming []string) (int, error) {
	count, _, err := restorePins(sourcePath, stagedPath, "", incoming, nil)
	return count, err
}

func restorePins(sourcePath, stagedPath, indexedDB string, incoming []string, owned map[string]bool) (int, bool, error) {
	return restoreStores(sourcePath, stagedPath, indexedDB, incoming, owned, false)
}

func restoreStores(sourcePath, stagedPath, indexedDB string, incoming []string, owned map[string]bool, sidesOnly bool) (int, bool, error) {
	if len(incoming) == 0 {
		return 0, false, nil
	}
	sourceInfo, err := os.Stat(sourcePath)
	if errors.Is(err, os.ErrNotExist) {
		return 0, false, nil
	}
	if err != nil {
		return 0, false, errors.New("could not inspect source pin store")
	}
	sourceData, err := inspect(sourcePath)
	if err != nil {
		return 0, false, errors.New("could not read source pin store")
	}
	pinIDs := incoming
	if owned != nil {
		pinIDs = slices.DeleteFunc(slices.Clone(incoming), func(id string) bool { return !owned[id] })
	}
	restored, err := sourceOrder(sourceData, pinIDs)
	if err != nil {
		return 0, false, errors.New("source pinned order has an unsupported format")
	}
	pins := !sidesOnly && (sourceData[startupKey] != nil || sourceData[storageKey] != nil)
	if !pins && sourceData[numbersKey] == nil && sourceData[panesKey] == nil {
		return 0, false, nil
	}
	targetInfo, err := os.Stat(stagedPath)
	if errors.Is(err, os.ErrNotExist) && len(restored) == 0 {
		return 0, false, nil
	}
	if err != nil {
		return 0, false, errors.New("could not inspect staged target pin store")
	}
	if os.SameFile(sourceInfo, targetInfo) {
		return 0, false, errors.New("source pin store is not a distinct directory")
	}
	entries, err := os.ReadDir(stagedPath)
	if err != nil {
		return 0, false, errors.New("could not inspect staged target pin store")
	}
	create := len(entries) == 0
	var targetData map[string][]byte
	if !create {
		current, err := os.Lstat(filepath.Join(stagedPath, "CURRENT"))
		if err != nil || !current.Mode().IsRegular() {
			return 0, false, errors.New("staged target pin store has no valid CURRENT file")
		}
		targetData, err = inspect(stagedPath)
		if err != nil {
			return 0, false, errors.New("could not read staged target pin store")
		}
	}
	rewritten := make(map[string][]byte, len(pinFields))
	if err := mergeSideChats(sourceData, targetData, rewritten, incoming); err != nil {
		return 0, false, err
	}
	if pins {
		for key, field := range pinFields {
			if key == startupKey && targetData[key] == nil {
				continue
			}
			target, err := parseSlice(targetData[key], field)
			if err != nil {
				return 0, false, errors.New("staged target pinned order has an unsupported format")
			}
			newPins := replaceLocalEntries(target.pins, restored, localPinPrefix, owned)
			if slices.Equal(target.pins, newPins) {
				continue
			}
			value, err := target.encode(newPins)
			if err != nil {
				return 0, false, errors.New("could not encode staged target pins")
			}
			rewritten[key] = value
		}
	}
	var indexedChanged bool
	if pins && indexedDB != "" {
		bareIDs := make([]string, 0, len(restored))
		for _, pin := range restored {
			bareIDs = append(bareIDs, strings.TrimPrefix(pin, "code:"))
		}
		indexedChanged, err = updateIndexedPins(indexedDB, bareIDs, owned)
		if err != nil && !(errors.Is(err, errUninitializedSidebar) && len(bareIDs) == 0) {
			return 0, false, fmt.Errorf("could not stage Chromium pin state: %w", err)
		}
	}
	if len(rewritten) == 0 && !indexedChanged {
		return 0, false, nil
	}
	if len(rewritten) > 0 {
		if err = save(stagedPath, targetData, rewritten, create); err != nil {
			return 0, false, errors.New("could not save staged target pins")
		}
	}
	return len(restored), true, nil
}

func sourceOrder(sourceData map[string][]byte, incoming []string) ([]string, error) {
	for _, key := range []string{startupKey, storageKey} {
		source, err := parseSlice(sourceData[key], pinFields[key])
		if err != nil {
			return nil, err
		}
		if pins := eligiblePins(source.pins, incoming); len(pins) > 0 {
			return pins, nil
		}
	}
	return nil, nil
}

type transferReport struct {
	Restored int  `json:"restored"`
	Changed  bool `json:"changed"`
}

func run(args []string) (int, error) {
	report, err := runReport(args)
	return report.Restored, err
}

func runReport(args []string) (transferReport, error) {
	flags := flag.NewFlagSet("PinStore", flag.ContinueOnError)
	flags.SetOutput(io.Discard)
	from := flags.String("from", "", "source LevelDB directory")
	to := flags.String("to", "", "staged target LevelDB directory")
	ids := flags.String("ids", "", "transferred session identifiers in JSON")
	indexed := flags.String("indexed-db", "", "staged Chromium IndexedDB directory")
	replaced := flags.String("replaced-ids", "", "session identifiers owned by the replacement")
	sidesOnly := flags.Bool("side-chats-only", false, "repair side chat links without changing pins")
	if err := flags.Parse(args); err != nil || flags.NArg() != 0 || *from == "" || *to == "" || *ids == "" {
		return transferReport{}, errors.New("expected -from, -to and -ids")
	}
	data, err := os.ReadFile(*ids)
	if err != nil {
		return transferReport{}, errors.New("could not read transferred session identifiers")
	}
	var incoming []string
	if err := json.Unmarshal(data, &incoming); err != nil || incoming == nil {
		return transferReport{}, errors.New("invalid transferred session identifiers")
	}
	var owned map[string]bool
	if *replaced != "" {
		var replacedIDs []string
		data, err := os.ReadFile(*replaced)
		if err != nil || json.Unmarshal(data, &replacedIDs) != nil || replacedIDs == nil {
			return transferReport{}, errors.New("invalid replacement scope")
		}
		owned = make(map[string]bool, len(replacedIDs))
		for _, id := range replacedIDs {
			owned[id] = true
		}
	}
	count, changed, err := restoreStores(*from, *to, *indexed, incoming, owned, *sidesOnly)
	return transferReport{Restored: count, Changed: changed}, err
}

func main() {
	report, err := runReport(os.Args[1:])
	if err != nil {
		fmt.Fprintln(os.Stderr, err)
		os.Exit(1)
	}
	_ = json.NewEncoder(os.Stdout).Encode(report)
}

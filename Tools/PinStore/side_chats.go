package main

import (
	"encoding/json"
	"errors"
	"slices"
	"strings"
)

const (
	numbersKey = "_https://claude.ai\x00\x01epitaxy.sideChatNumbers.v1"
	panesKey   = "_https://claude.ai\x00\x01epitaxy.sidePaneStore.v1"
)

var storeKeys = []string{storageKey, startupKey, numbersKey, panesKey}

func ascii(data []byte) bool {
	for _, b := range data {
		if b >= 128 {
			return false
		}
	}
	return true
}

type object = map[string]any

func field(parent object, key string) object {
	m, _ := parent[key].(object)
	return m
}

func ensure(parent object, key string) object {
	if m := field(parent, key); m != nil {
		return m
	}
	m := object{}
	parent[key] = m
	return m
}

func sideState(raw []byte) (slice, object, error) {
	if raw == nil {
		raw = append([]byte{1}, `{"state":{},"version":0}`...)
	}
	envelope, err := parseSlice(raw, "state")
	if err != nil {
		return slice{}, nil, err
	}
	var state object
	if json.Unmarshal(envelope.root["state"], &state) != nil || state == nil {
		return slice{}, nil, errors.New("invalid side chat state")
	}
	return envelope, state, nil
}

func mergeSideChats(source, target, updates map[string][]byte, ids []string) error {
	allowed := map[string]bool{}
	for _, id := range ids {
		if strings.HasPrefix(id, "local_") {
			allowed[id] = true
		}
	}
	for _, key := range []string{numbersKey, panesKey} {
		if source[key] == nil {
			continue
		}
		_, from, err := sideState(source[key])
		if err != nil {
			return err
		}
		envelope, to, err := sideState(target[key])
		if err != nil {
			return err
		}
		var changed bool
		if key == numbersKey {
			changed = mergeNumbers(from, to, allowed)
		} else {
			changed = mergeViews(from, to, allowed)
		}
		if !changed {
			continue
		}
		for name, value := range to {
			raw, err := json.Marshal(value)
			if err != nil {
				return err
			}
			envelope.value[name] = raw
		}
		updates[key], err = envelope.serialize()
		if err != nil {
			return err
		}
	}
	return nil
}

func mergeNumbers(from, to object, allowed map[string]bool) bool {
	changed := false
	for parent := range field(from, "byParent") {
		if !allowed[parent] {
			continue
		}
		incoming := field(field(from, "byParent"), parent)
		numbers := field(field(to, "byParent"), parent)
		used := map[float64]bool{}
		for _, v := range numbers {
			if n, ok := v.(float64); ok {
				used[n] = true
			}
		}
		var children []string
		for child := range incoming {
			if allowed[child] && numbers[child] == nil {
				children = append(children, child)
			}
		}
		slices.Sort(children)
		var collisions []string
		for _, child := range children {
			n, ok := incoming[child].(float64)
			if !ok || n <= 0 || n > 1e6 || n != float64(int(n)) {
				continue
			}
			if used[n] {
				collisions = append(collisions, child)
				continue
			}
			used[n] = true
			ensure(ensure(to, "byParent"), parent)[child] = n
			changed = true
		}
		next := 1.0
		for _, child := range collisions {
			for used[next] {
				next++
			}
			ensure(ensure(to, "byParent"), parent)[child] = next
			next++
			changed = true
		}
	}
	return changed
}

func mergeViews(from, to object, allowed map[string]bool) bool {
	changed := false
	for parent := range allowed {
		recent, _ := field(to, "sidePanelRecentBySession")[parent].([]any)
		incoming, _ := field(from, "sidePanelRecentBySession")[parent].([]any)
		for _, v := range incoming {
			link, ok := v.(string)
			if !ok || !strings.HasPrefix(link, "chat:") || !allowed[strings.TrimPrefix(link, "chat:")] || slices.Contains(recent, any(link)) {
				continue
			}
			recent = append(recent, link)
			ensure(to, "sidePanelRecentBySession")[parent] = recent
			changed = true
		}
		view := field(field(from, "sideChatViewBySession"), parent)
		child, _ := view["sessionId"].(string)
		if !allowed[child] || field(to, "sideChatViewBySession")[parent] != nil {
			continue
		}
		ensure(to, "sideChatViewBySession")[parent] = view
		changed = true
		panel := field(field(from, "sidePanelBySession"), parent)
		if panel["open"] != true || panel["front"] != "session" {
			continue
		}
		dest := ensure(ensure(to, "sidePanelBySession"), parent)
		order, _ := dest["order"].([]any)
		if !slices.Contains(order, any("session")) {
			dest["order"] = append(order, "session")
		}
		if dest["open"] != true {
			dest["front"] = "session"
			dest["open"] = true
			dest["launcherTab"] = false
		}
		layout := field(field(to, "tileLayoutBySession"), parent)
		root := field(layout, "root")
		if root == nil {
			root = object{"kind": "stack", "id": "stack-" + parent, "direction": "row", "flex": 1, "children": []any{object{"kind": "tile", "tileId": "chat", "flex": 2}}}
			ensure(to, "tileLayoutBySession")[parent] = object{"root": root}
		}
		if root["kind"] == "stack" && !containsSession(root) {
			children, _ := root["children"].([]any)
			root["children"] = append(children, object{"kind": "tile", "tileId": "session", "flex": 1})
		}
	}
	return changed
}

func containsSession(node object) bool {
	if node["tileId"] == "session" {
		return true
	}
	children, _ := node["children"].([]any)
	for _, child := range children {
		if sub, ok := child.(object); ok && containsSession(sub) {
			return true
		}
	}
	return false
}

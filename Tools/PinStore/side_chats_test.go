package main

import (
	"path/filepath"
	"reflect"
	"testing"
)

func TestRestoreSideChatsPreservesTargetAndFiltersUntransferredChats(t *testing.T) {
	root := t.TempDir()
	source, target := filepath.Join(root, "source"), filepath.Join(root, "target")
	fixtureDB(t, source, nil)
	fixtureDB(t, target, nil)
	src := map[string][]byte{
		numbersKey: utf8Value(`{"state":{"byParent":{"local_p":{"local_a":1,"local_b":2,"local_missing":3}}},"version":0}`),
		panesKey:   utf8Value(`{"state":{"sideChatViewBySession":{"local_p":{"sessionId":"local_a","title":"עברית"},"local_missing":{"sessionId":"local_a"}},"sidePanelBySession":{"local_p":{"open":true,"front":"session"}},"sidePanelRecentBySession":{"local_p":["file:private","chat:local_b","chat:local_missing"]}},"version":0}`)}
	dst := map[string][]byte{numbersKey: utf8Value(`{"state":{"byParent":{"local_p":{"local_old":1}}},"version":0}`), panesKey: utf8Value(`{"state":{"currentSessionId":"local_old","sidePanelRecentBySession":{"local_p":["file:keep"]},"tileLayoutBySession":{"local_p":{"root":{"kind":"stack","children":[{"tileId":"chat"}]}}}},"version":0}`)}
	if err := save(source, nil, src, false); err != nil {
		t.Fatal(err)
	}
	if err := save(target, nil, dst, false); err != nil {
		t.Fatal(err)
	}
	for _, want := range []bool{true, false} {
		_, changed, err := restorePins(source, target, "", []string{"local_p", "local_a", "local_b"}, nil)
		if err != nil || changed != want {
			t.Fatal(changed, err)
		}
	}
	data, err := inspect(target)
	if err != nil {
		t.Fatal(err)
	}
	_, p, err := sideState(data[panesKey])
	if err != nil {
		t.Fatal(err)
	}
	views := field(p, "sideChatViewBySession")
	if len(views) != 1 || field(views, "local_p")["title"] != "עברית" || p["currentSessionId"] != "local_old" || !containsSession(field(field(field(p, "tileLayoutBySession"), "local_p"), "root")) {
		t.Fatal(p)
	}
	if !reflect.DeepEqual(field(p, "sidePanelRecentBySession")["local_p"], []any{"file:keep", "chat:local_b"}) {
		t.Fatal(p)
	}
	_, n, err := sideState(data[numbersKey])
	if err != nil {
		t.Fatal(err)
	}
	m := field(field(n, "byParent"), "local_p")
	if len(m) != 3 || m["local_old"] != float64(1) || m["local_a"] != float64(3) || m["local_b"] != float64(2) {
		t.Fatal(m)
	}
}

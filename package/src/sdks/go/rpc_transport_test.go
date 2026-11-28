//go:build cgo

package electrobun

import (
	"os"
	"path/filepath"
	"testing"
)

func TestRPCTransportConfiguration(t *testing.T) {
	for _, source := range []string{`{}`, `{"runtime":{}}`, `{"runtime":{"rpcTransport":"websocket"}}`, `{"other":{"rpcTransport":"native"}}`} {
		enabled, err := WebviewHostTransportEnabledFromJSON([]byte(source))
		if err != nil || !enabled {
			t.Fatalf("default WebSocket for %s: %v, %v", source, enabled, err)
		}
	}
	enabled, err := WebviewHostTransportEnabledFromJSON([]byte(`{"runtime":{"rpcTransport":"native"}}`))
	if err != nil || enabled {
		t.Fatalf("native mode: %v, %v", enabled, err)
	}
	for _, source := range []string{`not json`, `[]`, `{"runtime":null}`, `{"runtime":{"rpcTransport":null}}`, `{"runtime":{"rpcTransport":false}}`, `{"runtime":{"rpcTransport":"Native"}}`, `{"runtime":{"rpcTransport":""}}`} {
		if _, err := WebviewHostTransportEnabledFromJSON([]byte(source)); err == nil {
			t.Fatalf("accepted invalid mode: %s", source)
		}
	}
}

func TestRPCTransportReadsBundledMetadata(t *testing.T) {
	paths := BundlePaths{ResourcesDir: t.TempDir()}
	enabled, err := WebviewHostTransportEnabledFromBuildConfig(paths)
	if err != nil || !enabled {
		t.Fatalf("missing build metadata: %v, %v", enabled, err)
	}
	path := filepath.Join(paths.ResourcesDir, "build.json")
	if err := os.WriteFile(path, []byte(`{"runtime":{"rpcTransport":"native"}}`), 0600); err != nil {
		t.Fatal(err)
	}
	enabled, err = WebviewHostTransportEnabledFromBuildConfig(paths)
	if err != nil || enabled {
		t.Fatalf("native bundled config: %v, %v", enabled, err)
	}
	if err := os.WriteFile(path, []byte(`{"runtime":{"rpcTransport":"invalid"}}`), 0600); err != nil {
		t.Fatal(err)
	}
	if _, err := WebviewHostTransportEnabledFromBuildConfig(paths); err == nil {
		t.Fatal("accepted invalid bundled mode")
	}
}

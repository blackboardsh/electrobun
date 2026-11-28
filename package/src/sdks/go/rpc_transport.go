//go:build cgo

package electrobun

import (
	"encoding/json"
	"errors"
	"os"
	"path/filepath"
)

// WebviewHostTransportEnabledFromBuildConfig reads the app-wide RPC transport.
// Missing metadata keeps the WebSocket default; invalid explicit modes fail.
func WebviewHostTransportEnabledFromBuildConfig(paths BundlePaths) (bool, error) {
	contents, err := os.ReadFile(filepath.Join(paths.ResourcesDir, "build.json"))
	if errors.Is(err, os.ErrNotExist) {
		return true, nil
	}
	if err != nil {
		return false, err
	}
	return WebviewHostTransportEnabledFromJSON(contents)
}

func WebviewHostTransportEnabledFromJSON(contents []byte) (bool, error) {
	invalid := errors.New(`runtime.rpcTransport must be "websocket" or "native"`)
	var root map[string]json.RawMessage
	if json.Unmarshal(contents, &root) != nil || root == nil {
		return false, invalid
	}
	runtimeJSON, present := root["runtime"]
	if !present {
		return true, nil
	}
	var runtime map[string]json.RawMessage
	if json.Unmarshal(runtimeJSON, &runtime) != nil || runtime == nil {
		return false, invalid
	}
	modeJSON, present := runtime["rpcTransport"]
	if !present {
		return true, nil
	}
	var mode string
	if json.Unmarshal(modeJSON, &mode) != nil {
		return false, invalid
	}
	switch mode {
	case "native":
		return false, nil
	case "websocket":
		return true, nil
	default:
		return false, invalid
	}
}

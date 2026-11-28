package electrobun

import "core:testing"

@(test)
rpc_transport_configuration :: proc(t: ^testing.T) {
    defaults := []string{`{}`, `{"runtime":{}}`, `{"runtime":{"rpcTransport":"websocket"}}`, `{"other":{"rpcTransport":"native"}}`}
    for source in defaults {
        enabled, err := webviewHostTransportEnabledFromJson(source)
        testing.expect_value(t, err, Error.None)
        testing.expect(t, enabled)
    }
    enabled, err := webviewHostTransportEnabledFromJson(`{"runtime":{"rpcTransport":"native"}}`)
    testing.expect_value(t, err, Error.None)
    testing.expect(t, !enabled)
    invalid := []string{`not json`, `[]`, `{"runtime":null}`, `{"runtime":{"rpcTransport":null}}`, `{"runtime":{"rpcTransport":false}}`, `{"runtime":{"rpcTransport":"Native"}}`, `{"runtime":{"rpcTransport":""}}`}
    for source in invalid {
        _, invalid_err := webviewHostTransportEnabledFromJson(source)
        testing.expect_value(t, invalid_err, Error.InvalidRpcTransport)
    }
}

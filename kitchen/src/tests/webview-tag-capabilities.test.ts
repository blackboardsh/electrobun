import { describe, expect, test } from "bun:test";
import { resolveWebviewTagPlaygroundCapabilities } from "./interactive/webview-tag-capabilities";

describe("webview tag playground capabilities", () => {
  test("uses CEF capabilities when CEF is bundled", () => {
    expect(
      resolveWebviewTagPlaygroundCapabilities("win32", ["native", "cef"]),
    ).toEqual({ renderer: "cef", masks: true, passthrough: true });
  });

  test("enables masks and leaves full passthrough disabled for WebView2", () => {
    expect(resolveWebviewTagPlaygroundCapabilities("win32", ["native"])).toEqual({
      renderer: "native",
      masks: true,
      passthrough: false,
    });
  });

  test("keeps native macOS masks and passthrough enabled", () => {
    expect(resolveWebviewTagPlaygroundCapabilities("darwin", ["native"])).toEqual({
      renderer: "native",
      masks: true,
      passthrough: true,
    });
  });

  test("supports native Linux masks and passthrough", () => {
    expect(resolveWebviewTagPlaygroundCapabilities("linux", ["native"])).toEqual({
      renderer: "native",
      masks: true,
      passthrough: true,
    });
  });
});

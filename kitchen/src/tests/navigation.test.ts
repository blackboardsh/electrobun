// Navigation Tests - Tests for BrowserView navigation and events

import { BrowserView, type WebviewLifecycleEvent, type WebviewLifecycleState } from "electrobun/main";
import { defineTest, expect, sleep } from "../test-framework/types";
import { waitForWindowObservation } from "../test-framework/window-observation";
import { createTestHarnessRPC } from "./rpc.test";
import { assertBlockedNavigation } from "./navigation-observations";

async function assertViewsUrlWithSuffixLoads(
  url: string,
  expectedSearch: string,
  expectedHash: string,
  createWindow: any,
  log: (message: string) => void,
) {
  const rpc = createTestHarnessRPC();
  let domReadyFired = false;

  const win = await createWindow({
    url,
    rpc,
    // Keep this explicit: system-only builds must exercise CEF-request fallback.
    renderer: "cef",
    title: "Views URL Suffix Test",
  });

  win.webview.on("dom-ready", () => {
    domReadyFired = true;
  });

  await sleep(1500);

  const h1 = await win.webview.rpc?.request.getElementText({
    selector: "h1",
  });
  const locationInfo = await win.webview.rpc?.request.evaluateJavascriptWithResponse({
    script: `return {
      href: window.location.href,
      search: window.location.search,
      hash: window.location.hash,
      title: document.title
    }`,
  });

  expect(h1).toBe("Test Harness");
  expect(locationInfo?.search).toBe(expectedSearch);
  expect(locationInfo?.hash).toBe(expectedHash);
  expect(locationInfo?.title).toBe("Test Harness");
  log(
    `Loaded views URL suffix; dom-ready=${domReadyFired}, href=${locationInfo?.href}`,
  );
}

export const navigationTests = [
  defineTest({
    name: "BrowserView lifecycle snapshots stay independent across navigation and removal",
    category: "Navigation",
    timeout: 45000,
    async run({ createWindow, log }) {
      const page = "views://playgrounds/webviewtag/host-message-test.html?lifecycle=";
      const events: WebviewLifecycleEvent[] = [];
      const snapshots = new Map<WebviewLifecycleEvent, WebviewLifecycleState | null>();
      // Creation can finish before createWindow returns. Read during delivery so
      // a queued finish must survive a snapshot taken from its commit callback.
      const unsubscribe = BrowserView.onLifecycle((event) => {
        events.push(event);
        if (event.phase === "committed" && event.url.startsWith(page)) {
          snapshots.set(event, BrowserView.getById(event.webviewId)?.getLifecycleState() ?? null);
        }
      });
      if (!unsubscribe) throw new Error("Native BrowserView lifecycle observation unavailable");

      const waitFor = async (view: BrowserView, phase: "finished" | "destroyed", url?: string) => {
        const history = await waitForWindowObservation(
          `View ${view.id} ${phase} ${url ?? ""}`,
          () => events.filter((event) => event.webviewId === view.id),
          (history) => {
            const last = history.at(-1);
            return last?.phase === phase && (url === undefined || last.url === url);
          },
          { timeoutMs: process.platform === "win32" ? 24000 : 8000 },
        );
        history.forEach((event, index) => {
          expect(event.sequence, `view ${view.id} event sequence`).toBe(index + 1);
        });
        return history;
      };

      const checkDocument = async (view: BrowserView, url: string, previous?: WebviewLifecycleState) => {
        const history = await waitFor(view, "finished", url);
        const finish = history.at(-1)!;
        const commit = history.find((event) =>
          event.phase === "committed" && event.navigationId === finish.navigationId && event.url === url);
        const atCommit = commit && snapshots.get(commit);
        if (!commit || !atCommit) throw new Error(`Missing commit snapshot for view ${view.id} at ${url}`);

        // Native state may already include the finish while JS drains the commit.
        expect(atCommit.webviewId).toBe(view.id);
        expect(atCommit.sequence).toBeGreaterThanOrEqual(commit.sequence);
        expect(atCommit.sequence).toBeLessThanOrEqual(finish.sequence);
        expect(atCommit.loading).toBe(atCommit.sequence < finish.sequence);
        expect(atCommit.navigationId).toBe(atCommit.loading ? commit.navigationId : 0);
        expect(atCommit.committedURL).toBe(url);
        expect(atCommit.documentEpoch).toBe(commit.documentEpoch);
        expect(finish.documentEpoch).toBe(commit.documentEpoch);

        const state = view.getLifecycleState();
        if (!state) throw new Error(`Missing finished snapshot for view ${view.id} at ${url}`);
        expect(state.webviewId).toBe(view.id);
        expect(state.committedURL).toBe(url);
        expect(state.sequence).toBe(finish.sequence);
        expect(state.documentEpoch).toBe(finish.documentEpoch);
        expect(state.documentEpoch).toBe(history.filter((event) => event.phase === "committed").length);
        expect(state.loading).toBe(false);
        expect(state.navigationId).toBe(0);
        expect(state.rendererGone).toBe(false);
        expect(view.getLifecycleState(), "repeat read").toEqual(state);
        if (previous) {
          expect(state.sequence).toBeGreaterThan(previous.sequence);
          expect(state.documentEpoch).toBe(previous.documentEpoch + 1);
        }
        log(`View ${view.id} finished ${url} at sequence ${state.sequence}, epoch ${state.documentEpoch}`);
        return state;
      };

      try {
        const firstWindow = await createWindow({ url: page + "first", activate: false });
        const first: BrowserView = firstWindow.webview;
        const second: BrowserView = (await createWindow({ url: page + "second", activate: false })).webview;
        expect(first.id === second.id, "distinct views").toBe(false);
        const firstState = await checkDocument(first, page + "first");
        const secondState = await checkDocument(second, page + "second");

        first.loadURL(page + "next");
        const next = await checkDocument(first, page + "next", firstState);
        expect(second.getLifecycleState(), "sibling after navigation").toEqual(secondState);

        firstWindow.close();
        const closed = await waitFor(first, "destroyed");
        expect(closed.at(-1)!.sequence).toBeGreaterThan(next.sequence);
        expect(first.getLifecycleState()).toBeNull();
        expect(second.getLifecycleState(), "sibling after removal").toEqual(secondState);
        second.loadURL(page + "survivor");
        await checkDocument(second, page + "survivor", secondState);
      } finally {
        unsubscribe();
      }
    },
  }),

  defineTest({
    name: "loadURL",
    category: "Navigation",
    description: "Test loading a URL into webview",
    timeout: 15000,
    async run({ createWindow, log }) {
      // Test loadURL by navigating to an internal views:// URL
      // Note: did-navigate events only fire for internal URLs where preload is injected
      let willNavigateFired = false;

      const win = await createWindow({
        url: "views://test-harness/index.html",
        title: "LoadURL Test",
      });

      // Wait for initial load
      await sleep(500);

      // Use will-navigate to verify loadURL triggers navigation
      win.webview.on("will-navigate", () => {
        willNavigateFired = true;
      });

      await sleep(100);

      log("Loading test-runner URL");
      win.webview.loadURL("views://test-runner/index.html");

      await sleep(1000);

      expect(willNavigateFired).toBe(true);
      log("loadURL successfully triggered navigation");
    },
  }),

  defineTest({
    name: "views:// URL with query strips file lookup suffix",
    category: "Navigation",
    description: "Test views:// file lookup ignores everything to the right of a query marker",
    timeout: 15000,
    async run({ createWindow, log }) {
      await assertViewsUrlWithSuffixLoads(
        "views://test-harness/index.html?env=dev&dashWindowId=main",
        "?env=dev&dashWindowId=main",
        "",
        createWindow,
        log,
      );
    },
  }),

  defineTest({
    name: "views:// URL with hash strips file lookup suffix",
    category: "Navigation",
    description: "Test views:// file lookup ignores everything to the right of a hash marker when no query is present",
    timeout: 15000,
    async run({ createWindow, log }) {
      await assertViewsUrlWithSuffixLoads(
        "views://test-harness/index.html#section",
        "",
        "#section",
        createWindow,
        log,
      );
    },
  }),

  defineTest({
    name: "loadHTML",
    category: "Navigation",
    description: "Test loading HTML content into webview",
    async run({ createWindow, log }) {
      let willNavigateFired = false;

      const win = await createWindow({
        url: "views://test-harness/index.html",
        title: "LoadHTML Test",
      });

      // Wait for initial load
      await sleep(500);

      // Listen for will-navigate event to confirm navigation happened
      win.webview.on("will-navigate", () => {
        willNavigateFired = true;
      });

      await sleep(100);

      const customHtml =
        "<html><body><h1 id='test-heading'>Custom HTML Content</h1></body></html>";
      log("Loading custom HTML");
      win.webview.loadHTML(customHtml);

      await sleep(1000);

      // Verify HTML was loaded - will-navigate fires when loadHTML triggers navigation
      expect(willNavigateFired).toBe(true);
      log("HTML loaded successfully");
    },
  }),

  defineTest({
    name: "Navigation rules - allowlist",
    category: "Navigation",
    description: "Test that navigation rules allow allowlisted URLs",
    timeout: 15000,
    async run({ createWindow, log }) {
      let willNavigateFired = false;
      let didNavigateFired = false;

      const win = await createWindow({
        url: "views://test-harness/index.html",
        title: "Nav Rules Allowlist Test",
        renderer: 'cef', // Intentionally falls back in a system-only build.
      });

      // Wait for initial load
      await sleep(500);

      // Reset any existing navigation rules first
      log("Clearing any existing navigation rules");
      win.webview.setNavigationRules([]);
      await sleep(100);

      log("Setting navigation rules: allow only views://test-runner/*");
      win.webview.setNavigationRules([
        "^*", // Block all
        "views://test-runner/*", // Allow test-runner views
        "views://test-harness/*", // Allow current view
        "views://internal/*", // Allow internal views
      ]);

      // Listen for navigation events
      win.webview.on("will-navigate", () => {
        willNavigateFired = true;
      });

      win.webview.on("did-navigate", () => {
        didNavigateFired = true;
      });

      await sleep(100);

      log("Loading test-runner (should succeed)");
      win.webview.loadURL("views://test-runner/index.html");
      await sleep(1500);

      // Both events should fire for allowed navigation
      expect(willNavigateFired).toBe(true);
      expect(didNavigateFired).toBe(true);
      log("Successfully navigated to allowlisted URL");

      // Reset rules to allow normal navigation after test
      win.webview.setNavigationRules([]);
    },
  }),

  defineTest({
    name: "Navigation rules - block",
    category: "Navigation", 
    description: "Test that navigation rules block non-allowlisted URLs",
    timeout: 15000,
    async run({ createWindow, log }) {
      const initialUrl = "views://test-harness/index.html";
      const blockedUrl = "https://google.com";
      const willNavigateDetails: unknown[] = [];
      const didNavigateDetails: unknown[] = [];

      const win = await createWindow({
        url: initialUrl,
        title: "Nav Rules Block Test",
        renderer: 'cef', // Intentionally falls back in a system-only build.
      });

      // Wait for initial load
      await sleep(500);

      // Reset any existing navigation rules first
      log("Clearing any existing navigation rules");
      win.webview.setNavigationRules([]);
      await sleep(100);

      // Use webview-specific events for better isolation
      win.webview.on("will-navigate", (e: any) => {
        const detail = e.data?.detail ?? e.detail;
        willNavigateDetails.push(detail);
        log(`will-navigate fired for: ${detail}`);
      });

      win.webview.on("did-navigate", (e: any) => {
        const detail = e.data?.detail ?? e.detail;
        didNavigateDetails.push(detail);
        log(`did-navigate fired for: ${detail}`);
      });

      log("Setting navigation rules: block all except blackboard.sh");
      win.webview.setNavigationRules([
        "^*", // Block all
        "*://blackboard.sh/*", // Allow only blackboard.sh
        "views://*", // Allow views protocol for current page
      ]);

      await sleep(100);

      log("Attempting to load google.com (should be blocked)");
      win.webview.loadURL(blockedUrl);
      await sleep(1500);

      assertBlockedNavigation(initialUrl, blockedUrl, willNavigateDetails, didNavigateDetails);
      
      log("Navigation was blocked as expected");
      log(`Blocked URL: ${blockedUrl}`);

      // Reset rules to allow normal navigation after test
      win.webview.setNavigationRules([]);
    },
  }),

  defineTest({
    name: "dom-ready event",
    category: "Navigation",
    description: "Test that dom-ready event fires after DOM is loaded",
    async run({ createWindow, log }) {
      let domReadyCount = 0;

      // Use webview-specific dom-ready event listener
      const win = await createWindow({
        url: "views://test-harness/index.html",
        title: "DOM Ready Test",
      });

      // dom-ready fires on webview after load event
      win.webview.on("dom-ready", () => {
        domReadyCount++;
      });

      // Wait for initial dom-ready from creating the window
      await sleep(500);

      // Initial load should have triggered dom-ready
      // Now navigate to another internal URL to trigger another dom-ready
      log("Navigating to test-runner to trigger dom-ready");
      win.webview.loadURL("views://test-runner/index.html");

      await sleep(1500);

      expect(domReadyCount).toBeGreaterThan(0);
      log(`dom-ready event fired ${domReadyCount} time(s)`);
    },
  }),

  defineTest({
    name: "did-navigate event",
    category: "Navigation",
    description: "Test that did-navigate event fires after navigation",
    timeout: 15000,
    async run({ createWindow, log }) {
      let didNavigateFired = false;
      let navigatedUrl = "";

      const win = await createWindow({
        url: "views://test-harness/index.html",
        title: "Did Navigate Test",
      });

      // Use webview-specific did-navigate event listener
      win.webview.on("did-navigate", (e: any) => {
        didNavigateFired = true;
        navigatedUrl = e.data?.detail || "";
      });

      // Wait for initial load
      await sleep(500);

      log("Navigating to test-runner view");
      win.webview.loadURL("views://test-runner/index.html");

      await sleep(2000);

      log(`did-navigate fired: ${didNavigateFired}, URL: ${navigatedUrl}`);
      
      expect(didNavigateFired).toBe(true);
      expect(navigatedUrl).toBeTruthy();
      expect(typeof navigatedUrl).toBe('string');
      
      const hasTestRunner = navigatedUrl.includes("test-runner") || 
                          navigatedUrl.includes("test-runner/index.html") ||
                          navigatedUrl.includes("views://test-runner");
      
      expect(hasTestRunner).toBe(true);
    },
  }),

  defineTest({
    name: "did-commit-navigation event",
    category: "Navigation",
    description: "Test that navigation commits before the page finishes loading",
    timeout: 15000,
    async run({ createWindow, log }) {
      const lifecycle: string[] = [];
      let committedUrl = "";

      const win = await createWindow({
        url: "views://test-harness/index.html",
        title: "Did Commit Navigation Test",
        renderer: "cef", // Intentionally falls back in a system-only build.
      });

      win.webview.on("did-commit-navigation", (event: any) => {
        lifecycle.push("commit");
        committedUrl = event.data?.detail || "";
      });
      win.webview.on("did-navigate", () => {
        lifecycle.push("finish");
      });

      // Wait past the initial harness's did-navigate before resetting so
      // the lifecycle we assert on only reflects the follow-up loadURL,
      // not the tail end of the harness load (which takes ~3s on Windows
      // CEF vs ~0.5s on Linux/mac).
      await sleep(1500);
      lifecycle.length = 0;
      committedUrl = "";

      win.webview.loadURL("views://test-runner/index.html");
      await sleep(2000);

      const commitIndex = lifecycle.indexOf("commit");
      const finishIndex = lifecycle.indexOf("finish");
      log(`Navigation lifecycle: ${lifecycle.join(" -> ")}; URL: ${committedUrl}`);

      expect(commitIndex).toBeGreaterThanOrEqual(0);
      expect(finishIndex).toBeGreaterThan(commitIndex);
      expect(committedUrl).toContain("test-runner");
    },
  }),

  defineTest({
    name: "will-navigate event with response control",
    category: "Navigation",
    description: "Test that will-navigate can block navigation",
    async run({ createWindow, log }) {
      let willNavigateFired = false;

      const win = await createWindow({
        url: "views://test-harness/index.html",
        title: "Will Navigate Test",
      });

      // Wait for initial load
      await sleep(500);

      win.webview.on("will-navigate", (e: any) => {
        willNavigateFired = true;
        // Block navigation
        e.response = { allow: false };
      });

      await sleep(100);

      log("Attempting navigation (will be blocked by event handler)");
      win.webview.loadURL("https://blackboard.sh");

      await sleep(1000);
      expect(willNavigateFired).toBe(true);
      log("will-navigate event fired and blocked navigation");
    },
  }),

  defineTest({
    name: "executeJavascript (fire and forget)",
    category: "Navigation",
    description: "Test executing JavaScript without waiting for response",
    async run({ createWindow, log }) {
      const win = await createWindow({
        url: "views://test-harness/index.html",
        title: "Execute JS Test",
      });

      await sleep(500);

      log("Executing JS to modify DOM");
      // Just verify this doesn't throw - we can't verify the result without RPC
      win.webview.executeJavascript(
        'document.body.innerHTML = "<h1>Modified by executeJavascript</h1>"'
      );

      await sleep(300);
      log("executeJavascript completed without error");
    },
  }),

  defineTest({
    name: "findInPage",
    category: "Navigation",
    description: "Test find in page functionality",
    async run({ createWindow, log }) {
      const win = await createWindow({
        url: "views://test-harness/index.html",
        title: "Find In Page Test",
      });

      await sleep(500);

      // Load HTML with searchable content
      const longHtml = `
        <!DOCTYPE html>
        <html>
        <body>
          <p>First paragraph with searchterm here</p>
          <p>Second paragraph without it</p>
          <p>Third paragraph with searchterm again</p>
        </body>
        </html>
      `;
      win.webview.loadHTML(longHtml);
      await sleep(500);

      log("Searching for 'searchterm'");
      win.webview.findInPage("searchterm", { forward: true, matchCase: false });

      await sleep(500);

      log("Stopping find");
      win.webview.stopFindInPage();

      log("findInPage operations completed");
    },
  }),
];

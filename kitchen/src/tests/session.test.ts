// Session/Cookie API Tests

import { defineTest, expect, sleep } from "../test-framework/types";
import { BrowserView, Session } from "electrobun/main";

export const sessionTests = [
  defineTest({
    name: "WebKit cookie attributes survive the native SDK",
    category: "Session",
    requires: { platform: "darwin" },
    timeout: 30000,
    async run({ log }) {
      const partition = `cookie-attributes-${Date.now()}`;
      const session = Session.fromPartition(partition);
      const sibling = Session.fromPartition(`${partition}-sibling`);
      try {
        expect(sibling.cookies.set({ name: "sibling", value: "kept", domain: "example.com" })).toBe(true);
        expect(session.cookies.set({ name: "private", value: '"quoted=value"',
          domain: "example.com", path: "/", secure: true, httpOnly: true, sameSite: "strict" })).toBe(true);
        expect(session.cookies.set({ name: "ordinary", value: "public", domain: "example.com",
          path: "/", sameSite: "lax" })).toBe(true);
        expect(session.cookies.set({ name: "unrestricted", value: "public", domain: "example.com",
          path: "/", sameSite: "no_restriction" })).toBe(true);
        const cookies = session.cookies.get({ domain: "example.com" });
        const privateCookie = cookies.find((cookie) => cookie.name === "private");
        expect(privateCookie?.value).toBe('"quoted=value"');
        expect(privateCookie?.httpOnly).toBe(true);
        expect(privateCookie?.secure).toBe(true);
        expect(privateCookie?.sameSite).toBe("strict");
        expect(cookies.find((cookie) => cookie.name === "ordinary")?.sameSite).toBe("lax");
        expect(cookies.find((cookie) => cookie.name === "ordinary")?.httpOnly).toBe(false);
        expect(cookies.find((cookie) => cookie.name === "unrestricted")?.sameSite).toBe("no_restriction");
        session.clearStorageData("all");
        expect(session.cookies.get({ domain: "example.com" }).length).toBe(0);
        expect(sibling.cookies.get({ domain: "example.com" })[0]?.value).toBe("kept");
        log("Native WebKit cookie attributes, ephemeral session identity and clearing isolation passed");
      } finally {
        session.cookies.clear();
        sibling.cookies.clear();
      }
    },
  }),

  defineTest({
    name: "Session.fromPartition",
    category: "Session",
    description: "Test creating a session from a partition name",
    async run({ log }) {
      const session = Session.fromPartition("persist:test-partition");

      expect(session).toBeTruthy();
      expect(session.partition).toBe("persist:test-partition");

      log(`Created session for partition: ${session.partition}`);
    },
  }),

  defineTest({
    name: "Session.defaultSession",
    category: "Session",
    description: "Test accessing the default session",
    async run({ log }) {
      const session = Session.defaultSession;

      expect(session).toBeTruthy();
      expect(session.partition).toBeTruthy();

      log(`Default session partition: ${session.partition}`);
    },
  }),

  defineTest({
    name: "cookies API exists",
    category: "Session",
    description: "Test that cookies API methods exist",
    async run({ log }) {
      const session = Session.fromPartition("persist:cookie-api-test");

      // Test that all cookie methods exist
      expect(typeof session.cookies.set).toBe("function");
      expect(typeof session.cookies.get).toBe("function");
      expect(typeof session.cookies.remove).toBe("function");
      expect(typeof session.cookies.clear).toBe("function");

      log("All cookies API methods exist");
    },
  }),

  defineTest({
    name: "WebView2 cookies preserve values and partition isolation",
    category: "Session",
    requires: { platform: "win32" },
    timeout: 90000,
    async run({ createWindow, log }) {
      const token = Date.now().toString(36);
      const partitions = [`persist:cookie-a-${token}`, `persist:cookie-b-${token}`];
      const sessions = partitions.map((partition) => Session.fromPartition(partition));
      const host = await createWindow({ renderer: "native", hidden: true, activate: false });
      const views = partitions.map((partition) => new BrowserView({
        windowId: host.id, renderer: "native", partition, url: "about:blank",
        frame: { x: 0, y: 0, width: 200, height: 150 },
      }));
      try {
        await sleep(500);
        // Quotes, backslashes and equals signs exercise JSON input and output.
        const value = '"abc=="\\path';
        for (let i = 0; i < sessions.length; i++) {
          expect(sessions[i]!.cookies.set({ name: "probe", value: i === 0 ? value : "other",
            domain: "example.com", path: "/", httpOnly: true, sameSite: "lax" })).toBe(true);
        }
        expect(sessions[0]!.cookies.get({ name: "probe" })[0]?.value).toBe(value);
        expect(sessions[1]!.cookies.get({ name: "probe" })[0]?.value).toBe("other");
        expect(sessions[0]!.cookies.get({ name: "missing" }).length).toBe(0);
        for (let i = 0; i < 10; i++) {
          expect(sessions[0]!.cookies.remove("https://example.com/", "probe")).toBe(true);
          expect(sessions[0]!.cookies.set({ name: "probe", value, domain: "example.com", path: "/" })).toBe(true);
          expect(sessions[0]!.cookies.get({ name: "probe" })[0]?.value).toBe(value);
        }
        sessions[0]!.cookies.clear();
        expect(sessions[0]!.cookies.get({ name: "probe" }).length).toBe(0);
        expect(sessions[1]!.cookies.get({ name: "probe" })[0]?.value).toBe("other");
        log("Quoted cookie round-trip, filtering, remove/set ordering and partition isolation passed");
      } finally {
        for (const session of sessions) session.clearStorageData();
        for (const view of views) view.remove();
        host.close();
      }
    },
  }),

  defineTest({
    name: "WebView2 clears closed persistent partition without clearing another",
    category: "Session",
    requires: { platform: "win32" },
    timeout: 90000,
    async run({ createWindow, log }) {
      const token = Date.now().toString(36);
      const partitions = [`persist:storage-a-${token}`, `persist:storage-b-${token}`];
      const sessions = partitions.map((partition) => Session.fromPartition(partition));
      const results = new Map<string, string | null>();
      const server = Bun.serve({ hostname: "127.0.0.1", port: 0, async fetch(request) {
        const url = new URL(request.url);
        if (url.pathname === "/result") {
          results.set(url.searchParams.get("id")!, await request.json() as string | null);
          return new Response("ok");
        }
        return new Response(`<!doctype html><script>
          const query = new URLSearchParams(location.search);
          if (query.has('write')) localStorage.setItem('probe', query.get('write'));
          fetch('/result?id=' + query.get('id'), {method:'POST',body:JSON.stringify(localStorage.getItem('probe'))});
        </script>`, { headers: { "Content-Type": "text/html" } });
      }});
      const host = await createWindow({ renderer: "native", hidden: true, activate: false });
      const views: BrowserView<any>[] = [];
      let request = 0;
      const read = async (view: BrowserView<any>, write?: string) => {
        const id = String(++request);
        view.loadURL(`http://127.0.0.1:${server.port}/?id=${id}${write === undefined ? "" : `&write=${encodeURIComponent(write)}`}`);
        const deadline = Date.now() + 15000;
        while (!results.has(id) && Date.now() < deadline) await sleep(25);
        if (!results.has(id)) throw new Error("Storage test page did not report a result");
        return results.get(id);
      };
      const open = (partition: string) => {
        const view = new BrowserView({ windowId: host.id, renderer: "native", partition,
          url: "about:blank", frame: { x: 0, y: 0, width: 200, height: 150 } });
        views.push(view);
        return view;
      };
      try {
        const a = open(partitions[0]!);
        const b = open(partitions[1]!);
        expect(await read(a, "a")).toBe("a");
        expect(await read(b, "b")).toBe("b");
        expect(sessions[0]!.cookies.set({ name: "survivor", value: "yes", domain: "example.com", path: "/",
          expirationDate: Math.floor(Date.now() / 1000) + 3600 })).toBe(true);
        a.remove();
        views.splice(views.indexOf(a), 1);
        // No arbitrary sleep or profile-directory deletion: the API must wait
        // for the correct profile's actual completion before returning.
        sessions[0]!.clearStorageData(["localStorage"]);
        const reopened = open(partitions[0]!);
        expect(await read(reopened)).toBe(null);
        expect(await read(b)).toBe("b");
        expect(sessions[0]!.cookies.get({ name: "survivor" })[0]?.value).toBe("yes");
        sessions[0]!.clearStorageData("all");
        expect(sessions[0]!.cookies.get().length).toBe(0);
        expect(await read(b)).toBe("b");
        log("Closed-profile localStorage clear, selective cookie preservation and all-data clear passed");
      } finally {
        for (const session of sessions) session.clearStorageData();
        for (const view of views) view.remove();
        host.close();
        server.stop(true);
      }
    },
  }),

  // DISABLED: Causes AVX crash in ARM Windows VM
  // defineTest({
  //   name: "cookies.set call",
  //   category: "Session",
  //   description: "Test calling cookies.set without error",
  //   async run({ log }) {
  //     const session = Session.fromPartition("persist:cookie-set-test");

  //     log("Setting test cookie");
  //     // Just test that the call doesn't throw
  //     const result = session.cookies.set({
  //       name: "test-cookie",
  //       value: "test-value-123",
  //       domain: "localhost",
  //       path: "/",
  //       secure: false,
  //       httpOnly: false,
  //       sameSite: "lax",
  //       expirationDate: Math.floor(Date.now() / 1000) + 3600,
  //     });

  //     // We expect this to return something (true/false or a result)
  //     log(`cookies.set returned: ${result}`);
  //   },
  // }),

  // DISABLED: Causes AVX crash in ARM Windows VM
  // defineTest({
  //   name: "cookies.get call",
  //   category: "Session",
  //   description: "Test calling cookies.get without error",
  //   async run({ log }) {
  //     const session = Session.fromPartition("persist:cookie-get-test");

  //     log("Getting all cookies");
  //     const allCookies = session.cookies.get();
  //     expect(Array.isArray(allCookies)).toBe(true);

  //     log(`cookies.get returned ${allCookies.length} cookies`);
  //   },
  // }),

  // DISABLED: Causes AVX crash in ARM Windows VM
  // defineTest({
  //   name: "cookies.clear call",
  //   category: "Session",
  //   description: "Test calling cookies.clear without error",
  //   async run({ log }) {
  //     const session = Session.fromPartition("persist:cookie-clear-test");

  //     log("Clearing all cookies");
  //     // Just verify this doesn't throw
  //     session.cookies.clear();

  //     log("cookies.clear completed without error");
  //   },
  // }),
];

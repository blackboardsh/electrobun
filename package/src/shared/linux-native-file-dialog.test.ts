import { describe, expect, it } from "bun:test";
import { spawnSync } from "node:child_process";
import { mkdtempSync, readFileSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";

const wrapper = readFileSync(
	join(import.meta.dirname, "../native/linux/nativeWrapper.cpp"),
	"utf8",
);
const helper = readFileSync(
	join(import.meta.dirname, "../native/linux/native_file_dialog.h"),
	"utf8",
);
const hasXvfb = process.platform === "linux" && spawnSync("which", ["xvfb-run"]).status === 0;

describe("Linux native file dialogs", () => {
	it("uses GtkFileChooserNative for every file chooser path", () => {
		expect(wrapper).not.toContain("gtk_file_chooser_dialog_new");
		expect(wrapper.match(/LinuxNativeFileDialog dialog/g)).toHaveLength(3);
		expect(helper).toContain("gtk_file_chooser_native_new");
		expect(helper).toContain("gtk_native_dialog_set_modal");
		expect(helper).toContain("gtk_native_dialog_run");
	});

	it("retains open, multi-select, folder, save, filters, and cancellation handling", () => {
		expect(wrapper).toContain("FILE_DIALOG_OPEN_MULTIPLE");
		expect(wrapper).toContain("FILE_DIALOG_OPEN_FOLDER");
		expect(wrapper).toContain("FILE_DIALOG_SAVE");
		expect(wrapper).toContain("GTK_FILE_CHOOSER_ACTION_SELECT_FOLDER");
		expect(wrapper).toContain("dialog.setSelectMultiple");
		expect(wrapper).toContain("dialog.setCurrentFolder");
		expect(wrapper).toContain("dialog.setCurrentName");
		expect(wrapper).toContain("dialog.addFilter");
		expect(wrapper).toContain("webkit_file_chooser_request_cancel(request)");
	});

	it("owns the native object and every selected filename allocation", () => {
		expect(helper).toContain("g_object_unref(dialog_)");
		expect(helper).toContain("g_free(current->data)");
		expect(helper).toContain("g_slist_free(filenames)");
	});

	it.skipIf(!hasXvfb)("completes asynchronous GTK Save As requests once", () => {
		const scratch = mkdtempSync(join(tmpdir(), "electrobun-save-as-"));
		try {
			const binary = join(scratch, "save-as-test");
			const fixture = join(import.meta.dirname, "../native/linux/tests/save_as_test.cpp");
			const flags = spawnSync("pkg-config", ["--cflags", "--libs", "gtk+-3.0"], {
				encoding: "utf8", timeout: 5_000,
			});
			expect(flags.status, flags.error?.message ?? flags.stderr).toBe(0);
			const compile = spawnSync(process.env["CXX"] || "c++", [
				"-std=c++17", "-Wall", "-Wextra", "-Werror", "-pthread",
				fixture, "-o", binary, ...flags.stdout.trim().split(/\s+/),
			], { encoding: "utf8", timeout: 30_000 });
			expect(compile.status, compile.error?.message ?? compile.stderr).toBe(0);
			// Force GTK's local chooser on the private display. Never ask the desktop portal.
			const run = spawnSync("xvfb-run", ["-a", binary, scratch], {
				env: {
					...process.env, HOME: scratch, XDG_DATA_HOME: join(scratch, "data"),
					XDG_CACHE_HOME: join(scratch, "cache"), XDG_CONFIG_HOME: join(scratch, "config"),
					G_DEBUG: "fatal-warnings", GTK_USE_PORTAL: "0", GDK_BACKEND: "x11",
					GSETTINGS_BACKEND: "memory", NO_AT_BRIDGE: "1",
				},
				encoding: "utf8", timeout: 25_000,
			});
			expect(run.status, run.error?.message ?? run.stderr).toBe(0);
			expect(run.stdout).toContain("PASS asynchronous GTK Save As");
		} finally {
			rmSync(scratch, { recursive: true, force: true });
		}
	}, 65_000);
});

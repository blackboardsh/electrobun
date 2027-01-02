/**
 * Electrobun configuration type definitions
 * Used in electrobun.config.ts files
 */

import type { WindowsWebView2Permission } from "./windowsPermissions";

/** Values that can be embedded in an installer or supplied in install.json. */
export type InstallerJSONValue =
	| null
	| boolean
	| number
	| string
	| InstallerJSONValue[]
	| { [key: string]: InstallerJSONValue };

/** Finder icon center in points, measured right and down from the content area's top left. */
type DmgIconCenter = { x: number; y: number };

type AppBuild = NonNullable<ElectrobunConfig["build"]>;
type SidecarSource = NonNullable<AppBuild["mainProcess"]>;
export type SidecarTarget = `${"macos" | "win" | "linux"}-${"arm64" | "x64"}`;
type SidecarLaunch = {
	/** Permit arguments following the fixed entrypoint. Never a shell command. */
	allowArgs: boolean;
	/** Only these environment names may be supplied by the caller. */
	env: string[];
};

// Only options that produce a standalone headless release artifact are supported.
type SidecarOptions = {
	[K in SidecarSource]: Omit<NonNullable<AppBuild[K]>, "view" | "optimize" | "treeshake" | "managedUpdateControls" | "sourcemap" | "bytecode">
		& (K extends "bun" ? { version?: never } : {})
		& (K extends "spark" ? { optimize?: "releaseSmall" } : {})
		& (K extends "bun" | "cottontail" ? { sourcemap?: false | "inline" } : {})
		& (K extends "cottontail" ? { bytecode?: false } : {});
};
type SidecarSourceConfig = {
	[K in SidecarSource]: { mainProcess: K; binary?: never }
		& Pick<Partial<SidecarOptions>, K>
		& Partial<Record<Exclude<SidecarSource, K>, never>>;
}[SidecarSource];
type SidecarBinaryConfig = {
	/** A single executable or a path for each platform and architecture you ship. */
	binary: string | Partial<Record<SidecarTarget, string>>;
	mainProcess?: never;
} & Partial<Record<SidecarSource, never>>;

export type SidecarConfig = {
	/** Project-relative directory. Source and file paths are relative to this root. */
	root?: string;
	/** Companion files to stage with their relative paths intact. */
	files?: string[];
	launch?: Partial<SidecarLaunch>;
} & (SidecarSourceConfig | SidecarBinaryConfig);

type BundlerOptions = {
	external?: string[];
	define?: Record<string, string>;
	alias?: Record<string, string>;
	minify?: boolean;
	sourcemap?: boolean | "inline" | "external" | "linked";
	target?: string | string[];
};

type ViewBundlerOptions = BundlerOptions & {
	format?: "esm" | "cjs" | "iife";
};

type WindowsSigningOptions = {
	/**
	 * Override Windows SDK SignTool discovery. Relative paths resolve from the
	 * project root. Alternatively set ELECTROBUN_WINDOWS_SIGNTOOL.
	 */
	signtoolPath?: string;
	/**
	 * RFC 3161 timestamp server. Defaults to the provider's timestamp service.
	 * Set false only for local test certificates/offline signing tests.
	 */
	timestampServer?: string | false;
};

type WindowsSigningConfig = WindowsSigningOptions & (
	| {
			provider: "certificateStore";
			/** SHA-1 thumbprint identifying the code-signing certificate. */
			certificateThumbprint: string;
			/** Windows certificate store containing the private-key identity. @default "My" */
			certificateStore?: string;
			/** Use LocalMachine instead of CurrentUser. @default false */
			machineStore?: boolean;
		}
	| {
			provider: "azure";
			/** Azure Artifact Signing regional endpoint for this account. */
			endpoint: string;
			accountName: string;
			certificateProfileName: string;
			/**
			 * Path to Azure.CodeSigning.Dlib.dll, matching SignTool's architecture.
			 * Alternatively set ELECTROBUN_WINDOWS_SIGNING_DLIB. Authentication is
			 * supplied by the build environment through DefaultAzureCredential.
			 */
			dlibPath?: string;
		}
);

type CarrotFileActivatorConfig = {
	baseName?: string;
	nodeType?: "file" | "dir" | "any";
	slate: {
		type: string;
		name?: string;
		icon?: string;
		config?: Record<string, unknown>;
	};
};

type CarrotContributionsConfig = {
	fileActivators?: CarrotFileActivatorConfig[];
};

type CarrotUIDefinition = {
	name?: string;
	entrypoint?: string;
	path?: string;
	[key: string]: unknown;
};

export interface ElectrobunConfig {
	/**
	 * Application metadata configuration
	 */
	app: {
		/**
		 * The display name of your application
		 */
		name: string;

		/**
		 * Unique identifier for your application (e.g., "com.example.myapp")
		 * Used for platform-specific identifiers
		 */
		identifier: string;

		/**
		 * Application version string (e.g., "1.0.0")
		 */
		version: string;

		/**
		 * Optional description of the application
		 */
		description?: string;

		/**
		 * Custom scheme names without "://", e.g. ["myapp", "myapp-dev"].
		 * macOS registers through Launch Services. Windows and Linux use the
		 * standard per-user installers with Hutch 0.32.0-canary.8 or later.
		 * Handle opens with app.on("launch", handler) or the legacy open-url event.
		 */
		urlSchemes?: string[];

		/**
		 * Document handlers. macOS uses Info.plist, Windows uses extensions
		 * and Linux uses desktop MIME types. Windows and Linux require the
		 * standard installers with Hutch 0.32.0-canary.8 or later.
		 * File opens arrive as file: URLs. Registration preserves user defaults.
		 */
		fileAssociations?: Array<{
			/** Extensions without a leading dot. Supply these for Windows, even with a macOS UTI. */
			ext?: string[];
			/** Human-readable name for this file type (e.g., "DotLock Document") */
			name: string;
			/** Existing or custom Uniform Type Identifier, e.g. "net.daringfireball.markdown". */
			uti?: string;
			/**
			 * Declare metadata for a type owned by another app (imported) or your app (exported).
			 * An explicit uti defaults to a reference only; omitting uti preserves generated exports.
			 */
			declaration?: "imported" | "exported";
			/** Parent UTIs for an imported/exported declaration. @default ["public.data"] */
			conformsTo?: string[];
			/** Linux desktop MIME types and tags for a declared macOS UTI. */
			mimeTypes?: string[];
			/** Launch Services preference. "None" also disables the Windows and Linux association. */
			rank?: "Owner" | "Default" | "Alternate" | "None";
			/** The app's role. "None" disables the Windows and Linux association. @default "Viewer" */
			role?: "Editor" | "Viewer" | "Shell" | "None";
			/**
			 * Path to an .icns file for this document type (macOS only).
			 * The file is automatically copied into the app bundle's Resources folder
			 * during the build. Only the filename (without path) is written to Info.plist.
			 */
			icon?: string;
		}>;
	};

	/**
	 * Bunny Ears / Carrot packaging metadata.
	 * This lets an Electrobun app also declare how it should behave when distributed as a Carrot.
	 */
	bunny?: {
		carrot?: {
			/**
			 * Carrot dependencies keyed by carrot id.
			 * Supports npm-style specifiers such as:
			 * - `file:../foundation-carrots/pty`
			 * - `workspace:*`
			 * - `^0.1.0`
			 */
			dependencies?: Record<string, string>;
		};
	};

	/**
	 * Build configuration options
	 */
	build?: {
		/** Experimental mobile targets. File paths are relative to the project. */
		mobile?: {
			/** Zig or Rust mobile source, compiled into a native library. */
			entrypoint?: string;
			/** Self-contained page for system WebView UI. Spark defaults to GPU UI. */
			webview?: string;
			/** Opaque 1024 × 1024 PNG for distribution. */
			icon?: string;
			buildNumber?: number;
			/** iOS entitlements plist and PrivacyInfo.xcprivacy. */
			entitlements?: string;
			privacyManifest?: string;
		};
		/**
		 * Main process implementation to build and package.
		 * - "bun": bundle and run the Bun main process entrypoint
		 * - "cottontail": bundle and run the experimental Cottontail main process entrypoint
		 * - "spark": compile AssemblyScript or package a Wasm entrypoint with the Spark runtime
		 * - "zig": run the project-owned root `build.zig` and package its
		 *   `main` artifact
		 * - "rust": build and run a Cargo binary target
		 * - "go": compile and run the Go main process entrypoint
		 * - "odin": compile and run the Odin main process entrypoint
		 * Defaults to Spark with a spark section, otherwise Bun for legacy projects.
		 */
		mainProcess?: "spark" | "hop" | "bun" | "cottontail" | "zig" | "rust" | "go" | "odin";

		/** Named desktop helpers packaged by Hutch. Each uses its own mainProcess or binary. */
		sidecars?: Record<string, SidecarConfig>;

		/** Spark source or precompiled Wasm alongside view.html, style.css and an icon. */
		spark?: {
			/**
			 * Offer native, user-initiated updates in installed managed Canary
			 * and Stable desktop apps with direct update authority.
			 * @default false
			 */
			managedUpdateControls?: boolean;
			/**
			 * Desktop guest packaging. releaseSmall ships Wasm. releaseFast
			 * compiles trusted guest code to a stripped, target-native library.
			 * @default "releaseSmall"
			 */
			optimize?: "releaseSmall" | "releaseFast";
			/**
			 * Select a smaller native host for UI-only apps or a full-window Thunder scene.
			 * Both guest modes are supported. Other apps retain the full runtime.
			 * @default false
			 */
			treeshake?: boolean;
			/** @default "main.ts" */
			entrypoint?: string;
			/** GPU UI template path relative to the project. Defaults to view.html beside the entrypoint. */
			view?: string;
		};
		/** @deprecated Use spark. */
		hop?: { entrypoint?: string; view?: string };

		/**
		 * Bun main process build configuration.
		 * Used when `build.mainProcess` is `"bun"` or omitted.
		 */
		bun?: {
			/** Exact Bun release to package instead of the devkit default. */
			version?: string;
			/**
			 * Entry point for the main Bun process
			 * @default "src/bun/index.ts"
			 */
			entrypoint?: string;
			/**
			 * Experimental. Compile the Bun launcher and app worker together
			 * after postBuild. Requires Bun 1.5+, a matching Electrobun devkit
			 * and the host architecture. Incompatible with external packages
			 * and the main-process inspector. Applies to the Bun app only.
			 * @default false
			 */
			aot?: boolean;
		} & BundlerOptions;

		/**
		 * Cottontail main process build configuration.
		 * Used when `build.mainProcess` is set to `"cottontail"`.
		 */
		cottontail?: {
			/**
			 * Entry point for Cottontail. For existing desktop apps, Hutch also
			 * checks main.entrypoint and bun.entrypoint when this is omitted.
			 * @default "src/main.ts"
			 */
			entrypoint?: string;

			/**
			 * Cottontail standard-library capabilities to ship with the app.
			 *
			 * Hutch scans the final tree-shaken main-process bundle for capability
			 * usage. Entries here are additive explicit includes for dynamic or
			 * otherwise unscannable usage.
			 */
			capabilities?: string[];

			/**
			 * Ship the main process as precompiled JavaScriptCore bytecode
			 * instead of (or alongside) source. Cottontail-only.
			 *
			 * > **Coming soon.** This option is declared but not yet wired —
			 * > setting it is currently a no-op (the app ships normal source).
			 * > Build-time bytecode/obfuscation lands as a fast-follow after
			 * > Electrobun 2.0; the underlying Cottontail/JSC support is already
			 * > in place.
			 *
			 * - `false` (default): ship JavaScript source. Normal builds.
			 * - `true`: compile the main process to bytecode for faster startup
			 *   (skips parsing at launch). Source is still shipped as a fallback,
			 *   so the app stays fully debuggable and `Function.prototype.toString`
			 *   returns real source. Low risk — a version mismatch falls back to
			 *   parsing the source.
			 * - `"obfuscate"`: bytecode **and** strip the source. Ships only
			 *   bytecode, so the app's source is not distributed. Tradeoffs:
			 *   `Function.prototype.toString` returns `[native code]` (can break
			 *   libraries that introspect function source), error stacks lose
			 *   source frames, no sourcemaps, and there is no source fallback
			 *   (a runtime/version mismatch is a hard error rather than a reparse).
			 *   This is source obfuscation, not encryption.
			 *
			 * Dev builds (`--env=dev`) ignore this and always ship source so
			 * sourcemaps, the debugger, and hot reload keep working. The
			 * bytecode is generated against the exact Cottontail bundled into
			 * this app and regenerated on every build.
			 *
			 * @default false
			 */
			bytecode?: boolean | "obfuscate";
		} & BundlerOptions;

		/**
		 * Zig main process build configuration.
		 * Used when `build.mainProcess` is set to `"zig"`.
		 */
		zig?: {
			/**
			 * Exact Zig toolchain override. When omitted, Hutch uses the default
			 * declared by the selected Electrobun devkit.
			 */
			version?: string;
		};

		/**
		 * Rust main process build configuration.
		 * Used when `build.mainProcess` is set to `"rust"`.
		 */
		rust?: {
			/**
			 * Exact Rust toolchain override. When omitted, Hutch uses the default
			 * declared by the selected Electrobun devkit.
			 */
			version?: string;

			/**
			 * Project-owned Cargo manifest for the Rust main process.
			 * @default "Cargo.toml"
			 */
			manifest?: string;

			/**
			 * Cargo binary target staged as the Electrobun main process.
			 * @default "main"
			 */
			binary?: string;

		};

		/**
		 * Go main process build configuration.
		 * Used when `build.mainProcess` is set to `"go"`.
		 */
		go?: {
			/**
			 * Exact Go toolchain override. When omitted, Hutch uses the default
			 * declared by the selected Electrobun devkit.
			 */
			version?: string;

			/**
			 * Main package to compile from the project-owned Go module.
			 * Hutch runs `go build` from the project root and passes this value as
			 * the package argument; it never synthesizes a GOPATH or copies source.
			 * @default "./src/go"
			 */
			package?: string;

		};

		/**
		 * Odin main process build configuration.
		 * Used when `build.mainProcess` is set to `"odin"`.
		 *
		 * Note: Odin support has platform caveats (x64-only on Windows, MSVC
		 * Build Tools required on Windows). See docs for details.
		 */
		odin?: {
			/**
			 * Exact Odin toolchain release override. When omitted, Hutch uses the
			 * default declared by the selected Electrobun devkit.
			 */
			version?: string;

			/**
			 * Entry point for the main Odin process. May be a .odin file or a
			 * package directory; a file entrypoint compiles its containing
			 * directory as the root package.
			 * @default "src/odin/main.odin"
			 */
			entrypoint?: string;
		};

		/**
		 * Browser view build configurations.
		 * Each view accepts the supported bundler options in addition to the
		 * entrypoint.
		 */
		views?: {
			[viewName: string]: {
				/**
				 * JavaScript or TypeScript entry, or a .html page with Bun bundling.
				 */
				entrypoint: string;
			} & ViewBundlerOptions;
		};

		/**
		 * Files to copy directly to the build output
		 * Key is a project source path or project-relative glob (`*`, `**`, `?`,
		 * character classes, and `{html,css}` alternatives). A glob copies files
		 * under the value directory, preserving paths below its literal directory
		 * prefix. A glob matching no files fails the build. Build and artifact
		 * output directories are excluded from glob matches.
		 * The value is a safe relative path inside
		 * the packaged application; absolute paths and `.` / `..` components are
		 * rejected.
		 */
		copy?: {
			[sourcePath: string]: string;
		};
		/**
		 * Project-relative output folder for the built application. Nested paths
		 * are allowed; absolute paths and `.` / `..` components are rejected.
		 * @default "build"
		 */
		buildFolder?: string;

		/**
		 * Project-relative output folder for distribution artifacts. Nested paths
		 * are allowed; absolute paths and `.` / `..` components are rejected.
		 * @default "artifacts"
		 */
		artifactFolder?: string;

		/**
		 * Additional file or directory paths to watch for changes during `electrobun dev --watch`.
		 * Paths are relative to the project root.
		 * Useful for files that affect your build but aren't listed as entrypoints or copy sources.
		 */
		watch?: string[];

		/**
		 * Glob patterns for files that should not trigger a rebuild when changed.
		 * Patterns are matched against project-relative paths.
		 * The `build/`, `artifacts/`, and `node_modules/` directories are always ignored automatically.
		 */
		watchIgnore?: string[];

		/**
		 * Carrot build configuration.
		 * When present, the build also produces a carrot artifact alongside the standalone app.
		 * Set `carrotOnly: true` to skip the standalone app build entirely.
		 */
		carrot?: {
			id: string;
			name: string;
			description?: string;
			mode?: "window" | "background";
			carrotOnly?: boolean;
			dependencies?: Record<string, string>;
			remoteUIs?: Record<string, CarrotUIDefinition>;
			slateUIs?: Record<string, CarrotUIDefinition>;
			contributions?: CarrotContributionsConfig;
		};

		/**
		 * macOS-specific build configuration
		 */
		mac?: {
			/**
			 * For canary and stable, ship a portable expanded app or a sandboxed
			 * Mac App Store package. Both skip install registration and direct updates.
			 * Dev builds ignore this option.
			 */
			packageTarget?: "portable" | "pkg";
			/** Provisioning profile for the signed Store application. */
			provisioningProfile?: string;
			/**
			 * Direct installer layout. "expanded" ships the runnable app directly,
			 * with no first-launch self-extraction. Update archives are still built.
			 * Portable apps always use the expanded layout and omit update archives.
			 * @default "self-extracting"
			 */
			bundleMode?: "self-extracting" | "expanded";
			/**
			 * Enable code signing for macOS builds
			 * @default false
			 */
			codesign?: boolean;

			/**
			 * Create a DMG for direct and portable macOS releases. Set to false
			 * to emit the portable .app directly or skip the direct installer's DMG.
			 * @default true
			 */
			createDmg?: boolean;

			/** Customize the installer window. Ignored when createDmg is false. */
			dmg?: {
				/** PNG or JPEG at 1× or 2× the window dimensions. Relative paths start at the project root. */
				background: string;
				/** Content width in points (320–4096). @default 680 */
				width?: number;
				/** Content height in points (180–2160). @default 380 */
				height?: number;
				/** Finder icon size in points (32–128). @default 96 */
				iconSize?: number;
				/** App icon center. Defaults to ¼ of the width and 16 points above the midline. */
				app?: DmgIconCenter;
				/** Applications shortcut center. Defaults to ¾ of the width and 16 points above the midline. */
				applications?: DmgIconCenter;
			};

			/**
			 * Enable notarization for macOS builds (requires codesign)
			 * @default false
			 */
			notarize?: boolean;

			/**
			 * Bundle CEF (Chromium Embedded Framework) instead of using system WebView
			 * @default false
			 */
			bundleCEF?: boolean;

			/**
			 * Bundle Dawn (WebGPU) for GPU-native rendering. Also ships the
			 * Electrobun UI engine (electrobun/main/ui) for this platform.
			 * @default false
			 */
			bundleWGPU?: boolean;

			/** Include Thunder app surfaces in the Spark runner. GPU UI remains available.
			 * @default true
			 */
			bundleThunder?: boolean;


			/**
			 * Default renderer for webviews when not explicitly specified
			 * @default 'native'
			 */
			defaultRenderer?: "native" | "cef";

			/**
			 * Custom Chromium command-line flags to pass to CEF during initialization.
			 * Keys are flag names without the "--" prefix.
			 * - `true` — add a switch-only flag
			 * - `"value"` — add a flag with a value
			 * - `false` — remove a default flag set by Electrobun
			 *
			 * CEF remote debugging is automatic for dev builds and disabled by
			 * default for packaged builds. Set `"remote-debugging-port"` to a
			 * string port to opt in, or `false` to disable it explicitly.
			 *
			 * @example
			 * ```typescript
			 * chromiumFlags: {
			 *   "disable-gpu": false,               // remove Electrobun's default --disable-gpu
			 *   "remote-debugging-port": "9333",    // --remote-debugging-port=9333
			 * }
			 * ```
			 */
			chromiumFlags?: Record<string, string | boolean>;

			/**
			 * macOS entitlements for code signing
			 */
			entitlements?: Record<string, boolean | string | string[]>;

			/**
			 * Path to .iconset folder or .icon file (from Icon Composer)
			 * containing app icons.
			 *
			 * - `.iconset` folders are converted to .icns via iconutil
			 *   (requires Command Line Tools)
			 * - `.icon` files are compiled via actool, producing Assets.car
			 *   for Liquid Glass on macOS 26+ and a .icns fallback for older
			 *   macOS versions (requires Xcode)
			 *
			 * @default "icon.iconset"
			 */
			icons?: string;
		};

		/**
		 * Windows-specific build configuration
		 */
		win?: {
			/** Replace Setup and update artifacts for canary and stable. Dev builds ignore this option. */
			packageTarget?: "portable" | "msix";
			/** Retain bspatch and zig-zstd in Windows portable folders. Does not enable updates. Defaults to false. */
			portableUpdateTools?: boolean;
			/** Store manifest file and directory copied to the MSIX Assets folder. */
			msixManifest?: string;
			msixAssets?: string;
			/**
			 * Sign Windows canary/stable app binaries, wrappers, and Setup.exe.
			 * Requires signing configuration. Dev builds skip signing.
			 * Signing or verification failures fail the build.
			 * @default false
			 */
			codesign?: boolean;

			/**
			 * Signing identity and tools. Credentials/private keys stay in the
			 * certificate store or build environment, outside this configuration.
			 */
			signing?: WindowsSigningConfig;

			/**
			 * Bundle CEF (Chromium Embedded Framework) instead of using WebView2
			 * @default false
			 */
			bundleCEF?: boolean;

			/**
			 * Bundle Dawn (WebGPU) for GPU-native rendering. Also ships the
			 * Electrobun UI engine (electrobun/main/ui) for this platform.
			 * @default false
			 */
			bundleWGPU?: boolean;

			/** Include Thunder app surfaces in the Spark runner. GPU UI remains available.
			 * @default true
			 */
			bundleThunder?: boolean;


			/**
			 * Default renderer for webviews when not explicitly specified
			 * @default 'native'
			 */
			defaultRenderer?: "native" | "cef";

			/**
			 * Custom Chromium command-line flags to pass to CEF during initialization.
			 * Keys are flag names without the "--" prefix.
			 * - `true` — add a switch-only flag
			 * - `"value"` — add a flag with a value
			 * - `false` — remove a default flag set by Electrobun
			 *
			 * CEF remote debugging is automatic for dev builds and disabled by
			 * default for packaged builds. Set `"remote-debugging-port"` to a
			 * string port to opt in, or `false` to disable it explicitly.
			 *
			 * @example
			 * ```typescript
			 * chromiumFlags: {
			 *   "disable-gpu": false,               // remove Electrobun's default --disable-gpu
			 *   "remote-debugging-port": "9333",    // --remote-debugging-port=9333
			 * }
			 * ```
			 */
			chromiumFlags?: Record<string, string | boolean>;

			/** Offer to save passwords in persistent WebView2 profiles. Default false. */
			webview2PasswordAutosave?: boolean;

			/**
			 * WebView2 permissions to grant automatically without showing a prompt.
			 * This applies to every origin loaded in a native Windows webview, so only
			 * enable permissions that the application intentionally delegates to its
			 * web content. This option does not affect CEF webviews.
			 *
			 * @example ["camera", "microphone"]
			 * @default []
			 */
			autoGrantPermissions?: WindowsWebView2Permission[];

			/**
			 * Path to an application icon in ICO or PNG format. PNG input is
			 * converted to ICO by Hutch.
			 * Used for the installer/extractor wrapper, desktop shortcuts, and taskbar
			 * Should include multiple sizes (16x16, 32x32, 48x48, 256x256) for best results
			 * @example "assets/icon.ico"
			 */
			icon?: string;
		};

		/**
		 * Linux-specific build configuration
		 */
		linux?: {
			/**
			 * For canary and stable, emit an unpacked -portable folder without
			 * install registration or direct updates. Run bin/launcher inside it.
			 * Choose either portable packaging or flatpak.enabled for a release.
			 * Dev builds ignore this option.
			 */
			packageTarget?: "portable";

			/**
			 * Bundle CEF (Chromium Embedded Framework) instead of using GTKWebKit
			 * Recommended on Linux for advanced layer compositing features
			 * @default false
			 */
			bundleCEF?: boolean;

			/**
			 * Bundle Dawn (WebGPU) for GPU-native rendering. Also ships the
			 * Electrobun UI engine (electrobun/main/ui) for this platform.
			 * @default false
			 */
			bundleWGPU?: boolean;

			/** Include Thunder app surfaces in the Spark runner. GPU UI remains available.
			 * @default true
			 */
			bundleThunder?: boolean;


			/**
			 * Default renderer for webviews when not explicitly specified
			 * @default 'native'
			 */
			defaultRenderer?: "native" | "cef";

			/**
			 * Emit an expanded Flatpak-builder recipe alongside the normal Linux
			 * artifacts. This is an opt-in packaging MVP: Hutch writes a manifest
			 * and `/app` payload but does not invoke `flatpak-builder`.
			 */
			flatpak?: {
				/** Enable Flatpak recipe generation. @default false */
				enabled: boolean;

				/** Output directory relative to `build.artifactFolder`. @default "flatpak" */
				outputPath?: string;

				/** Flatpak runtime identifier. @default "org.freedesktop.Platform" */
				runtime?: string;

				/** Flatpak runtime branch. @default "25.08" */
				runtimeVersion?: string;

				/** Flatpak SDK identifier. @default "org.freedesktop.Sdk" */
				sdk?: string;

				/** Override the manifest's default sandbox finish arguments. */
				finishArgs?: string[];
			};

			/**
			 * Custom Chromium command-line flags to pass to CEF during initialization.
			 * Keys are flag names without the "--" prefix.
			 * - `true` — add a switch-only flag
			 * - `"value"` — add a flag with a value
			 * - `false` — remove a default flag set by Electrobun
			 *
			 * CEF remote debugging is automatic for dev builds and disabled by
			 * default for packaged builds. Set `"remote-debugging-port"` to a
			 * string port to opt in, or `false` to disable it explicitly.
			 *
			 * @example
			 * ```typescript
			 * chromiumFlags: {
			 *   "disable-gpu": false,               // remove Electrobun's default --disable-gpu
			 *   "remote-debugging-port": "9333",    // --remote-debugging-port=9333
			 * }
			 * ```
			 */
			chromiumFlags?: Record<string, string | boolean>;

			/**
			 * Path to application icon (PNG format recommended)
			 * Used for desktop entries, window icons, and taskbar
			 * Should be at least 256x256 pixels for best results
			 * @example "assets/icon.png"
			 */
			icon?: string;
		};
	};

	/**
	 * Runtime behaviour configuration.
	 * These values are copied into build.json and available to the main process at runtime.
	 * You can add arbitrary keys here and access them via BuildConfig.
	 */
	runtime?: {
		/** Arguments passed to Bun before main.js, one token per string. Ignored for AOT and other runtimes. */
		bunFlags?: string[];
		/**
		 * Default activation for newly created BrowserWindows. Explicit window activate options override it.
		 * Set false for dev builds to keep editor focus during watch-mode relaunches. @default true
		 */
		activateOnLaunch?: boolean;
		/**
		 * Quit the application when the last BrowserWindow is closed.
		 * @default true
		 */
		exitOnLastWindowClosed?: boolean;
		/**
		 * WebView RPC transport. "native" uses native IPC without opening a
		 * localhost RPC listener. The default "websocket" retains native fallback.
		 */
		rpcTransport?: "websocket" | "native";

		[key: string]: unknown;
	};

	/**
	 * Build scripts configuration
	 */
	scripts?: {
		/**
		 * Script to run before the build starts
		 * Can be a path to a script file
		 */
		preBuild?: string;

		/**
		 * Script to run after build completes
		 * Can be a path to a script file
		 */
		postBuild?: string;

		/**
		 * Script to run after the app is wrapped (macOS .app bundle created)
		 * Can be a path to a script file
		 */
		postWrap?: string;

		/**
		 * Script to run after packaging is complete
		 * Can be a path to a script file
		 */
		postPackage?: string;
	};

	/**
	 * Release and distribution configuration
	 */
	release?: {
		/** First-run installer presentation. Installation and updates remain managed. */
		installer?: {
			/**
			 * Show extraction/installation progress. Set false to suppress the Setup
			 * window during successful installation; failures still show an error.
			 * @default true
			 */
			showProgress?: boolean;
		};
		/** Publish and resolve releases through Electrobun Managed Deploys. */
		managed?: {
			appId: string;
			/** Advanced endpoint override for staging/local testing. Defaults to Electrobun's hosted service. */
			apiUrl?: string;
		};
		/**
		 * Direct updates are the default. External stores and package managers
		 * own updates when set to external; none disables the updater entirely.
		 */
		updateAuthority?: "direct" | "external" | "none";
		/**
		 * Base URL for artifact distribution (e.g., S3 bucket, GitHub Releases)
		 * Used for auto-updates and patch generation. With release.managed,
		 * this is an optional verified custom HTTPS origin (no path). Matching
		 * Insights configuration uses that origin unless insights.apiUrl is set.
		 */
		baseUrl?: string;
		/** Optional self-hosted release variant. Use 1–32 ASCII letters, digits or underscores. */
		feedName?: string;
		/** HTTP proxy for installed apps without a proxy environment. Never include credentials. */
		updateProxy?: string;
		/**
		 * Generate delta patch files by diffing against the previous release.
		 * Disable to skip patch generation for local canary/stable testing.
		 * @default true
		 */
		generatePatch?: boolean;
		/**
		 * Emit an additional native command-line installer for unattended installs.
		 * It downloads the existing full update archive, verifies its checksum,
		 * and installs without opening installer UI or launching the application.
		 * Requires direct updates and a public HTTPS release host.
		 */
		headlessInstaller?: {
			enabled: boolean;
			/**
			 * Public application settings embedded in the distributed installer.
			 * Never put credentials here. Per-install settings can be passed using
			 * --settings-file or --settings-stdin and override these defaults.
			 * The application owns the meaning of every setting.
			 */
			defaults?: Record<string, InstallerJSONValue>;
		};
	};

	/** Electrobun Insights works independently of release hosting and updates. */
	insights?: {
		appId: string;
		/** Advanced endpoint override for staging/local testing. Defaults to Electrobun's hosted service. */
		apiUrl?: string;
		/** Defaults to false. Set true to collect automatically, or opt in at runtime. */
		enabled?: boolean;
	};
}

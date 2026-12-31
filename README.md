<p align="center">
  <a href="https://electrobun.dev/electrobun/"><img src="https://github.com/blackboardsh/electrobun/assets/75102186/8799b522-0507-45e9-86e3-c3cfded1aa7c" alt="Logo" height=170></a>
</p>

<h1 align="center">Electrobun</h1>

Build fast, compact, cross-platform desktop apps with TypeScript, Zig, Rust, Go,
or Odin.

[**Quick start**](https://docs.electrobun.dev/electrobun/guides/quick-start/) ·
[Documentation](https://docs.electrobun.dev/electrobun/) ·
[**Sponsor Electrobun**](https://github.com/sponsors/YoavCodes)

- **[Electrobun Cloud](https://electrobun.dev/cloud/)** — Publish updates from CI and see which app versions people use on each platform. [Compare plans](https://electrobun.dev/pricing/).
- **[App Directory](https://apps.electrobun.dev/)** — Explore apps built with Electrobun or [list yours for free](https://apps.electrobun.dev/).
- **[Enterprise Support](https://electrobun.dev/enterprise/)** — Get priority review for bug reports and feature requests on any plan.

You can ship updates from [any static HTTPS host](https://docs.electrobun.dev/electrobun/guides/updates/#static-release-hosting)
or use [Managed Deploys](https://docs.electrobun.dev/electrobun/guides/managed-deploys/).
[Insights](https://docs.electrobun.dev/electrobun/guides/insights/) works with either option.
Already shipping? See the [migration guide](https://docs.electrobun.dev/electrobun/guides/migrate-to-managed-deploys/).

[![CI powered by Namespace](https://namespace.so/oss/badge.svg)](https://namespace.so/github-actions/?utm_source=oss&utm_campaign=electrobun)

## Sponsors and backers

<!-- electrobun:sponsors:start -->
<!-- electrobun:sponsors:end -->

Thank you to [our backers](https://github.com/blackboardsh/electrobun/blob/main/BACKERS.md)
and everyone who supports Electrobun privately. [Sponsor Electrobun on GitHub](https://github.com/sponsors/YoavCodes)
to help fund bug fixes, cross-platform testing, and documentation.

## Get started

Install Hutch on **macOS or Linux**:

```sh
curl -fsSL https://artifacts.electrobun.dev/hutch/install.sh | sh
```

Or on **Windows PowerShell**:

```powershell
& ([scriptblock]::Create((irm https://artifacts.electrobun.dev/hutch/install.ps1)))
```

Then open the template picker. Restart your terminal first if `hutch` isn't found.

```sh
hutch electrobun init
```

Already use Bun or npm? You can start with either command instead:

```sh
bunx electrobun init
# or
npx electrobun init
```

Choose a template, then follow the
[Quick Start](https://docs.electrobun.dev/electrobun/guides/quick-start/#run-the-app)
to run your app.

## What is Electrobun?

Electrobun aims to be a complete **solution-in-a-box** for building, updating, and shipping fast, compact, cross-platform desktop applications written in TypeScript.
The [Hello Spark preview](templates/spark-hello-world) is the first starter in the Spark-enabled catalog. Use a matching Hutch and Electrobun devkit to build an AssemblyScript main process with native GPU UI, Thunder and Thumper.

Hutch is the native build and workspace CLI. Bun is Electrobun's default JavaScript runtime. Cottontail is an experimental JSC-based alternative. Electrobun's platform layer combines Zig, Objective-C, and C++.

Explore [Electrobun](https://electrobun.dev/electrobun/) and read the
[documentation](https://docs.electrobun.dev/electrobun/) for API references,
guides, and examples.

Published templates include the Electrobun version they were tested with. Hutch
manages the SDKs and toolchains needed to build them. See the
[Hutch guide](https://docs.electrobun.dev/electrobun/guides/hutch/) for
project configuration and version management.

For standalone TypeScript checks, install the exact `electrobun` version pinned
in `hutch.config.ts` alongside `@types/bun` as development dependencies. Use
`moduleResolution: "bundler"`. The npm package includes SDK declarations only.
If your tsconfig extends `./.hutch/devkit/tsconfig.json`, run
`hutch electrobun prepare` first. Those generated paths take precedence over
npm declarations. Running the app still requires the Hutch devkit.

Hutch's built-in npm-compatible resolver installs JavaScript dependencies by
default and writes `hutch.lock`; `hutch pm exec` runs project-local package
binaries. A project's `hutch.config.ts` may instead select npm, Bun, pnpm, Yarn,
or a custom executable, and Hutch delegates package operations to that explicit
choice. Package management is independent of whether the app's main process
runs on Cottontail or Bun.

Don't miss our:
- self-extracting bundles that use Zstandard compression for compact distributables
- a Zig-optimized BSDIFF implementation that can produce kilobyte-scale updates
- `bundleCEF` flag to bundle and pin Chromium for those that want that tradeoff of consistency over file size
- `bundleWGPU` that lets you use Bun Typescript -> WGPU to control a native GPU surface without a webview
- Our Three.js and Babylon.js adapters that work directly in the Bun main process
- Our `<electrobun-webview>` and `<electrobun-wgpu>` HTML elements that let you composite isolated webviews and native GPU surfaces into your UIs
- so much more.

**Project Goals**

- Write typescript for the main process and webviews without having to think about it.
- Isolation between main and webview processes with fast, typed, easy to implement RPC between them.
- Small self-extracting app bundles when using the system webview
- Small updates that use binary patches before falling back to a compressed full download
- Provide everything you need in one tightly integrated workflow to start writing code in 5 minutes and distribute in 10.

## Develop with Dash

[Dash](https://electrobun.dev/dash/) is an optional workspace built with
Electrobun. Connect your macOS, Windows, or Linux machines with Dash Desktop,
then use [Dash Web](https://dash.electrobun.dev/) to access their files, Git,
terminals, and coding agents from your browser. You can manage apps directly in
[Electrobun Cloud](https://cloud.electrobun.dev/apps) with any editor or CI setup.

## Apps Built with Electrobun

- [Dash](https://electrobun.dev/dash/) - desktop workspace for files, terminals, scripts, models, and agents across your machines
- [24agents](https://github.com/jhsu/24agents) - Hyperprompter
- [act-track-ai](https://github.com/IrdanGu/act-track-ai) - personal desktop productivity tracker
- [Agents Council](https://github.com/MrLesk/agents-council) - agent-to-agent MCP communication tool for feedback requests
- [ai-wrapped](https://github.com/gulivan/ai-wrapped) - Wrapped-style desktop dashboard for your AI coding agent activity
- [Audio TTS](https://github.com/blackboardsh/audio-tts) - desktop text-to-speech app using Qwen3-TTS for voice design, cloning, and generation
- [aueio-player-desktop](https://github.com/tuomashatakka/aueio-player-desktop) - beautiful, minimal cross-platform audio player
- [bestdiff](https://github.com/tesmond/bestdiff) - a git diff checker with curved connectors
- [burns](https://github.com/l3wi/burns) - a Smithers manager
- [cbx-tool](https://github.com/jebin2/cbx-tool) - desktop app for reading and editing comic book archives (.cbz/.cbr)
- [codlogs](https://github.com/tobitege/codlogs) - search and export local Codex sessions via CLI or desktop app
- [Codex Agents Composer](https://github.com/MrLesk/codex-agents-composer) - desktop app for managing your Codex agents and their skills
- [codex-devtools](https://github.com/gulivan/codex-devtools) - desktop inspector for Codex session data; browse conversations, search messages, and analyze agent activity
- [Cropped](https://www.cropped.app/) - desktop app for resizing, compressing, and cropping images and videos locally
- [Dictate](https://github.com/siddhantparadox/dictate) - Windows dictation app with local and BYOK cloud transcription
- [dev-3.0](https://github.com/h0x91b/dev-3.0) - helps you not get lost while managing multiple AI agents across projects
- [DOOM](https://github.com/blackboardsh/electrobun-doom) - DOOM implemented in 2 ways: bun -> (c doom -> bundled wgpu) and (full ts port bun -> bundled wgpu)
- [electrobun-pdf](https://github.com/GijungKim/electrobun-pdf) - local-first PDF & DOCX editor for opening, annotating, and exporting documents without leaving your machine
- [electrobun-rms](https://github.com/khanhthanhdev/electrobun-rms) - fast Electrobun desktop app template with React, Tailwind CSS, and Vite
- [FLACK](https://github.com/BLCK-B/FLACK) - local audio player for Windows
- [gloomberb](https://gloom.sh) - financial terminal for the rest of us
- [golb](https://github.com/chrisdadev13/golb) - desktop AI coding workspace built with React, Vite, and Tailwind
- [GOG Achievements GUI](https://github.com/timendum/gog-achievements-gui) - desktop app for managing GOG achievements
- [groov](https://github.com/laurenzcodes/groov) - desktop audio deck monitor
- [Guerilla Glass](https://github.com/okikeSolutions/guerillaglass) - open-source cross-platform creator studio for fast Record -> Edit -> Deliver workflows
- [Invoke](https://getinvoke.com) - macOS UI automation & shortcut platform
- [Marginalia](https://github.com/lars-hoeijmans/Marginalia) - a simple note taking app
- [MarkBun](https://github.com/xiaochong/markbun) - fast, beautiful, Typora-like markdown desktop editor
- [md-browse](https://github.com/needle-tools/md-browse) - a markdown-first browser that converts web pages to clean markdown
- [moop](https://github.com/zrubinrattet/moop/) - desktop app for batch image optimization for the web
- [Oursum](https://github.com/CarthyWorks/oursum) - private, offline-first personal expense tracker for importing, categorizing, and splitting transactions
- [Patchline](https://github.com/adwaithks/Patchline) - lightweight desktop Git client for reading patches and line diffs, then staging and committing changes
- [peekachu](https://github.com/needle-tools/peekachu) - password manager for AIs; store secrets in your OS keychain and scrub output so AI assistants never see actual values
- [PiBun](https://github.com/khairold/pibun) - desktop GUI for the Pi coding agent with chat, terminal, git integration, and plugin system
- [qCodelicious](https://github.com/rafaelsouzars/qcodelicious) - a simple code editor
- [Quiver](https://ataraxy-labs.github.io/quiver/) - desktop app for GitHub PR reviews, merge conflict resolution, and AI commit messages
- [Sideleaf](https://sideleaf.xyz/) - simple Markdown and text editor with previews and notes
- [StoryForge](https://github.com/StoryForgeApp/StoryForge) - desktop app for Vintage Story players to switch between game versions, modpacks, servers, and accounts
- [tokenpass-desktop](https://github.com/b-open-io/tokenpass-desktop) - desktop app that runs the Sigma Identity stack locally for Bitcoin-backed authentication
- [Toonflow](https://github.com/HBAI-Ltd/Toonflow-app) - AI video creation app with scriptwriting, storyboarding, and image and video generation on an infinite canvas
- [Upkeep](https://github.com/lcestou/upkeep) - Linux tray app that keeps the apps your package manager misses up to date: AppImages, release binaries, .deb and .rpm files, source builds and self-updating CLI tools
- [VibesOS](https://github.com/popmechanic/VibesOS) - A GUI for Claude Code that makes it easy to vibe code simple, un-hackable apps
- [VoiceVault](https://github.com/PJH720/VoiceVault) - AI-powered voice recorder with transcription, summarization, and RAG search
- [warren](https://github.com/Loa212/warren) - open-source, peer-to-peer terminal mesh for accessing your machines from any device without SSH keys or config files
- [whatsapp-reminder](https://github.com/FatahChan/whatsapp-reminder) - managed scheduled WhatsApp messages

### Video Demos

[![Audio TTS Demo](https://img.youtube.com/vi/Z4dNK1d6l6E/maxresdefault.jpg)](https://www.youtube.com/watch?v=Z4dNK1d6l6E)

[![Co(lab) Demo](https://img.youtube.com/vi/WWTCqGmE86w/maxresdefault.jpg)](https://www.youtube.com/watch?v=WWTCqGmE86w)

[![DOOM Demo](https://github.com/user-attachments/assets/6cc5f04a-6d97-4010-b65f-3f282d32590c)](https://x.com/YoavCodes/status/2028499038148903239?s=20)

## Star History

<p align="center">
  <img src="https://raw.githubusercontent.com/blackboardsh/electrobun/main/.github/assets/star-history-v1.jpg" alt="Electrobun star history four weeks after the v1 launch">
  <br>
  <em>star history 4 weeks after v1 launch</em>
</p>

## Contributing
Electrobun is one piece of a vision I'm building. I'm optimizing for focus and execution. Issues and PRs can be used to share ideas, but there should be no expectation that I will review, respond to, or merge them.

Ways to get involved:

- Read the [Contribution guidelines](https://github.com/blackboardsh/electrobun/blob/main/CONTRIBUTING.md)
- Follow us on X for updates <a href="https://twitter.com/GetElectrobun">@GetElectrobun</a> and <a href="https://twitter.com/YoavCodes">@YoavCodes</a> or on bluesky <a href="https://bsky.app/profile/yoav.codes">@yoav.codes</a>
- Join the conversation on <a href="https://discord.gg/ueKE4tjaCE">Discord</a>
- Create and participate in Github issues and discussions
- Let me know what you're building with Electrobun

## Development Setup
Building apps with Electrobun is as easy as installing Hutch and running `hutch electrobun init`.

**This section is for building Electrobun from source locally in order to contribute fixes to it.**

### Prerequisites

Install Hutch globally before building Electrobun:

```bash
curl -fsSL https://artifacts.electrobun.dev/hutch/install.sh | sh
```

On Windows PowerShell:

```powershell
& ([scriptblock]::Create((irm https://artifacts.electrobun.dev/hutch/install.ps1)))
```

**macOS:**
- Xcode command line tools
- cmake (install via homebrew: `brew install cmake`)

**Windows:**
- Visual Studio Build Tools or Visual Studio with C++ development tools
- cmake

**Linux:**
- build-essential package
- cmake
- webkit2gtk and GTK development packages

On Ubuntu/Debian based distros: `sudo apt install build-essential cmake pkg-config libgtk-3-dev libwebkit2gtk-4.1-dev libayatana-appindicator3-dev libpipewire-0.3-dev librsvg2-dev`

Linux applications also require the corresponding GTK 3, WebKitGTK 4.1,
Ayatana AppIndicator, and librsvg runtime packages on end-user systems. See the
[cross-platform development guide](https://docs.electrobun.dev/electrobun/guides/cross-platform-development/#linux-runtime-packages)
for distro-specific install commands. The launcher reports the exact missing
shared library when these dependencies are unavailable.
Wayland screen-region capture additionally requires a working desktop portal,
PipeWire, and the `libpipewire-0.3.so.0` runtime library (provided by
`libpipewire-0.3-0`, or `libpipewire-0.3-0t64` on newer Ubuntu/Debian releases).

### First-time Setup

```bash
git clone --recurse-submodules https://github.com/blackboardsh/electrobun.git
cd electrobun/package
npm ci
hutch dev:clean
```

### Development Workflow

```bash
# All commands are run from the /package directory
cd electrobun/package

# After making changes to source code
hutch dev

# Exercise one repository template against the same local package/dist
hutch dev:template hello-world

# If you need a completely fresh start
hutch dev:clean
```

`hutch dev` builds `package/dist` and runs Kitchen against that local
Electrobun devkit. Running `hutch dev` directly from `kitchen/` continues to
use the Electrobun version pinned in `kitchen/hutch.config.ts`.

`hutch dev:template <template-name>` builds the same local devkit, runs the
template's configured dependency installation, and starts its `dev` task against
those local bytes. Repository templates stay unpinned for this workflow; the
release publisher injects the shipped Electrobun version into each staged
template archive.

The native build generates `package/src/native/compile_flags.txt` from the
compiler flags resolved for the current machine. clangd-compatible editors
discover it automatically; rerun the build after changing native dependencies
or system toolchains.

With sibling `jsc`, `cottontail`, `dash-cloud`, and `electrobun` checkouts, use
`--local` to additionally build and select the local JSC, Cottontail, and Hutch
layers:

```bash
hutch dev --local
```

The first Hutch is globally installed. Stack preparation explicitly selects the
completed local Hutch engine and Cottontail build for the remainder of the
command.

### Additional Commands

All commands are run from the `/package` directory:

- `hutch dev:canary` - Build and run kitchen sink in canary mode
- `hutch dev:template <template-name>` - Build and run one template against the local devkit
- `hutch build:dev` - Build Electrobun in development mode
- `hutch build:release` - Build Electrobun in release mode

### Debugging

**macOS:** Use `lldb <path-to-bundle>/Contents/MacOS/launcher` and then `run` to debug release builds

## Platform Support

| OS | Status |
|---|---|
| macOS 14+ (Apple Silicon and Intel x64) | Official |
| Windows 11+ x64 | Official |
| Windows 11+ ARM64 | Beta |
| Ubuntu 24.04+ | Official |
| Other Linux distros (gtk3, webkit2gtk-4.1) | Community |
| Raspberry Pi | Unofficial fork: [kortexa-ai/electrobun (linux-wpe)](https://github.com/kortexa-ai/electrobun/tree/kortexa/linux-wpe) — follow the author [@francip](https://x.com/francip/status/2050149256053539059?s=20) |

Windows ARM64 supports JavaScript, Zig, Rust, and Go main processes with the
system webview or CEF. Odin is currently unavailable on this target.

const renderer = process.env.ELECTROBUN_NATIVE_RPC_RENDERER;
const mainProcess = process.env.ELECTROBUN_NATIVE_RPC_MAIN ?? "bun";
const name = process.env.ELECTROBUN_NATIVE_RPC_NAME;
if (!name || !["native", "cef"].includes(renderer ?? "")) throw new Error("Native RPC fixture environment is missing");
if (!["bun", "cottontail"].includes(mainProcess)) throw new Error("Unsupported native RPC fixture main process");

export default {
  app: { name, identifier: `dev.example.${name.toLowerCase()}`, version: "0.0.0" },
  runtime: { rpcTransport: "native", exitOnLastWindowClosed: false },
  build: {
    mainProcess,
    bun: { entrypoint: "src/main.ts", aot: process.env.ELECTROBUN_NATIVE_RPC_AOT === "1" },
    cottontail: { entrypoint: "src/main.ts" },
    views: { main: { entrypoint: "src/view.ts" } },
    copy: { "src/index.html": "views/main/index.html" },
    mac: { bundleCEF: renderer === "cef", bundleWGPU: false, codesign: false, notarize: false, chromiumFlags: { "remote-debugging-port": false } },
    linux: { bundleCEF: renderer === "cef", bundleWGPU: false, chromiumFlags: { "remote-debugging-port": false } },
    win: { bundleCEF: renderer === "cef", bundleWGPU: false, chromiumFlags: { "remote-debugging-port": false } },
  },
};

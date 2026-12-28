export default {
  app: { name: "BunViewProbe", identifier: "dev.electrobun.perf.bunview", version: "1.0.0" },
  release: { generatePatch: false },
  runtime: { rpcTransport: "native" },
  build: {
    mainProcess: "bun",
    bun: { entrypoint: "main.ts" },
    views: { mainview: { entrypoint: "view.ts" } },
    copy: { "view.html": "views/mainview/index.html" },
    linux: { bundleCEF: false, defaultRenderer: "native" },
  },
};

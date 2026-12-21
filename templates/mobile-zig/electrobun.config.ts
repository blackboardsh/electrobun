import type { ElectrobunConfig } from "electrobun";

export default {
  app: {
    name: "Tally · Zig",
    identifier: "dev.electrobun.mobile.zig",
    version: "0.0.1",
  },
  build: {
    mainProcess: "zig",
    mobile: { entrypoint: "src/main.zig", webview: "index.html" },
  },
} satisfies ElectrobunConfig;

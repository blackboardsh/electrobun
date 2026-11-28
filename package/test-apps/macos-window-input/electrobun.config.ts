export default {
  app: {
    name: "Electrobun Window Input Probe",
    identifier: "dev.electrobun.tests.window-input-os",
    version: "1.0.0",
  },
  runtime: { exitOnLastWindowClosed: false },
  build: {
    mainProcess: process.env.ELECTROBUN_WINDOW_INPUT_RUNTIME ?? "bun",
    bun: { entrypoint: "src/main.ts" },
    cottontail: { entrypoint: "src/main.ts" },
    mac: { bundleCEF: false, bundleWGPU: false, codesign: false, notarize: false },
  },
};

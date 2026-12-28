export default {
  app: { name: "Thunder Shadows", identifier: "dev.electrobun.thunder.shadows", version: "0.0.1" },
  build: { mainProcess: "spark", spark: { entrypoint: "main.ts", managedUpdateControls: true }, mac: { bundleThunder: true }, win: { bundleThunder: true }, linux: { bundleThunder: true } }
}

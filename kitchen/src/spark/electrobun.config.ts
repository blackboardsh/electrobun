import type { ElectrobunConfig } from "electrobun"

export default {
  app: {
    name: "Spark Kitchen",
    identifier: "dev.electrobun.kitchen.spark",
    version: "0.0.1",
  },
  build: {
    mainProcess: "spark",
    spark: { entrypoint: "main.ts" },
    copy: { "assets": "assets", "pages": "views/mainview" },
  },
} satisfies ElectrobunConfig

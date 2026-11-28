import type { RPCSchema } from "electrobun/main";

export const LARGE_PAYLOAD = "native-\u{1F680}-\u65E5\u672C\u8A9E-".repeat(100_000);
export const BURST_COUNT = 64;

export type NativeRPC = {
  bun: RPCSchema<{
    requests: {
      echo: { params: string; response: string };
      fail: { params: undefined; response: void };
      hostChecks: { params: { generation: number }; response: boolean };
      complete: { params: { generation: number; queued: number; socketAttempts: number }; response: boolean };
    };
    messages: {
      beforeClient: { generation: number };
      burst: { generation: number; index: number };
      failed: { message: string };
    };
  }>;
  webview: RPCSchema<{
    requests: {
      echo: { params: string; response: string };
      fail: { params: undefined; response: void };
      burstSummary: { params: undefined; response: number[] };
    };
    messages: {
      queued: { generation: number };
      burst: { generation: number; index: number };
    };
  }>;
};

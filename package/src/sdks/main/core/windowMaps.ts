// Shared without importing the window constructors from their own views.
import type { BrowserWindow } from "./BrowserWindow";
import type { GpuWindow } from "./GpuWindow";
import type { RPCWithTransport } from "../../../shared/rpc";

export const BrowserWindowMap: Record<number, BrowserWindow<RPCWithTransport, boolean>> = {};
export const GpuWindowMap: Record<number, GpuWindow> = {};

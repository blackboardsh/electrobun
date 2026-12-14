// Hop desktop bindings. Shared application logic can omit this module.
@external("hop", "window")
export declare function window(title: string): void
@external("hop", "tray")
export declare function tray(label: string): void
@external("hop", "signal")
export declare function signal(name: string, value: f64): void

// Handlers are named zero-argument exports. Re-registering a handler
// updates its existing menu entry without changing the order.
@external("hop", "trayItem")
export declare function trayItem(label: string, handler: string): void
@external("hop", "trayCheckbox")
export declare function trayCheckbox(label: string, handler: string, checked: bool): void

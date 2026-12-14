// Hop desktop bindings. Shared application logic can omit this module.
@external("hop", "window")
export declare function window(title: string): void
@external("hop", "tray")
export declare function tray(label: string): void
@external("hop", "signal")
export declare function signal(name: string, value: f64): void

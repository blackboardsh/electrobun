# Running a declared helper from Go

Call `core.StartSidecar` on a worker goroutine. A name resolves through the packaged manifest. Arguments are separate strings, including spaces and Unicode. Supply only environment keys allowed by the manifest. No shell command, executable path or working directory comes from the caller.

This example runs a declared `indexer` that reads no input. It consumes both streams concurrently, retaining at most one 16 KiB block per stream in Go. The consumer must finish with each block before returning or copy it. The two consumers can run concurrently.

```go
func index(core *electrobun.Core, consume func(electrobun.SidecarStream, []byte)) (electrobun.SidecarExit, error) {
    child, err := core.StartSidecar(electrobun.SidecarOptions{
        Name: "indexer",
        Args: []string{"résumé draft.txt"},
    })
    if err != nil {
        return electrobun.SidecarExit{}, err
    }
    defer child.Release()
    if err := child.CloseInput(); err != nil {
        return electrobun.SidecarExit{}, err
    }

    drain := func(stream electrobun.SidecarStream) error {
        buf := make([]byte, 16<<10)
        for {
            n, err := child.ReadOutput(stream, buf)
            if err == nil {
                consume(stream, buf[:n])
                continue
            }
            if errors.Is(err, electrobun.SidecarWouldBlock) {
                err = child.WaitReady(stream)
                if err == nil {
                    continue
                }
            }
            if errors.Is(err, electrobun.SidecarClosed) {
                return nil
            }
            return err
        }
    }
    done := make(chan error, 2)
    go func() { done <- drain(electrobun.SidecarStdout) }()
    go func() { done <- drain(electrobun.SidecarStderr) }()
    exit, err := child.Wait(30_000)
    if err != nil {
        _ = child.Cancel()
    }
    return exit, errors.Join(err, <-done, <-done)
}
```

For a helper that accepts stdin, start the two drain workers first. Submit a nonempty block with `n, err := child.WriteInput(data)`, advance by `n`, and keep the remaining suffix. On `SidecarWouldBlock`, wait with `child.WaitReady(electrobun.SidecarStdin)` before retrying. Finish with `CloseInput` to deliver EOF after pending writes.

A successful wait reports a termination kind and code, including nonzero exits. It can return before the final output bytes arrive. `Wait(0)` checks once without blocking. A positive timeout expiring returns `SidecarWouldBlock` and leaves the helper running. Cancel discards pending I/O. Release invalidates the handle and joins the workers, terminating the helper if needed. The Core supervisor also cleans up on approved shutdown.

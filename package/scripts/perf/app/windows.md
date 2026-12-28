# Packaged Spark on Windows

Use a native x64 or ARM64 MSVC developer shell with a current Windows SDK, Python,
Node, pinned Zig and a trusted matching Windows devkit. The runner compiles the
small probe once in the benchmark's temporary directory. Both guest modes run by
default.

```powershell
cd package/scripts/perf/app
python -B -m unittest windows_test
python studio.py --devkit C:\kit --samples 5 --idle-seconds 10
python studio.py --devkit C:\kit --samples 5 --cpu --input
python studio.py --devkit C:\kit --samples 5 --cpu --editor
```

The host needs permission to create a private desktop and nested job. Each trial
launches the packaged launcher suspended, assigns it to a kill-on-close job and
resumes it. The probe never switches the desktop or injects system input. It
accepts only the logged child PID, in its own job, running the expected
`bin/spark.exe`. Input goes directly to the child's visible `ElectrobunUIView`
on that desktop. The probe closes its job and waits for both processes after
sampling. App shutdown performance is outside this trial.

- Launch timings start before CreateProcessW and include job assignment. The
  probe observes spawn, mount and renderer logs via the inherited pipe with
  a nominal 0.5 ms poll interval. In automatic mode, `mounted_view_ms` ends
  when the probe has verified the Spark process, observed `Hop ready` and
  found its visible child HWND. This measures window readiness. Forced CPU
  additionally requires a successful bitmap submission.
- Automatic runs record `evidence.mountMethod = "visible-hwnd-v1"`. Older
  probes waited up to 500 ms for a renderer marker that some kits never
  emitted. History keeps these older runs separate. Use the same current
  probe for both kits to compare view readiness or first interaction.
  `evidence.renderer` reports CPU, D3D12 (possibly WARP), mixed if both
  appeared, or unknown. `evidence.startupMarkers` holds timestamps observed
  by the readiness check. `evidence.lateRenderers` lists backends first
  observed when draining the log after the workload. Late markers have
  no reliable submission timestamp.
- A visible window can precede the first layout. In automatic input and
  editor runs, the driver sends pointer moves over the real button or text
  area at nominal 4 ms intervals until the guest confirms a hit via its
  title. `hit_ready_ms` measures launch to that reply, including polling
  and title dispatch. The same guest runs on both kits. It responds to
  the pointer once and never changes the click or edit sequence. The
  driver fails after 3 s without a hit. It sends each click or edit once.
  The software probe retains its existing bitmap readiness check and
  uses the original guest. Compare results within one mode and workload.
- Studio samples kernel plus user time of the child after settling. 100% is one
  busy core. Extend idle intervals for the coarse Windows process-time counters.
  `rss_bytes` is the working set, `private_commit_bytes` includes private pages
  that may be nonresident. Memory is sampled at the end of the idle interval.
- The button and editor guests acknowledge each event by changing the window
  title. Each observation sends a bounded `WM_GETTEXT` to the window owner.
  Latency includes synchronous input delivery, guest work and the title request.
  The initial title read allows 3 s for the first draw. Each input has its own
  3 s deadline shared by delivery and all title reads. Only the previous title
  permits another read. An unexpected reply immediately fails the trial. Compare samples
  tagged `evidence.ackMethod = "wm-gettext-v1"` separately from older cached
  caption measurements, which could race an update as the title grew.
  The first acknowledgement measures launch to interaction. Twenty
  subsequent durations form the steady series, with a nominal 33 ms pause after
  each reply. `evidence.ackSinceLaunchMs` includes every acknowledgement.
- The editor navigates from the beginning to entry 1000 with directed key
  messages, then sends WM_CHAR. `caret_ready_ms` includes this navigation from
  launch, as does `first_edit_ack_ms`. Compare steady edits separately. The
  guest validates the edited document before acknowledging each insertion.

These measurements do not establish GPU execution time, scanout, physical
input latency or the behavior of an unobscured interactive desktop.

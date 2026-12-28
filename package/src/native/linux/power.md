# Linux power support

The GTK thread reads UPower's system source and aggregate DisplayDevice, plus
login1's PreparingForSleep capability and the calling process's session
LockedHint. These are optional desktop reports. A UPS or missing battery
device contributes no battery fields. LockedHint is advisory. If logind
cannot map this process to a session the lock field remains unknown.

The first snapshot or subscription contacts the system bus synchronously.
A subscription keeps GDBus proxies and uses cached properties and signals
until detached. Missing daemons are never started. Applications needing
repeated reads should subscribe once and use the cached snapshots.

- Kind 1 requests the logind **idle** lock. This prevents logind's configured
  IdleAction, not an independent desktop power manager's timers.
- Kind 2 requests GNOME SessionManager's **idle** flag, which prevents the
  session becoming idle and thus its idle display and suspend actions.
  It can also defer GNOME's automatic screen lock. The scope is one private
  D-Bus connection per successful claim. Other desktops may lack this API.

Neither kind requests a lock against explicit suspend or manual screen lock.
Neither survives a restart of the manager granting it. Release each token
when the activity ends. The native release consumes its private resource
even after GTK quits.

Run `bash package/src/native/linux/tests/run_power.sh` with GLib/GIO,
pkg-config, C++17 and dbus-run-session. A disposable bus stands in for both
the system and session bus. The mock verifies sleep edges, partial state,
synchronous detach and lifetime of both kinds without desktop changes.

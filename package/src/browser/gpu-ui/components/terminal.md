# Terminal controller

`Terminal` consumes PTY output, tracks the visible cells, and sends user input back to a PTY. It has no DOM, network, clipboard or process permissions. The host provides an authenticated PTY connection and a fixed-width font.

```js
import { Terminal } from './terminal.js'

const terminal = new Terminal({
  cols: 80, rows: 24, lineHeight: 18,
  onData: text => pty.write(text),
  onChange: screen => renderTextRows(screen.lines(), screen.cursor),
})
pty.onData(chunk => terminal.write(chunk))
```

- Pass raw UTF-8 byte chunks or decoded strings to `write`. Keep a single controller per session. Escape sequences and UTF-8 characters may span chunks.
- Use `lines()` as **text**. Never interpolate PTY output as markup. Each trailing space is trimmed. Pad rows as needed. `cursor` gives zero-based viewport cell coordinates `{x, y, visible}`.
- On a focused surface, call `key(event.key, event)` and consume the event if it returns true. Send explicit user pastes with `paste(text)`. Multiline input can execute commands when the shell has bracketed paste off. Ask before pasting untrusted commands.
- `scroll(deltaPixels)` accepts signed vertical wheel motion. Positive motion advances toward newer lines. `lineHeight` defaults to 18.
- Call `resize(cols, rows)` and send the resulting `terminal.cols` and `terminal.rows` to the remote PTY. The controller clips long lines on shrink. It limits the display to 512 columns and 256 rows. Scrollback defaults to 2,000 rows, capped at 10,000 rows and 524,288 cells.
- `onData` receives strings including keyboard escapes and terminal status replies. Encode to UTF-8 if the transport requires bytes. Keep PTY writes asynchronous. `onChange` fires once per decoded chunk or viewport change. A renderer can coalesce redraws on the next frame.

This is a text-only VT subset for interactive shells. It supports cursor motion, delayed wrapping, editing, margins, alternate screen, application cursor keys and bracketed paste. It discards color and style, OSC metadata, clipboard escapes and graphics. Unicode character widths are approximate. Full-screen programs relying on mouse reporting, custom tab stops, exact emoji cluster widths or complete xterm behavior may display incorrectly.

Run `node --test terminal.test.mjs` in this directory.

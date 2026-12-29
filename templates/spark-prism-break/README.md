# Prism Break

Clear five glass mosaics above a wireframe valley. Run `hutch run dev` to play
and `hutch run build` to package the Spark app.

## Play

Move the mouse or use **←** and **→** (or **A** and **D**) to aim. The dots
show the launch angle. Click or tap the playfield to serve and drag to steer.
With the playfield focused, **Space** launches, pauses, resumes or advances
to the next stage. The button below the field does the same. The circular
arrow restarts the game.

- Hit near the middle of the paddle for a steep return. Its tips send the ball sideways.
- Stars blast nearby bricks. Hitting another star in the blast extends the chain.
- Reach the ceiling to charge the ball. The pink trail means the next brick you hit will blast its neighbors, too.
- Each brick before the next paddle hit scores 100 more points, up to 900 per brick.
- Start with three hearts. Clear a stage to recover one, up to three.
- The best score on wide screens lasts until you close the game.

## Remix

Open `main.ts` and change the last row of `firstLevel` from `"......p......"`
to `"*************"`. Run the game again. The pink tip becomes a full row
of gold stars. Launch from the middle to set off a chain reaction.

Each string draws one row. A dot leaves a gap. Lowercase letters select the
cut of the glass and the color of its sparks. Uppercase letters make stars
with matching flares. Use `*` as a shortcut for `Y`.

| Red | Orange | Gold | Green | Cyan | Blue | Violet | Pink |
| --- | --- | --- | --- | --- | --- | --- | --- |
| `r` | `o` | `y` | `g` | `c` | `b` | `v` | `p` |

The board takes the first eight rows and the first 13 characters of each.
Short rows are centered. Unknown marks leave gaps. A blank stage gets a
line of seven stars so you can still play through it.

Two settings just below the map change the physics.

- Set `PADDLE_WIDTH` to `312` to double the size of the paddle and its catching area.
- Set `LAUNCH_SPEED` to `224` to halve the first serve's speed. Each stage adds
  22 units per second and each paddle hit adds six, up to 604. The ball travels
  faster on tall screens to keep rallies short.

`artwork.ts` draws the wireframe horizon, glass, paddle and lettering once.
`main.ts` places those textures and animates the sparks with one shared
Thunder quad. Edit `view.html` and `style.css` to change the scoreboard and controls.

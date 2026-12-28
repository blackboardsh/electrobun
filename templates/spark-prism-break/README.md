# Prism Break

Clear five glass mosaics over a mountain lake. Run `hutch run dev` to play
and `hutch run build` to package the Spark app.

## Play

Click or tap the playfield to launch. Move the pointer or drag to steer.
With the playfield focused, use **←** and **→** to move and **Space** to
launch, pause, resume, or advance. The button below the lake does the same.
Use the circular arrow to restart from stage one.

- Hit near the middle of the paddle for a steep return. The tips send the ball sideways.
- Stars set off nearby bricks. Hit another star in the blast to extend the chain.
- Each brick before the next paddle hit scores 100 more points, up to 900 per brick.
- Start with three hearts. Clear a stage to recover one, up to three.

## Remix

Open `main.ts` and change the last row of `firstLevel` from `"......p......"`
to `"*************"`. Run the game again. The single pink tip becomes a
full row of gold stars. Launch from the middle to set off a chain reaction.

Each string draws one row. Use a dot for a gap or `*` for a gold star.
Lowercase letters make glass bricks. Uppercase letters make stars in the
same colors.

| Red | Orange | Yellow | Green | Cyan | Blue | Violet | Pink |
| --- | --- | --- | --- | --- | --- | --- | --- |
| `r` | `o` | `y` | `g` | `c` | `b` | `v` | `p` |

The board takes the first eight rows and the first 13 characters of each.
Short rows are centered. Unknown marks leave gaps. A blank stage gets a
line of seven stars so you can still play through it.

Two settings just below the map change the physics.

- Set `PADDLE_WIDTH` to `312` to double the size of the paddle and its catching area.
- Set `LAUNCH_SPEED` to `224` to halve the first serve's speed. Each stage adds
  22 units per second and each paddle hit adds six, up to 604.

`artwork.ts` paints each texture once. The landscape, glass, paddle, particles
and lettering all share one Thunder quad. The desktop interpreter spreads
the initial painting over a few frames. Edit the palette there, or change
the score display and controls in `view.html` and `style.css`.

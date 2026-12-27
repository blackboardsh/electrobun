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

Change the maps at the top of `main.ts`. Each string is one row of 13 tiles.
A space leaves a gap. Digits `0` through `7` choose a color and `A` through
`H` make stars in the same order. For instance, `"   22C2222   "` places
a gold star among six gold tiles.

The simulation runs at 120 steps per second with a cap on elapsed time.
Try tuning the launch speed in `action()`, return angles in `rebound()`,
or blast radius in `shatter()`.

`artwork.ts` paints each texture once. The landscape, glass, paddle, particles
and lettering all share one Thunder quad. The desktop interpreter spreads
the initial painting over a few frames. Edit the palette there, or change
the score display and controls in `view.html` and `style.css`.

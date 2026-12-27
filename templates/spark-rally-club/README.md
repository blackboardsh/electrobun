# Rally Club

A sunny paddle duel for one or two players. Run `hutch run dev` to play and
`hutch run build` to package the Spark app.

## Play

Choose **Solo** or **2 players**. In Solo, click **CPU** to cycle through
Club, Pro and Easy. Click the court to focus it and serve. The first side
to five points wins.

| Player | Move up and down |
| --- | --- |
| Solo, red | Up and Down, or W and S |
| P1, red | W and S, or Left and Right |
| P2, blue | Up and Down |

Drag anywhere on the court in Solo. In a local match, start the drag on
the side you want to control. The other player can use the keyboard.
With the court focused, Space serves, pauses, resumes or replays a match.
Press R to reset, or use the buttons below the court.

Hit with the middle for a straight return. The ends of the paddle cut
sharper angles. Move through the hit to send the ball further up or down.

## Remix

- In `main.ts`, try changing `WIN` from 5 to 7, changing `MAX_SPEED`,
  or tuning the angle in `strike()`. The simulation runs at 120 Hz
  with a limit on how much time a single frame can advance.
- `opponent()` predicts where the ball will cross the paddle after
  bouncing off the sidelines. Adjust its speed and the reaction delay
  in `strike()` to change the challenge.
- `artwork.ts` paints the court, paddles, palm fronds, ball and lettering
  in memory. Thunder uploads each texture once and draws it on one shared
  quad. The court is 1000 by 600 units with Y pointing down.
- `view.html` and `style.css` define the controls and the narrow layout.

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

Open `main.ts` and change `PADDLE_HEIGHT` from `102` to `164`. Run the game
again. Both paddles are visibly taller on the title screen and can return
shots that used to skim past their ends.

Try one more change at a time. Values outside these ranges are clamped.

| Setting | Range | Try |
| --- | --- | --- |
| `PADDLE_HEIGHT` | 40–180 | Set it to 60 for a tighter sweet spot. |
| `POINTS_TO_WIN` | 1–9 | Set it to 1 for a sudden-death match. |
| `PADDLE_SPEED` | 200–1200 | Set it to 900 for faster player movement. |
| `SERVE_SPEED` | 250–850 | Set it to 320 for more time to line up the opening shot. |
| `RETURN_BOOST` | 1–1.5 | Set it to 1.2 for faster rallies. Each hit multiplies speed by this value, adds 15 and caps the result at 1150. |

## How it works

- `step()` advances play at 120 Hz. `strike()` uses the hit position and
  paddle movement to choose a return angle.
- `opponent()` predicts where the ball will cross the paddle after
  bouncing off the sidelines. Adjust its speed and the reaction delay
  in `strike()` to change the challenge.
- `artwork.ts` paints the court, paddles, palm fronds, ball and lettering
  in memory. Thunder uploads each texture once and draws it on one shared
  quad. The court is 1000 by 600 units with Y pointing down.
- `view.html` and `style.css` define the controls and the narrow layout.

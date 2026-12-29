# Tree Studio · Spark

Start with a mature field oak. Select **Field oak** to switch to birch, or
**Summer** to see the same branches in autumn. Drag horizontally to adjust
the wind. The footer shows its direction and strength.

**New seed** generates a different tree. **Regrow** replays growth from the
roots with the current seed. With reduced motion enabled, the tree appears
fully grown and wind changes its lean without continuous swaying.

Run `hutch run dev` to launch or `hutch run build` to package the app.

## Remix

To keep a tree you like, copy its seed from the toolbar into `FIRST_SEED`
at the top of `main.ts`. Try changing `OAK_LIMBS` from 15 to 11 for an airier
crown. Reduce `SUN_X` from 0.87 to 0.45 to bring the light more directly
overhead and shorten the shadow.

- `main.ts` builds tapering rings along each stem. Each limb pivots about
  its own fork in the wind. Leaf clusters attenuate sunlight in a 3D grid
  that also projects their shadows onto the grass.
- `artwork.ts` draws bark, sixteen sprays of individual leaves, and a meadow.
  All textures are procedural. On the desktop interpreter, bark and scenery
  use half resolution and generation runs in stages to limit work per frame.
  Thunder retains the geometry and textures while the wind moves the tree.
- `view.html` and `style.css` define the toolbar and its phone layout.

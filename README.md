# matcha-chess

Chess assistants for [Matcha](https://huoadf.github.io/matcha-docs/), the external Roblox LuaVM. They are written against the Matcha docs and are not meant for injected executors.

| File | Game | Place ID |
|---|---|---|
| `loader.lua` | Detects the game and loads the right script | |
| `scripts/phonk-chess.lua` | Phonk Chess | 98440368952605 |
| `scripts/chess.lua` | Chess! | 6222531507 |
| `scripts/rochess.lua` | RoChess | 130878180532794 |
| `scripts/chessbox.lua` | ChessBox | 80635699394381 |

`chess.lua`, `rochess.lua`, `chessbox.lua` and the original loader come from [youziwing](https://github.com/youziwing) (`Chess-`, `RoChessM`, `ChessBox`). The only change to those three scripts is that the API key in `rochess.lua` was removed.

## Run

Run `loader.lua` in Matcha, or run a script from `scripts/` directly. The loader downloads the scripts from this repository, so it only works while the repository is public.

## Phonk Chess

Draws one green arrow for the best move on your turn. There are no keybinds, no menu and no auto-move.

You can start it at any time, also in the middle of a match. Matcha can't read `Visible`, so the script finds out which pieces were captured with `memory_read`, which needs unsafe Luau to be allowed in Matcha. The memory offset is found at runtime. Without that permission the script still works, but only when it is started before the match.

The game does not rename a promoted pawn, so a promoted piece is assumed to be a queen.

Strength, color, thickness and offset are at the top of `scripts/phonk-chess.lua`.

### Game data

Measured on PlaceVersion 721 (2026-12-31), under `PlayerGui.ForkStudy.Backdrop.Stage`:

- `Board` holds tiles named `a1` to `h8` and piece images named `<home square>_<color><piece>`, for example `c7_bp`. A hidden tutorial set uses the same naming and comes first.
- `Heading` holds text labels with `Your move` or `Their move`.
- `Match.w.Captured.Advantage` and `Match.b.Captured.Advantage` show the material lead, for example `+4`. The icons next to them are reused between matches and are not reliable.

Positions are sent to `rochess-gateway.vercel.app` for analysis.

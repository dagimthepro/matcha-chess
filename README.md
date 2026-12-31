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

| Key | Action |
|---|---|
| F3 | Auto-move on or off (off by default) |
| F4 | Delay before auto-moves on or off |

Green arrow: best move. Blue arrow: second best move. Yellow arrow: premove idea on the opponent's turn.

Strength, style, engine, target Elo, openings, delays, auto-queue and overlay offset are in the **Phonk Chess** tab of the Matcha menu.

Start the script before the match when possible. The game does not rename a promoted pawn, so an opponent's promotion is assumed to be a queen.

### Game data

Measured on PlaceVersion 721 (2026-12-31). Everything is under `PlayerGui.ForkStudy`:

- `Backdrop.Stage.Board` holds tiles named `a1` to `h8` and piece images named `<home square>_<color><piece>`, for example `c7_bp`.
- Attributes on `ForkStudy`: `PlayerSide` (`w` or `b`), `Ply`, `Turn` (`White` or `Black`), `MatchOver`, `ReviewPly`.
- `BattleMenu.Sheet.Contents` holds the `Queen`, `Rook`, `Bishop` and `Knight` promotion buttons.

Positions are sent to `rochess-gateway.vercel.app` for analysis.

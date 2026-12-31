--[[
    Phonk Chess assistant for Matcha (external LuaVM).
    Reads the board from PlayerGui.ForkStudy, asks the RoChess gateway for a move,
    draws it, and can optionally play it with mouse input.

    Matcha rules this file follows (https://huoadf.github.io/matcha-docs/):
      * task.delay / task.defer never run their callback, so only task.spawn + task.wait are used.
      * error() does not stop execution, so failures are returned or raised with assert(false, ...).
      * httpget / httppost return "" on connection failure instead of raising.
      * No Instance.new, no remotes, no function hooks.
]]

-- Measured on place 98440368952605 (universe 10786884968), PlaceVersion 721, 2026-12-31.
local GAME = {
    PlaceId = 98440368952605,
    UniverseId = 10786884968,
    Gui = "ForkStudy",
    BoardPath = {"Backdrop", "Stage", "Board"},
    PromotionPath = {"BattleMenu", "Sheet", "Contents"},
    QueueAgainPath = {"Backdrop", "Stage", "PostMatch", "Actions", "Queue Again"},
}

local CONFIG_FILE = "phonk_chess_config.json"
local ANALYZE_URL = "https://rochess-gateway.vercel.app/api/analyze"
local VK_F3, VK_F4 = 0x72, 0x73

local SCAN_DELAY = 0.08
local SPRITE_REFRESH = 2.0
local STABLE_SCANS = 2
local MOVE_CONFIRM_WAIT = 4.0
local MAX_MOVE_ATTEMPTS = 3
local ERROR_COOLDOWN = 2.0
local QUEUE_RETRY = 6.0

if type(_G.PhonkChessStop) == "function" then pcall(_G.PhonkChessStop) end

local Players = game:GetService("Players")
local HttpService = game:GetService("HttpService")
local RunService = game:GetService("RunService")
local player = Players.LocalPlayer

local alive = true
local SESSION = tostring(tick()) .. ":" .. tostring(math.random(1, 1000000000))

local settings = {
    strength = "high",
    style = "standard",
    engine = "stockfish",
    maxStockfish = false,
    targetElo = nil,
    opening = "Automatic",
    alternative = true,
    premoveHint = false,
    autoMove = false,
    autoStart = false,
    delayEnabled = true,
    minDelay = 0.35,
    maxDelay = 0.80,
    autoQueue = false,
    offsetX = 0,
    offsetY = 0,
}
local settingsRevision = 0
local moveKey = nil

local function log(message)
    print("[Phonk Chess] " .. tostring(message))
end

---------------------------------------------------------------- settings file

local PERSISTED = {
    strength = "string", style = "string", engine = "string", opening = "string",
    maxStockfish = "boolean", alternative = "boolean", premoveHint = "boolean",
    autoStart = "boolean", delayEnabled = "boolean", autoQueue = "boolean",
    minDelay = "number", maxDelay = "number", targetElo = "number",
    offsetX = "number", offsetY = "number",
}

local function saveSettings()
    local out = {}
    for key in pairs(PERSISTED) do out[key] = settings[key] end
    pcall(function() writefile(CONFIG_FILE, HttpService:JSONEncode(out)) end)
end

local function loadSettings()
    pcall(function()
        if not isfile(CONFIG_FILE) then return end
        local saved = HttpService:JSONDecode(readfile(CONFIG_FILE))
        if type(saved) ~= "table" then return end
        for key, kind in pairs(PERSISTED) do
            if type(saved[key]) == kind then settings[key] = saved[key] end
        end
    end)
    settings.autoMove = settings.autoStart
end

local function changed()
    settingsRevision = settingsRevision + 1
    saveSettings()
end

---------------------------------------------------------------- pure chess helpers

local OPENINGS = {
    ["Italian Game"] = {"e2e4", "e7e5", "g1f3", "b8c6", "f1c4"},
    ["Sicilian Defense"] = {"e2e4", "c7c5", "g1f3", "d7d6"},
    ["French Defense"] = {"e2e4", "e7e6", "d2d4", "d7d5"},
    ["Caro-Kann Defense"] = {"e2e4", "c7c6", "d2d4", "d7d5"},
    ["Alien Gambit"] = {"e2e4", "c7c6", "d2d4", "d7d5", "b1c3", "d5e4", "c3e4", "g8f6", "e4g5", "h7h6", "g5f7", "e8f7", "g1f3"},
    ["Queen's Gambit"] = {"d2d4", "d7d5", "c2c4"},
    ["King's Indian Defense"] = {"d2d4", "g8f6", "c2c4", "g7g6"},
    ["English Opening"] = {"c2c4", "e7e5", "b1c3", "g8f6"},
}
local OPENING_NAMES = {
    "Automatic", "Italian Game", "Sicilian Defense", "French Defense", "Caro-Kann Defense",
    "Alien Gambit", "Queen's Gambit", "King's Indian Defense", "English Opening",
}

local PROMOTION_NAMES = {q = "Queen", r = "Rook", b = "Bishop", n = "Knight"}

local function squareName(file, rank)
    return string.char(96 + file) .. tostring(rank)
end

local function fileOf(square) return string.byte(square, 1) - 96 end
local function rankOf(square) return string.byte(square, 2) - 48 end

-- board: square -> two-letter code such as "wp" or "bk"
local function placement(board)
    local rows = {}
    for rank = 8, 1, -1 do
        local row, empty = "", 0
        for file = 1, 8 do
            local code = board[squareName(file, rank)]
            if code then
                if empty > 0 then row, empty = row .. tostring(empty), 0 end
                local letter = string.sub(code, 2, 2)
                row = row .. (string.sub(code, 1, 1) == "w" and string.upper(letter) or letter)
            else
                empty = empty + 1
            end
        end
        if empty > 0 then row = row .. tostring(empty) end
        rows[#rows + 1] = row
    end
    return table.concat(rows, "/")
end

local function startBoard()
    local board = {}
    local back = {"r", "n", "b", "q", "k", "b", "n", "r"}
    for file = 1, 8 do
        board[squareName(file, 1)] = "w" .. back[file]
        board[squareName(file, 2)] = "wp"
        board[squareName(file, 7)] = "bp"
        board[squareName(file, 8)] = "b" .. back[file]
    end
    return board
end

-- Opening book lines contain no castling, en passant or promotion.
local function openingMove(name, ply, currentPlacement)
    local line = OPENINGS[name]
    if not line or not line[ply + 1] then return nil end
    local board = startBoard()
    for index = 1, ply do
        local from, to = string.sub(line[index], 1, 2), string.sub(line[index], 3, 4)
        board[to], board[from] = board[from], nil
    end
    if placement(board) ~= currentPlacement then return nil end
    return line[ply + 1]
end

local function enPassantCapturable(board, target, side)
    if not target then return false end
    local pawnRank = side == "w" and rankOf(target) - 1 or rankOf(target) + 1
    for _, step in ipairs({-1, 1}) do
        local file = fileOf(target) + step
        if file >= 1 and file <= 8 and board[squareName(file, pawnRank)] == side .. "p" then return true end
    end
    return false
end

local function validBoard(board)
    local white, black, total = 0, 0, 0
    for square, code in pairs(board) do
        total = total + 1
        if code == "wk" then white = white + 1 elseif code == "bk" then black = black + 1 end
        local rank = rankOf(square)
        if string.sub(code, 2, 2) == "p" and (rank == 1 or rank == 8) then return false end
    end
    return white == 1 and black == 1 and total <= 32
end

local function buildFen(board, side, rights, epTarget, ply)
    local ep = enPassantCapturable(board, epTarget, side) and epTarget or "-"
    return placement(board) .. " " .. side .. " " .. (rights == "" and "-" or rights) .. " " .. ep
        .. " 0 " .. tostring(math.floor(ply / 2) + 1)
end

---------------------------------------------------------------- game access

local function follow(root, path)
    local node = root
    for _, name in ipairs(path) do
        if not node then return nil end
        node = node:FindFirstChild(name)
    end
    return node
end

local function getGui()
    local playerGui = player and player:FindFirstChildOfClass("PlayerGui")
    return playerGui and playerGui:FindFirstChild(GAME.Gui) or nil
end

local function attribute(gui, name)
    local ok, value = pcall(function() return gui:GetAttribute(name) end)
    if not ok or value == "" then return nil end
    return value
end

local function rectOf(object)
    if not object then return nil end
    local ok, x, y, w, h = pcall(function()
        local position, size = object.AbsolutePosition, object.AbsoluteSize
        return position.X, position.Y, size.X, size.Y
    end)
    if not ok or type(x) ~= "number" or type(w) ~= "number" then return nil end
    if x ~= x or y ~= y or w ~= w or h ~= h or math.abs(x) > 20000 or math.abs(y) > 20000 then return nil end
    if w < 4 or h < 4 or w > 20000 or h > 20000 then return nil end
    return {x = x, y = y, w = w, h = h}
end

-- "Visible" is not in the documented GuiObject property list, so nil means "unknown".
local function readVisible(object)
    local ok, value = pcall(function() return object.Visible end)
    if ok and type(value) == "boolean" then return value end
    return nil
end

local cache = {gui = nil, board = nil, sprites = {}, tiles = {}, at = -math.huge}

local function refreshCache()
    local gui = getGui()
    local board = gui and follow(gui, GAME.BoardPath)
    if not board then
        cache.gui, cache.board, cache.sprites, cache.tiles = gui, nil, {}, {}
        return false
    end
    if cache.board == board and tick() - cache.at < SPRITE_REFRESH then return true end
    local sprites, tiles, seen = {}, {}, {}
    for _, object in ipairs(board:GetChildren()) do
        local name = tostring(object.Name)
        if string.match(name, "^[a-h][1-8]$") then
            tiles[name] = object
        else
            local home, code = string.match(name, "^([a-h][1-8])_([wb][prnbqk])$")
            if home then
                seen[name] = (seen[name] or 0) + 1
                sprites[#sprites + 1] = {id = name .. "#" .. tostring(seen[name]), home = home, code = code, object = object}
            end
        end
    end
    cache.gui, cache.board, cache.sprites, cache.tiles, cache.at = gui, board, sprites, tiles, tick()
    return true
end

-- Board geometry in the same space as AbsolutePosition. White at the bottom puts a1 bottom-left.
local function boardGeometry()
    local rect = rectOf(cache.board)
    local a1, h8 = rectOf(cache.tiles.a1), rectOf(cache.tiles.h8)
    if not rect or not a1 or not h8 then return nil end
    return {x = rect.x, y = rect.y, step = rect.w / 8, flipped = a1.x > h8.x}
end

-- The Backdrop frame covers the whole viewport, so subtracting its origin turns AbsolutePosition
-- into viewport pixels whether or not the reader already accounts for the 58 px top bar inset.
local function toViewport(x, y)
    local backdrop = rectOf(cache.gui and cache.gui:FindFirstChild("Backdrop"))
    if not backdrop then return nil end
    return Vector2.new(x - backdrop.x + settings.offsetX, y - backdrop.y + settings.offsetY)
end

local function squareCenter(square)
    local tile = rectOf(cache.tiles[square])
    if not tile then return nil end
    return toViewport(tile.x + tile.w / 2, tile.y + tile.h / 2), tile.w
end

---------------------------------------------------------------- position tracking

local track
local function resetTracking()
    track = {
        ply = nil,        -- ply of the last accepted snapshot
        squares = nil,    -- sprite id -> square in that snapshot
        left = {},        -- home squares whose king or rook has been seen elsewhere
        promoted = {},    -- sprite id -> piece letter after promotion
        dead = {},        -- captured sprites, used only when Visible is unreadable
        ep = nil,
        pendingPromotion = nil,
    }
end
resetTracking()

local visibleSupported = nil

-- Returns id -> square for every settled piece, or nil while something is animating.
local function scanSprites()
    local geometry = boardGeometry()
    if not geometry then return nil, "board geometry unavailable" end
    local result, order = {}, {}
    for _, sprite in ipairs(cache.sprites) do
        local visible = readVisible(sprite.object)
        if visible ~= nil then visibleSupported = true elseif visibleSupported == nil then visibleSupported = false end
        if visible ~= false and not (visible == nil and track.dead[sprite.id]) then
            local rect = rectOf(sprite.object)
            local settled = false
            if rect then
                local column = (rect.x + rect.w / 2 - geometry.x) / geometry.step
                local row = (rect.y + rect.h / 2 - geometry.y) / geometry.step
                local c, r = math.floor(column), math.floor(row)
                settled = c >= 0 and c <= 7 and r >= 0 and r <= 7
                    and math.abs(column - c - 0.5) < 0.12 and math.abs(row - r - 0.5) < 0.12
                    and math.abs(rect.w / geometry.step - 1) < 0.15
                if settled then
                    local file, rank = c + 1, 8 - r
                    if geometry.flipped then file, rank = 8 - c, r + 1 end
                    result[sprite.id] = squareName(file, rank)
                    order[#order + 1] = sprite
                end
            end
            -- With Visible readable, an unsettled live piece means an animation is running.
            -- Without it the sprite may just be a captured leftover, so it is skipped.
            if not settled and visible == true then return nil, "pieces are moving" end
        end
    end
    return result, nil, order
end

local function sameSquares(a, b)
    if not a or not b then return false end
    for id, square in pairs(a) do if b[id] ~= square then return false end end
    for id in pairs(b) do if a[id] == nil then return false end end
    return true
end

-- Resolves two sprites on one square when Visible is unreadable: the one that was already there died.
local function resolveCaptures(squares)
    local bySquare, killed = {}, {}
    for id, square in pairs(squares) do
        local other = bySquare[square]
        if other then
            local idMoved = track.squares and track.squares[id] ~= square
            local otherMoved = track.squares and track.squares[other] ~= square
            if idMoved == otherMoved then return false end
            local loser = idMoved and other or id
            killed[loser] = true
            bySquare[square] = idMoved and id or other
        else
            bySquare[square] = id
        end
    end
    if track.squares then
        for id, square in pairs(squares) do
            local before = track.squares[id]
            local color = string.sub(id, 4, 4)
            if before and before ~= square and string.sub(id, 5, 5) == "p" and not track.promoted[id]
                and fileOf(before) ~= fileOf(square) then
                local direct = false
                for deadId in pairs(killed) do if squares[deadId] == square then direct = true end end
                local victim = bySquare[squareName(fileOf(square), rankOf(before))]
                if not direct and victim and string.sub(victim, 4, 5) == (color == "w" and "b" or "w") .. "p" then
                    killed[victim] = true
                end
            end
        end
    end
    for id in pairs(killed) do
        track.dead[id] = true
        squares[id] = nil
    end
    return true
end

local function noteMovement(squares, sprites, ply)
    track.ep = nil
    for _, sprite in ipairs(sprites) do
        local id, square = sprite.id, squares[sprite.id]
        if square then
            local kind, color = string.sub(sprite.code, 2, 2), string.sub(sprite.code, 1, 1)
            if square ~= sprite.home and (kind == "k" or kind == "r") then track.left[sprite.home] = true end
            if kind == "p" then
                local before = track.squares and track.squares[id]
                if before and before ~= square and not track.promoted[id] then
                    local forward = (rankOf(square) - rankOf(before)) * (color == "w" and 1 or -1)
                    -- Only a promoted piece can go sideways or backwards. This recovers promotions missed before attach.
                    if forward <= 0 then track.promoted[id] = "q" end
                    local mover = ply % 2 == 1 and "w" or "b"
                    if forward == 2 and color == mover and fileOf(before) == fileOf(square)
                        and track.ply and ply > track.ply and ply - track.ply <= 2 then
                        track.ep = squareName(fileOf(square), (rankOf(before) + rankOf(square)) / 2)
                    end
                end
                if rankOf(square) == (color == "w" and 8 or 1) and not track.promoted[id] then
                    local pending = track.pendingPromotion
                    track.promoted[id] = pending and pending.square == square and pending.kind or "q"
                end
            end
        end
    end
end

local function castlingRights(board)
    local home = {}
    for _, sprite in ipairs(cache.sprites) do
        if track.squares[sprite.id] == sprite.home then home[sprite.home] = sprite.code end
    end
    local function right(king, rook, color, letter)
        local ok = home[king] == color .. "k" and home[rook] == color .. "r"
            and board[king] == color .. "k" and board[rook] == color .. "r"
            and not track.left[king] and not track.left[rook]
        return ok and letter or ""
    end
    return right("e1", "h1", "w", "K") .. right("e1", "a1", "w", "Q")
        .. right("e8", "h8", "b", "k") .. right("e8", "a8", "b", "q")
end

local lastRaw, lastRawCount = nil, 0

-- Returns {fen, board, side, ply, mine, placement} once the board is settled and consistent.
local function readPosition()
    if not refreshCache() then return nil, "open Phonk Chess" end
    local gui = cache.gui
    local mine = attribute(gui, "PlayerSide")
    if (mine ~= "w" and mine ~= "b") or attribute(gui, "MatchOver") == true or attribute(gui, "ReviewPly") ~= nil then
        if track.ply then resetTracking() end
        lastRaw, lastRawCount = nil, 0
        return nil, "waiting for a match"
    end
    local ply = tonumber(attribute(gui, "Ply"))
    if not ply then return nil, "waiting for the first turn" end
    if track.ply and ply < track.ply then
        resetTracking()
        lastRaw, lastRawCount = nil, 0
    end

    local side = ply % 2 == 0 and "w" or "b"
    -- Ply updates at impact and Turn updates when the animation is over.
    local turn = attribute(gui, "Turn")
    if turn ~= nil and turn ~= (side == "w" and "White" or "Black") then return nil, "move is finishing" end

    local squares, reason, sprites = scanSprites()
    if not squares then
        lastRaw, lastRawCount = nil, 0
        return nil, reason
    end
    if sameSquares(squares, lastRaw) then lastRawCount = lastRawCount + 1 else lastRaw, lastRawCount = squares, 1 end
    if lastRawCount < STABLE_SCANS then return nil, "settling" end

    local final = {}
    for id, square in pairs(squares) do final[id] = square end
    if visibleSupported == false and not resolveCaptures(final) then
        return nil, "captured pieces are ambiguous, start the script before the match"
    end
    if track.ply ~= ply or not sameSquares(final, track.squares) then
        noteMovement(final, sprites, ply)
        track.squares, track.ply = final, ply
    end

    local board = {}
    for _, sprite in ipairs(sprites) do
        local square = final[sprite.id]
        if square then
            if board[square] then return nil, "two pieces on " .. square end
            local promoted = track.promoted[sprite.id]
            board[square] = promoted and string.sub(sprite.code, 1, 1) .. promoted or sprite.code
        end
    end
    if not validBoard(board) then return nil, "board is incomplete" end
    return {
        board = board, side = side, ply = ply, mine = mine, placement = placement(board),
        fen = buildFen(board, side, castlingRights(board), track.ep, ply),
    }
end

---------------------------------------------------------------- engine

local function parseUci(value, board, side)
    if type(value) ~= "string" then return nil end
    local from, to, promotion = string.match(value, "^([a-h][1-8])([a-h][1-8])([qrbn]?)$")
    if not from then return nil end
    local piece, target = board[from], board[to]
    if not piece or string.sub(piece, 1, 1) ~= side then return nil end
    if target and string.sub(target, 1, 1) == side then return nil end
    return {uci = value, from = from, to = to, promotion = promotion ~= "" and promotion or nil}
end

local function analyze(fen, board, side, wantAlternative)
    local request = {
        fen = fen, strength = settings.strength, style = settings.style, engine = settings.engine,
        analysis_time = 0.1, max_stockfish = settings.maxStockfish,
    }
    if wantAlternative then request.include_alternative = true end
    if settings.targetElo then request.target_elo = settings.targetElo end
    local ok, raw = pcall(function()
        return httppost(ANALYZE_URL, HttpService:JSONEncode(request), "application/json", {["X-RoChess-Session"] = SESSION})
    end)
    if not ok then return nil, "request failed: " .. tostring(raw) end
    if type(raw) ~= "string" or raw == "" then return nil, "no response from the gateway" end
    local decoded, result = pcall(function() return HttpService:JSONDecode(raw) end)
    if not decoded or type(result) ~= "table" then return nil, "invalid gateway response" end
    if not result.bestmove then
        local detail = result.detail or result.error or "no best move"
        if type(detail) == "table" then
            local encoded, text = pcall(function() return HttpService:JSONEncode(detail) end)
            detail = encoded and text or "structured error"
        end
        return nil, tostring(detail)
    end
    local best = parseUci(result.bestmove, board, side)
    if not best then return nil, "gateway move does not fit the board: " .. tostring(result.bestmove) end
    return {best = best, alternative = parseUci(result.alternative, board, side), mate = tonumber(result.mate)}
end

---------------------------------------------------------------- overlay

local GREEN, BLUE = Color3.fromRGB(40, 220, 80), Color3.fromRGB(70, 140, 255)
local YELLOW, RED = Color3.fromRGB(255, 215, 40), Color3.fromRGB(255, 80, 80)
local WHITE = Color3.fromRGB(235, 235, 235)

local drawings = {}
local function draw(kind, props)
    local object = Drawing.new(kind)
    for key, value in pairs(props) do pcall(function() object[key] = value end) end
    object.Visible = false
    drawings[#drawings + 1] = object
    return object
end

local function newArrow(z)
    return {
        line = draw("Line", {Thickness = 5, ZIndex = z}),
        head = draw("Triangle", {Filled = true, ZIndex = z + 1}),
    }
end

local overlay = {
    alternative = newArrow(900),
    best = newArrow(910),
    title = draw("Text", {Size = 20, FontSize = 20, Outline = true, Center = false, ZIndex = 950}),
    detail = draw("Text", {Size = 15, FontSize = 15, Outline = true, Center = false, ZIndex = 950}),
    promotion = draw("Text", {Size = 16, FontSize = 16, Outline = true, Center = true, ZIndex = 950, Color = YELLOW}),
}

-- shown: {best, alternative, premove, mate, ply}
local shown = nil
local status = "starting"

local function hideArrow(arrow)
    arrow.line.Visible = false
    arrow.head.Visible = false
end

local function placeArrow(arrow, move, color)
    local from, step = squareCenter(move.from)
    local to = squareCenter(move.to)
    if not from or not to then return hideArrow(arrow) end
    local dx, dy = to.X - from.X, to.Y - from.Y
    local length = math.sqrt(dx * dx + dy * dy)
    if length < 1 then return hideArrow(arrow) end
    local ux, uy = dx / length, dy / length
    local head, half = step * 0.30, step * 0.17
    local baseX, baseY = to.X - ux * head, to.Y - uy * head
    arrow.line.From, arrow.line.To, arrow.line.Color = from, Vector2.new(baseX, baseY), color
    arrow.head.PointA = to
    arrow.head.PointB = Vector2.new(baseX - uy * half, baseY + ux * half)
    arrow.head.PointC = Vector2.new(baseX + uy * half, baseY - ux * half)
    arrow.head.Color = color
    arrow.line.Visible, arrow.head.Visible = true, true
end

local function render()
    if not alive then return end
    local current = shown
    if current then
        placeArrow(overlay.best, current.best, current.premove and YELLOW or GREEN)
        if current.alternative then placeArrow(overlay.alternative, current.alternative, BLUE)
        else hideArrow(overlay.alternative) end
    else
        hideArrow(overlay.best)
        hideArrow(overlay.alternative)
    end

    local label = current and current.best.promotion and squareCenter(current.best.to)
    if label then
        overlay.promotion.Text = "PROMOTE: " .. string.upper(PROMOTION_NAMES[current.best.promotion])
        overlay.promotion.Position = Vector2.new(label.X, label.Y - 28)
    end
    overlay.promotion.Visible = label ~= nil and label ~= false

    overlay.title.Text = settings.autoMove and "AUTO-MOVE ON (F3)" or "AUTO-MOVE OFF (F3)"
    overlay.title.Color = settings.autoMove and GREEN or RED
    overlay.title.Position = Vector2.new(24, 150)
    overlay.title.Visible = true
    local line = status
    if current then
        line = (current.premove and "Premove idea: " or "Best: ") .. current.best.from .. " -> " .. current.best.to
        if current.mate and current.mate ~= 0 then
            line = line .. (current.mate > 0 and "   mate in " or "   getting mated in ") .. tostring(math.abs(current.mate))
        end
    end
    overlay.detail.Text = line .. (settings.delayEnabled and "   |   delay on (F4)" or "   |   delay off (F4)")
    overlay.detail.Color = WHITE
    overlay.detail.Position = Vector2.new(24, 176)
    overlay.detail.Visible = true
end

---------------------------------------------------------------- mouse input

local function focused()
    local ok, value = pcall(isrbxactive)
    return ok and value == true
end

local function moveMouse(point)
    local x, y = math.floor(point.X + 0.5), math.floor(point.Y + 0.5)
    -- A small nudge makes Roblox refresh its hit test before the button goes down.
    mousemoveabs(x + 2, y + 1)
    task.wait(0.02)
    mousemoveabs(x, y)
    task.wait(0.03)
end

local function clickObject(object)
    local rect = rectOf(object)
    local point = rect and toViewport(rect.x + rect.w / 2, rect.y + rect.h / 2)
    if not point or not focused() then return false end
    moveMouse(point)
    if not focused() then return false end
    mouse1click()
    return true
end

local function currentPly()
    return cache.gui and tonumber(attribute(cache.gui, "Ply")) or nil
end

local function inputBlocked()
    local gui = cache.gui
    return not gui or attribute(gui, "MatchIntro") == true or attribute(gui, "WinOpen") == true
        or attribute(gui, "CollectionOpen") == true or attribute(gui, "ForfeitCut") ~= nil
end

local function stillPlayable(ply)
    return alive and settings.autoMove and focused() and not inputBlocked() and currentPly() == ply
        and attribute(cache.gui, "MatchOver") ~= true
end

local function choosePromotion(kind)
    local deadline = tick() + 2
    while alive and tick() < deadline do
        local contents = follow(cache.gui, GAME.PromotionPath)
        local button = contents and contents:FindFirstChild(PROMOTION_NAMES[kind])
        if button and rectOf(button) then
            task.wait(0.15)
            return clickObject(button)
        end
        task.wait(0.05)
    end
    return false
end

-- Drag and drop is used because the game treats a second click on a selected piece as "deselect",
-- which would break retries. A drag gives the same result whatever was selected before.
local function playMove(position, move)
    if settings.delayEnabled then
        local waited, delay = 0, settings.minDelay + math.random() * math.max(0, settings.maxDelay - settings.minDelay)
        while waited < delay do
            task.wait(0.05)
            waited = waited + 0.05
        end
    end
    if not stillPlayable(position.ply) then return false, "not ready" end
    local from, to = squareCenter(move.from), squareCenter(move.to)
    if not from or not to then return false, "square not on screen" end

    moveMouse(from)
    if not stillPlayable(position.ply) then return false, "not ready" end
    mouse1press()
    local ok, reason = pcall(function()
        task.wait(0.04)
        mousemoveabs(math.floor((from.X + to.X) / 2), math.floor((from.Y + to.Y) / 2))
        task.wait(0.03)
        mousemoveabs(math.floor(to.X + 0.5), math.floor(to.Y + 0.5))
        task.wait(0.05)
    end)
    mouse1release()
    if not ok then return false, tostring(reason) end

    if move.promotion then
        track.pendingPromotion = {square = move.to, kind = move.promotion}
        if not choosePromotion(move.promotion) then return false, "promotion menu not found" end
    end
    local deadline = tick() + MOVE_CONFIRM_WAIT
    while alive and tick() < deadline do
        local ply = currentPly()
        if ply and ply > position.ply then return true end
        if attribute(cache.gui, "MatchOver") == true then return true end
        task.wait(0.05)
    end
    return false, "the game did not accept the move"
end

---------------------------------------------------------------- menu

local function indexOf(list, value)
    for index, item in ipairs(list) do if item == value then return index - 1 end end
    return 0
end

local function setAutoMove(value)
    settings.autoMove = value == true
    moveKey = nil
    log("Auto-move " .. (settings.autoMove and "enabled" or "disabled"))
end

local TAB = "Phonk Chess"
local STRENGTHS = {"low", "medium", "high"}
local STYLES = {"standard", "aggressive", "defensive"}
local ENGINES = {"stockfish", "maia"}

local function buildMenu()
    if not (UI and UI.AddTab) then return log("Matcha UI not available, hotkeys still work") end
    local function bool(key)
        return function(value)
            if settings[key] ~= value then
                settings[key] = value
                changed()
            end
        end
    end
    local function choice(key, values)
        return function(index)
            local value = values[(tonumber(index) or 0) + 1]
            if value and settings[key] ~= value then
                settings[key] = value
                changed()
            end
        end
    end
    UI.AddTab(TAB, function(tab)
        local engine = tab:Section("Engine", "Left")
        engine:Combo("phonk_engine", "Engine", {"Stockfish", "Maia (Human Like)"}, indexOf(ENGINES, settings.engine), choice("engine", ENGINES))
        engine:Combo("phonk_strength", "Strength", {"Low", "Medium", "High"}, indexOf(STRENGTHS, settings.strength), choice("strength", STRENGTHS))
        engine:Combo("phonk_style", "Playing style", {"Standard", "Aggressive", "Defensive"}, indexOf(STYLES, settings.style), choice("style", STYLES))
        engine:Combo("phonk_opening", "Opening", OPENING_NAMES, indexOf(OPENING_NAMES, settings.opening), choice("opening", OPENING_NAMES))
        engine:Toggle("phonk_max", "Max Stockfish (slower)", settings.maxStockfish, bool("maxStockfish"))
        engine:InputText("phonk_elo", "Target Elo (800-3000 or blank)", settings.targetElo and tostring(settings.targetElo) or "", function(text)
            local value = tonumber(text)
            if tostring(text or "") == "" then value = nil
            elseif not value or value < 800 or value > 3000 then return log("Target Elo must be 800-3000 or blank") end
            value = value and math.floor(value + 0.5)
            if value ~= settings.targetElo then
                settings.targetElo = value
                changed()
            end
        end)

        local play = tab:Section("Play", "Right")
        play:Toggle("phonk_alternative", "Second best move", settings.alternative, bool("alternative"))
        play:Toggle("phonk_premove", "Premove idea on their turn", settings.premoveHint, bool("premoveHint"))
        play:Toggle("phonk_autostart", "Start with auto-move on", settings.autoStart, bool("autoStart"))
        play:Toggle("phonk_queue", "Queue again after a match", settings.autoQueue, bool("autoQueue"))
        play:SliderFloat("phonk_min", "Minimum delay", 0.01, 3, settings.minDelay, "%.2f", function(value)
            settings.minDelay = math.min(tonumber(value) or settings.minDelay, settings.maxDelay)
            saveSettings()
        end)
        play:SliderFloat("phonk_max_delay", "Maximum delay", 0.01, 6, settings.maxDelay, "%.2f", function(value)
            settings.maxDelay = math.max(tonumber(value) or settings.maxDelay, settings.minDelay)
            saveSettings()
        end)
        play:SliderInt("phonk_x", "Overlay offset X", -100, 100, settings.offsetX, function(value)
            settings.offsetX = tonumber(value) or 0
            saveSettings()
        end)
        play:SliderInt("phonk_y", "Overlay offset Y", -100, 100, settings.offsetY, function(value)
            settings.offsetY = tonumber(value) or 0
            saveSettings()
        end)
        play:Text("F3 auto-move   |   F4 move delay")
        play:Button("Unload", function() if _G.PhonkChessStop then _G.PhonkChessStop() end end)
    end)
end

---------------------------------------------------------------- main loop

local connection = nil

_G.PhonkChessStop = function()
    if not alive then return end
    alive = false
    if connection then pcall(function() connection:Disconnect() end) end
    for _, object in ipairs(drawings) do pcall(function() object:Remove() end) end
    drawings = {}
    pcall(function() if UI and UI.RemoveTab then UI.RemoveTab(TAB) end end)
    log("Stopped")
end

local keyDown = {}
local function keyPressed(code)
    local ok, down = pcall(iskeypressed, code)
    down = ok and down == true and focused()
    local pressed = down and not keyDown[code]
    keyDown[code] = down
    return pressed
end

local function hotkeyLoop()
    while alive do
        if keyPressed(VK_F3) then setAutoMove(not settings.autoMove) end
        if keyPressed(VK_F4) then
            settings.delayEnabled = not settings.delayEnabled
            saveSettings()
        end
        task.wait(0.03)
    end
end

local lastQueueAt = -math.huge
local function queueStep()
    local gui = cache.gui
    if not settings.autoQueue or not gui or tick() - lastQueueAt < QUEUE_RETRY then return end
    if attribute(gui, "PlayerSide") == nil or attribute(gui, "MatchOver") ~= true or inputBlocked() then return end
    local button = follow(gui, GAME.QueueAgainPath)
    if not button or readVisible(button) == false then return end
    lastQueueAt = tick()
    if clickObject(button) then log("Queue Again pressed") end
end

-- answered: key of the position that already has an arrow
-- attempts: how often auto-move has tried the position in moveKey
-- failedKey / retryAt: the position whose last request failed, and when to ask again
local answered, failedKey, retryAt, attempts, lastError = nil, nil, 0, 0, nil

local function think(position, premove)
    local side = position.mine
    local fen = position.fen
    if premove then
        fen = position.placement .. " " .. side .. " " .. castlingRights(position.board) .. " - 0 1"
        fen = string.gsub(fen, "  ", " - ")
    end
    local book = not premove and openingMove(settings.opening, position.ply, position.placement)
    local result, problem
    if book then result = {best = parseUci(book, position.board, side)}
    else result, problem = analyze(fen, position.board, side, settings.alternative and not premove) end
    if not result or not result.best then
        if problem ~= lastError then
            lastError = problem
            log(tostring(problem) .. " | " .. fen)
        end
        return nil, problem or "no usable move"
    end
    lastError = nil
    -- The request blocks, so the board may have changed while it was running.
    if currentPly() ~= position.ply then return nil, "position changed" end
    return {
        best = result.best, alternative = result.alternative, mate = result.mate,
        premove = premove, ply = position.ply,
    }
end

local function step()
    if shown and currentPly() ~= shown.ply then shown = nil end
    local position, reason = readPosition()
    if not position then
        status = reason or "waiting"
        if status == "waiting for a match" or status == "open Phonk Chess" then
            shown, answered = nil, nil
            queueStep()
        end
        return
    end
    local myTurn = position.side == position.mine
    if not myTurn and not settings.premoveHint then
        shown, status = nil, "their move"
        return
    end
    local key = position.placement .. position.side .. tostring(position.ply) .. ":" .. tostring(settingsRevision)
    if key ~= answered then
        if key == failedKey and tick() < retryAt then return end
        status = "thinking"
        local result, problem = think(position, not myTurn)
        if not result then
            shown, status = nil, tostring(problem)
            failedKey, retryAt = key, tick() + ERROR_COOLDOWN
            return
        end
        shown, answered = result, key
        if myTurn then
            log(string.format("%s %s -> %s%s", position.board[result.best.from], result.best.from, result.best.to,
                result.best.promotion and " = " .. PROMOTION_NAMES[result.best.promotion] or ""))
        end
    end
    if not myTurn or not settings.autoMove or not shown then return end
    if moveKey ~= key then moveKey, attempts = key, 0 end
    if attempts >= MAX_MOVE_ATTEMPTS or not stillPlayable(position.ply) then return end
    local moved, problem = playMove(position, shown.best)
    if moved then
        shown = nil
    elseif problem ~= "not ready" then
        attempts = attempts + 1
        log("Move attempt " .. tostring(attempts) .. " failed: " .. tostring(problem))
    end
end

loadSettings()
if game.PlaceId ~= GAME.PlaceId and game.GameId ~= GAME.UniverseId then
    log("Warning: this place is " .. tostring(game.PlaceId) .. ", the script was made for " .. tostring(GAME.PlaceId))
end
pcall(buildMenu)
connection = RunService.RenderStepped:Connect(function()
    pcall(render)
end)
task.spawn(hotkeyLoop)
task.spawn(function()
    while alive do
        local ok, problem = pcall(step)
        if not ok and tostring(problem) ~= lastError then
            lastError = tostring(problem)
            log("Loop error: " .. lastError)
        end
        task.wait(SCAN_DELAY)
    end
end)
log("Loaded. F3 toggles auto-move, F4 toggles the delay")

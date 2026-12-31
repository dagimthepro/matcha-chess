--[[
    Phonk Chess best move arrow for Matcha.
    Draws one arrow for the best move on your turn. No keybinds, no menu, no mouse input.

    Matcha has no Visible property, so whether a piece is captured is read from memory. The offset is
    found at runtime by comparing objects known to be shown with objects known to be hidden.
    If memory_read is not allowed, captures are followed from the start of the match instead.
]]

local VERSION = 4
local STRENGTH = "high"                          -- "low", "medium" or "high"
local ARROW_COLOR = Color3.fromRGB(40, 220, 80)
local ARROW_THICKNESS = 5
local OFFSET_X, OFFSET_Y = 0, 0                  -- pixels, only if the arrow is shifted

local ANALYZE_URL = "https://rochess-gateway.vercel.app/api/analyze"
local SCAN_DELAY = 0.08
local STABLE_SCANS = 3
local ERROR_COOLDOWN = 2

-- Layout measured on place 98440368952605, PlaceVersion 721, 2026-12-31.
local GUI_NAME = "ForkStudy"
local STAGE_PATH = {"Backdrop", "Stage"}

if type(_G.PhonkChessStop) == "function" then pcall(_G.PhonkChessStop) end

local HttpService = game:GetService("HttpService")
local RunService = game:GetService("RunService")
local player = game:GetService("Players").LocalPlayer
local SESSION = tostring(tick()) .. ":" .. tostring(math.random(1, 1000000000))
local alive = true

local logged = {}
local function logOnce(message)
    if logged[message] then return end
    logged[message] = true
    print("[Phonk Chess] " .. message)
end

---------------------------------------------------------------- squares

local function squareName(file, rank) return string.char(96 + file) .. tostring(rank) end
local function fileOf(square) return string.byte(square, 1) - 96 end
local function rankOf(square) return string.byte(square, 2) - 48 end

-- "e2_wp" style names of the 32 match pieces. The board also holds a hidden tutorial set.
local MATCH_PIECES = {}
for file, kind in ipairs({"r", "n", "b", "q", "k", "b", "n", "r"}) do
    for _, entry in ipairs({{1, "w" .. kind}, {2, "wp"}, {7, "bp"}, {8, "b" .. kind}}) do
        local home = squareName(file, entry[1])
        MATCH_PIECES[home .. "_" .. entry[2]] = {home = home, code = entry[2]}
    end
end

---------------------------------------------------------------- reading the game

local cache = {at = -math.huge}

local function positionOf(object)
    if not object then return nil end
    local ok, x, y = pcall(function()
        local position = object.AbsolutePosition
        return position.X, position.Y
    end)
    if not ok or type(x) ~= "number" or type(y) ~= "number" or x ~= x or y ~= y then return nil end
    if math.abs(x) > 20000 or math.abs(y) > 20000 then return nil end
    return x, y
end

local function refreshCache()
    if cache.board and tick() - cache.at < 2 then return true end
    local playerGui = player:FindFirstChildOfClass("PlayerGui") or player:FindFirstChild("PlayerGui")
    local gui = playerGui and playerGui:FindFirstChild(GUI_NAME)
    local backdrop = gui and gui:FindFirstChild(STAGE_PATH[1])
    local stage = backdrop and backdrop:FindFirstChild(STAGE_PATH[2])
    local board = stage and stage:FindFirstChild("Board")
    if not board then
        cache = {at = -math.huge}
        return false
    end
    local tiles, pieces, tutorial, pieceCount = {}, {}, {}, 0
    for _, object in ipairs(board:GetChildren()) do
        local name = tostring(object.Name)
        if string.match(name, "^[a-h][1-8]$") then
            tiles[name] = object
        elseif MATCH_PIECES[name] then
            -- The match set is created after the tutorial set, so the last one wins.
            if pieces[name] then tutorial[#tutorial + 1] = pieces[name] else pieceCount = pieceCount + 1 end
            pieces[name] = object
        elseif string.match(name, "^[a-h][1-8]_[wb][prnbqk]$") then
            tutorial[#tutorial + 1] = object
        end
    end
    local match = stage:FindFirstChild("Match")
    cache = {
        at = tick(), gui = gui, backdrop = backdrop, board = board, tiles = tiles, pieces = pieces, tutorial = tutorial,
        pieceCount = pieceCount, heading = stage:FindFirstChild("Heading"), match = match,
    }
    return true
end

local function readVisible(object)
    local ok, value = pcall(function() return object.Visible end)
    if ok and type(value) == "boolean" then return value end
    return nil
end

local function readByte(address)
    local ok, value = pcall(memory_read, "byte", address)
    return ok and tonumber(value) or nil
end

local function addressOf(object)
    local ok, address = pcall(function() return object.Address end)
    return ok and type(address) == "number" and address > 0 and address or nil
end

local visibleOffset = nil

-- Tiles and kings are always shown, the tutorial pieces are always hidden.
local function referenceAddresses()
    local shown, hidden = {}, {}
    for _, tile in pairs(cache.tiles) do shown[#shown + 1] = addressOf(tile) end
    for _, name in ipairs({"e1_wk", "e8_bk"}) do shown[#shown + 1] = addressOf(cache.pieces[name]) end
    for _, object in ipairs(cache.tutorial) do hidden[#hidden + 1] = addressOf(object) end
    return shown, hidden
end

local function offsetFits(offset, shown, hidden)
    for _, address in ipairs(shown) do if readByte(address + offset) ~= 1 then return false end end
    for _, address in ipairs(hidden) do if readByte(address + offset) ~= 0 then return false end end
    return true
end

local function calibrateVisible()
    if type(memory_read) ~= "function" then return nil end
    local shown, hidden = referenceAddresses()
    if #shown < 60 or #hidden < 8 or not readByte(shown[1]) then return nil end
    if visibleOffset and offsetFits(visibleOffset, shown, hidden) then return visibleOffset end
    local match = nil
    for offset = 0, 0xFFF do
        if offsetFits(offset, shown, hidden) then
            if match then return nil end
            match = offset
        end
    end
    return match
end

-- Returns a function (piece name) -> shown, or nil when hidden pieces cannot be recognised
local function visibilityReader()
    if cache.reader == nil then
        cache.reader, cache.readerName = false, "not readable, following captures instead"
        if cache.tutorial[1] and readVisible(cache.tiles.a1) == true and readVisible(cache.tutorial[1]) == false then
            cache.reader = function(name) return readVisible(cache.pieces[name]) ~= false end
            cache.readerName = "readable"
        else
            visibleOffset = calibrateVisible()
            if visibleOffset then
                local addresses = {}
                for name, object in pairs(cache.pieces) do addresses[name] = addressOf(object) end
                cache.reader = function(name)
                    return addresses[name] ~= nil and readByte(addresses[name] + visibleOffset) == 1
                end
                cache.readerName = string.format("read from memory at 0x%X", visibleOffset)
            end
        end
    end
    return cache.reader or nil
end

local function attribute(name)
    local ok, value = pcall(function() return cache.gui:GetAttribute(name) end)
    return ok and value or nil
end

-- "mine", "theirs", "none" (no match running) or "unknown" (nothing readable)
local function readTurn()
    local anyText = false
    if cache.heading then
        for _, label in ipairs(cache.heading:GetChildren()) do
            if label.ClassName == "TextLabel" and tostring(label.Name) == "Label" then
                local ok, text = pcall(function() return label.Text end)
                if ok and type(text) == "string" and text ~= "" then
                    anyText = true
                    if string.find(text, "Your move", 1, true) then return "mine" end
                    if string.find(text, "Their move", 1, true) then return "theirs" end
                end
            end
        end
    end
    local side, turn = attribute("PlayerSide"), attribute("Turn")
    if (side == "w" or side == "b") and (turn == "White" or turn == "Black") then
        if attribute("MatchOver") == true then return "none" end
        return (turn == "White") == (side == "w") and "mine" or "theirs"
    end
    return anyText and "none" or "unknown"
end

local function boardGeometry()
    local ax, ay = positionOf(cache.tiles.a1)
    local hx, hy = positionOf(cache.tiles.h8)
    if not ax or not hx then return nil end
    local step = math.abs(hx - ax) / 7
    if step < 8 then return nil end
    return {x = math.min(ax, hx), y = math.min(ay, hy), step = step, flipped = ax > hx}
end

-- name -> square, or name -> "off" for a piece that is not centred on a tile
local function readPieces(geometry)
    local result = {}
    for name, object in pairs(cache.pieces) do
        local x, y = positionOf(object)
        if not x then return nil end
        local column, row = (x - geometry.x) / geometry.step, (y - geometry.y) / geometry.step
        local c, r = math.floor(column + 0.5), math.floor(row + 0.5)
        if c >= 0 and c <= 7 and r >= 0 and r <= 7 and math.abs(column - c) < 0.12 and math.abs(row - r) < 0.12 then
            if geometry.flipped then result[name] = squareName(8 - c, r + 1) else result[name] = squareName(c + 1, 8 - r) end
        else
            result[name] = "off"
        end
    end
    return result
end

-- White's material lead from the "+4" label next to the captured pieces, or nil when it shows nothing
local function readLead()
    for side, sign in pairs({w = 1, b = -1}) do
        local panel = cache.match and cache.match:FindFirstChild(side)
        local captured = panel and panel:FindFirstChild("Captured")
        local label = captured and captured:FindFirstChild("Advantage")
        if label then
            local ok, text = pcall(function() return label.Text end)
            local value = ok and type(text) == "string" and string.match(text, "^%+(%d+)$")
            if value then return tonumber(value) * sign end
        end
    end
    return nil
end

---------------------------------------------------------------- tracking

local track
local function resetTracking()
    track = {squares = nil, dead = {}, off = {}, left = {}, promoted = {}, ep = nil}
end
resetTracking()

local function currentCode(name)
    local code = MATCH_PIECES[name].code
    return track.promoted[name] and string.sub(code, 1, 1) .. track.promoted[name] or code
end

local function sameMap(a, b)
    if not a or not b then return false end
    for key, value in pairs(a) do if b[key] ~= value then return false end end
    for key in pairs(b) do if a[key] == nil then return false end end
    return true
end

local PIECE_VALUES = {p = 1, n = 3, b = 3, r = 5, q = 9, k = 0}

-- Used when Visible cannot be read: a captured piece keeps its last position, so it either shares a
-- square with the piece that took it or lies between tiles. Returns the living pieces and the dead set.
local function findLiving(raw, lastMover, stableScans)
    local previous, dead, groups = track.squares, {}, {}
    for name in pairs(track.dead) do dead[name] = true end
    local moved, newlyOff = 0, false
    for name, square in pairs(raw) do
        if not dead[name] then
            if square == "off" then
                if not track.off[name] then newlyOff = true end
            else
                groups[square] = groups[square] or {}
                table.insert(groups[square], name)
            end
        end
        if square ~= MATCH_PIECES[name].home then moved = moved + 1 end
    end
    if newlyOff and stableScans < 8 then return nil, "waiting for the animation" end

    -- Without history, captures made earlier cannot be told apart, so only a fresh opening is accepted.
    if not previous then
        local clean = not newlyOff and moved <= 6
        for _, names in pairs(groups) do if #names > 1 then clean = false end end
        if not clean then return nil, "started in the middle of a match, the arrow will work from the next match" end
    end

    for square, names in pairs(groups) do
        if #names > 1 then
            local arrived = {}
            for _, name in ipairs(names) do if previous[name] ~= square then arrived[#arrived + 1] = name end end
            if #arrived > 1 and lastMover then
                -- Capture and recapture between two scans: the piece that moved last is the one standing.
                local latest = {}
                for _, name in ipairs(arrived) do
                    if string.sub(name, 4, 4) == lastMover then latest[#latest + 1] = name end
                end
                arrived = latest
            end
            if #arrived ~= 1 then return nil, "two pieces on " .. square end
            for _, name in ipairs(names) do if name ~= arrived[1] then dead[name] = true end end
        end
    end
    if previous then
        -- En passant: a pawn changed file and landed on an empty square.
        for name, square in pairs(raw) do
            local before = previous[name]
            if not dead[name] and square ~= "off" and before and before ~= square
                and string.sub(currentCode(name), 2, 2) == "p" and fileOf(before) ~= fileOf(square) and #groups[square] == 1 then
                local enemy = string.sub(name, 4, 4) == "w" and "bp" or "wp"
                for _, victim in ipairs(groups[squareName(fileOf(square), rankOf(before))] or {}) do
                    if currentCode(victim) == enemy then dead[victim] = true end
                end
            end
        end
    end

    local living, lead, promoted = {}, 0, false
    for name, square in pairs(raw) do
        if square ~= "off" and not dead[name] then
            living[name] = square
            local color, kind = string.sub(name, 4, 4), string.sub(currentCode(name), 2, 2)
            if track.promoted[name] or (kind == "p" and rankOf(square) == (color == "w" and 8 or 1)) then promoted = true end
            lead = lead + PIECE_VALUES[kind] * (color == "w" and 1 or -1)
        end
    end
    local label = readLead()
    if label and not promoted and label ~= lead then return nil, "material does not match the game's counter" end
    return living, nil, dead
end

local function noteChanges(squares)
    local previous = track.squares
    track.ep = nil
    for name, square in pairs(squares) do
        local piece = MATCH_PIECES[name]
        local color, kind = string.sub(piece.code, 1, 1), string.sub(piece.code, 2, 2)
        if square ~= piece.home then track.left[piece.home] = true end
        if kind == "p" then
            local before = previous and previous[name]
            if before and before ~= square and not track.promoted[name] then
                local forward = (rankOf(square) - rankOf(before)) * (color == "w" and 1 or -1)
                if forward <= 0 then
                    track.promoted[name] = "q"
                elseif forward == 2 and fileOf(before) == fileOf(square) then
                    track.ep = {side = color, square = squareName(fileOf(square), (rankOf(before) + rankOf(square)) / 2)}
                end
            end
            -- The game keeps the pawn's name after promotion, so the new piece is assumed to be a queen.
            if rankOf(square) == (color == "w" and 8 or 1) then track.promoted[name] = track.promoted[name] or "q" end
        end
    end
    track.squares = squares
end

-- Returns square -> code, or nil and a reason
local function updateBoard(raw, lastMover, stableScans)
    local fresh = true
    for name, square in pairs(raw) do if square ~= MATCH_PIECES[name].home then fresh = false break end end
    if fresh then resetTracking() end

    local squares = {}
    local isShown = visibilityReader()
    if isShown then
        for name, square in pairs(raw) do
            if isShown(name) then
                if square == "off" then return nil, "waiting for the animation" end
                squares[name] = square
            end
        end
    else
        local living, reason, dead = findLiving(raw, lastMover, stableScans)
        if not living then return nil, reason end
        squares, track.dead, track.off = living, dead, {}
        for name, square in pairs(raw) do if square == "off" then track.off[name] = true end end
    end
    if not sameMap(squares, track.squares) then noteChanges(squares) end

    local board, kings = {}, {}
    for name, square in pairs(squares) do
        if board[square] then return nil, "two pieces on " .. square end
        local code = currentCode(name)
        board[square] = code
        if string.sub(code, 2, 2) == "k" then kings[code] = true end
    end
    if not kings.wk or not kings.bk then return nil, "a king is missing" end
    return board
end

---------------------------------------------------------------- FEN and engine

local function buildFen(board, side)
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

    local rights = ""
    for _, castle in ipairs({{"e1", "h1", "w", "K"}, {"e1", "a1", "w", "Q"}, {"e8", "h8", "b", "k"}, {"e8", "a8", "b", "q"}}) do
        local king, rook, color = castle[1], castle[2], castle[3]
        if track.squares[king .. "_" .. color .. "k"] == king and track.squares[rook .. "_" .. color .. "r"] == rook
            and not track.left[king] and not track.left[rook] then
            rights = rights .. castle[4]
        end
    end

    local ep = "-"
    if track.ep and track.ep.side ~= side then
        local target = track.ep.square
        local pawnRank = rankOf(target) + (side == "w" and -1 or 1)
        for _, shift in ipairs({-1, 1}) do
            local file = fileOf(target) + shift
            if file >= 1 and file <= 8 and board[squareName(file, pawnRank)] == side .. "p" then ep = target end
        end
    end
    return table.concat(rows, "/") .. " " .. side .. " " .. (rights == "" and "-" or rights) .. " " .. ep .. " 0 1"
end

local function askEngine(fen, board, side)
    local body = HttpService:JSONEncode({fen = fen, strength = STRENGTH, engine = "stockfish", analysis_time = 0.1})
    local ok, raw = pcall(function()
        return httppost(ANALYZE_URL, body, "application/json", {["X-RoChess-Session"] = SESSION})
    end)
    if not ok then return nil, "request failed: " .. tostring(raw) end
    if type(raw) ~= "string" or raw == "" then return nil, "no response from the chess server" end
    local decoded, result = pcall(function() return HttpService:JSONDecode(raw) end)
    if not decoded or type(result) ~= "table" then return nil, "unreadable response from the chess server" end
    local from, to = string.match(tostring(result.bestmove), "^([a-h][1-8])([a-h][1-8])")
    if not from then return nil, "no move for this position" end
    if string.sub(board[from] or "", 1, 1) ~= side then return nil, "move does not match the board" end
    return {from = from, to = to}
end

---------------------------------------------------------------- arrow

local line, head = Drawing.new("Line"), Drawing.new("Triangle")
line.Visible, head.Visible = false, false
line.Color, head.Color = ARROW_COLOR, ARROW_COLOR
line.Thickness = ARROW_THICKNESS
head.Filled = true
pcall(function() line.ZIndex, head.ZIndex = 900, 901 end)

local shown = nil -- {from, to, fen, raw}

local function render()
    local geometry = shown and cache.board and boardGeometry()
    local fromX, fromY = positionOf(geometry and cache.tiles[shown.from])
    local toX, toY = positionOf(geometry and cache.tiles[shown.to])
    if not fromX or not toX then
        line.Visible, head.Visible = false, false
        return
    end
    -- Backdrop starts at the viewport's top-left corner, which removes the top bar inset if there is one.
    local originX, originY = positionOf(cache.backdrop)
    local shiftX = geometry.step / 2 - (originX or 0) + OFFSET_X
    local shiftY = geometry.step / 2 - (originY or 0) + OFFSET_Y
    fromX, fromY, toX, toY = fromX + shiftX, fromY + shiftY, toX + shiftX, toY + shiftY

    local dx, dy = toX - fromX, toY - fromY
    local length = math.sqrt(dx * dx + dy * dy)
    if length < 1 then return end
    local ux, uy = dx / length, dy / length
    local size, half = geometry.step * 0.30, geometry.step * 0.17
    local baseX, baseY = toX - ux * size, toY - uy * size
    line.From, line.To = Vector2.new(fromX, fromY), Vector2.new(baseX, baseY)
    head.PointA = Vector2.new(toX, toY)
    head.PointB = Vector2.new(baseX - uy * half, baseY + ux * half)
    head.PointC = Vector2.new(baseX + uy * half, baseY - ux * half)
    line.Visible, head.Visible = true, true
end

---------------------------------------------------------------- main loop

local lastRaw, stable = nil, 0
local failedFen, retryAt = nil, 0

local function step()
    if not refreshCache() then
        shown = nil
        return logOnce("Waiting for the Phonk Chess board")
    end
    local geometry = boardGeometry()
    if not geometry or cache.pieceCount < 32 then
        shown = nil
        return logOnce("Board is not readable yet: " .. tostring(cache.pieceCount) .. "/32 pieces, tile positions "
            .. (geometry and "ok" or "missing"))
    end
    local turn = readTurn()
    visibilityReader()
    logOnce("Board found. Turn: " .. (turn == "unknown" and "not readable, always showing your best move" or "readable")
        .. ". Hidden flag: " .. cache.readerName)
    if turn == "none" then
        shown = nil
        return
    end

    local raw = readPieces(geometry)
    if not raw then return logOnce("Piece positions are not readable") end
    if shown and not sameMap(raw, shown.raw) then shown = nil end
    if sameMap(raw, lastRaw) then stable = stable + 1 else lastRaw, stable = raw, 1 end
    if stable < STABLE_SCANS then return end

    local side = geometry.flipped and "b" or "w"
    local other = side == "w" and "b" or "w"
    local lastMover = turn == "mine" and other or turn == "theirs" and side or nil
    local board, reason = updateBoard(raw, lastMover, stable)
    if not board then
        shown = nil
        if stable > 25 then logOnce("No arrow: " .. reason) end
        return
    end
    if turn == "theirs" then
        shown = nil
        return
    end

    local fen = buildFen(board, side)
    if shown and shown.fen == fen then return end
    if fen == failedFen and tick() < retryAt then return end
    local move, problem = askEngine(fen, board, side)
    if not move then
        shown, failedFen, retryAt = nil, fen, tick() + ERROR_COOLDOWN
        return logOnce("No arrow: " .. problem .. " | " .. fen)
    end
    shown = {from = move.from, to = move.to, fen = fen, raw = raw}
    logOnce("First arrow: " .. move.from .. " -> " .. move.to)
end

local connection = RunService.RenderStepped:Connect(function()
    if not alive then return end
    local ok, problem = pcall(render)
    if not ok then logOnce("Draw error: " .. tostring(problem)) end
end)

_G.PhonkChessStop = function()
    if not alive then return end
    alive = false
    pcall(function() connection:Disconnect() end)
    pcall(function() line:Remove() end)
    pcall(function() head:Remove() end)
end

print("[Phonk Chess] Loaded, version " .. VERSION)
task.spawn(function()
    while alive do
        local ok, problem = pcall(step)
        if not ok then
            shown = nil
            logOnce("Error: " .. tostring(problem))
        end
        task.wait(SCAN_DELAY)
    end
end)

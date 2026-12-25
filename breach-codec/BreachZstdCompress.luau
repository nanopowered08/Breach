
--!strict
--[[
    BreachZstdCompressor
    Zstandard encoder (RFC 8878).

    Current support:
      - Standard single-segment frames
      - 4-byte Frame Content Size
      - Raw blocks
      - RLE blocks
      - LZ77 sequence discovery
      - RLE sequence tables
      - 128 KiB maximum block size
      - Empty input

    Pending:
      - FSE-compressed sequence tables
      - Huffman literals
      - Dictionaries
      - Checksums
]]

local C = {}

local MAX_BLOCK_SIZE = 128 * 1024
local MAX_OFFSET = 128 * 1024
local MIN_MATCH = 3
local HASH_SIZE = 65536

local ZSTD_MAGIC = 0xFD2FB528

export type Sequence = {
    literalLength: number,
    offset: number,
    matchLength: number,
}

export type MatchResult = {
    literals: string,
    sequences: {Sequence},
    literalCount: number,
}

local function writeU24(value: number): string
    return string.char(
        bit32.band(value, 0xFF),
        bit32.band(bit32.rshift(value, 8), 0xFF),
        bit32.band(bit32.rshift(value, 16), 0xFF)
    )
end

local function writeU32(value: number): string
    return string.char(
        bit32.band(value, 0xFF),
        bit32.band(bit32.rshift(value, 8), 0xFF),
        bit32.band(bit32.rshift(value, 16), 0xFF),
        bit32.band(bit32.rshift(value, 24), 0xFF)
    )
end

-- Hash three consecutive bytes.
local function hashAt(data: string, pos: number): number
    local a, b, c = string.byte(data, pos, pos + 2)

    return bit32.band(
        bit32.bxor(
            bit32.lshift(a, 10),
            bit32.lshift(b, 5),
            c
        ) * 2654435761,
        HASH_SIZE - 1
    )
end

-- Greedy block-local LZ77 parser.
local function findSequences(data: string): MatchResult
    local n = #data

    local hashTable: {[number]: number} = {}
    local sequences: {Sequence} = {}
    local literalParts: {string} = {}

    local literalCount = 0
    local anchor = 1
    local pos = 1

    while pos <= n - MIN_MATCH + 1 do
        local hash = hashAt(data, pos)
        local candidate = hashTable[hash]

        hashTable[hash] = pos

        local bestLength = 0
        local bestOffset = 0

        if candidate ~= nil then
            local offset = pos - candidate

            if offset > 0 and offset <= MAX_OFFSET then
                if string.byte(data, candidate)
                    == string.byte(data, pos)
                    and string.byte(data, candidate + 1)
                    == string.byte(data, pos + 1)
                    and string.byte(data, candidate + 2)
                    == string.byte(data, pos + 2)
                then
                    local length = MIN_MATCH

                    while pos + length <= n do
                        if string.byte(data, candidate + length)
                            ~= string.byte(data, pos + length)
                        then
                            break
                        end

                        length += 1
                    end

                    bestLength = length
                    bestOffset = offset
                end
            end
        end

        if bestLength >= MIN_MATCH then
            local literalLength = pos - anchor

            if literalLength > 0 then
                literalParts[#literalParts + 1] =
                    string.sub(data, anchor, pos - 1)

                literalCount += literalLength
            end

            sequences[#sequences + 1] = {
                literalLength = literalLength,
                offset = bestOffset,
                matchLength = bestLength,
            }

            local matchEnd = pos + bestLength
            local insertPos = pos + 1

            -- Populate hashes inside the consumed match.
            while insertPos < matchEnd
                and insertPos <= n - MIN_MATCH + 1
            do
                hashTable[hashAt(data, insertPos)] = insertPos
                insertPos += 1
            end

            pos = matchEnd
            anchor = pos
        else
            pos += 1
        end
    end

    if anchor <= n then
        local tail = string.sub(data, anchor, n)

        literalParts[#literalParts + 1] = tail
        literalCount += #tail
    end

    return {
        literals = table.concat(literalParts),
        sequences = sequences,
        literalCount = literalCount,
    }
end


-- Zstandard sequence code tables (RFC 8878).
local LL_BASE = {
    [0] = 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15,
    16, 18, 20, 22, 24, 28, 32, 40, 48, 64, 128, 256, 512, 1024,
    2048, 4096, 8192, 16384, 32768, 65536
}

local LL_BITS = {
    [0] = 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
    1, 1, 1, 1, 2, 2, 3, 3, 4, 6, 7, 8, 9, 10, 11, 12,
    13, 14, 15, 16
}

local ML_BASE = {
    [0] = 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16,
    17, 18, 19, 20, 21, 22, 23, 24, 25, 26, 27, 28, 29, 30,
    31, 32, 33, 34, 35, 37, 39, 41, 43, 47, 51, 59, 67,
    83, 99, 131, 259, 515, 1027, 2051, 4099, 8195,
    16387, 32771, 65539
}

local ML_BITS = {
    [0] = 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
    0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
    1, 1, 1, 1, 2, 2, 3, 3, 4, 4, 5, 7, 8, 9, 10, 11,
    12, 13, 14, 15, 16
}

local function findCode(value, bases, widths, maxCode)
    for code = 0, maxCode do
        local base = bases[code]
        local bits = widths[code]
        local range = 2 ^ bits

        if value >= base and value < base + range then
            return code, value - base, bits
        end
    end

    return nil
end


-------------------------------------------------------------------------------
-- Predefined FSE tables and reverse encoder transitions
-------------------------------------------------------------------------------

local function highbit(x: number): number
    local n = 0
    while x >= 2 do
        x = x // 2
        n += 1
    end
    return n
end

local POW2 = {}
for i = 0, 16 do
    POW2[i] = 2 ^ i
end

local LL_DEFAULT = {
    [0] = 4, 3, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 1, 1, 1,
    2, 2, 2, 2, 2, 2, 2, 2, 2, 3, 2, 1, 1, 1, 1, 1,
    -1, -1, -1, -1
}

local ML_DEFAULT = {
    [0] = 1, 4, 3, 2, 2, 2, 2, 2, 2
}

for i = 9, 45 do
    ML_DEFAULT[i] = 1
end

for i = 46, 52 do
    ML_DEFAULT[i] = -1
end

local OF_DEFAULT = {
    [0] = 1, 1, 1, 1, 1, 1, 2, 2, 2, 1, 1, 1, 1, 1,
    1, 1, 1, 1, 1, 1, 1, 1, 1, 1, -1, -1, -1, -1, -1
}

type FSETable = {
    al: number,
    sym: {[number]: number},
    nb: {[number]: number},
    base: {[number]: number},
    reverse: {[number]: {[number]: {state: number, value: number, bits: number}}},
}

local function buildFSEEncoder(
    probs: {[number]: number},
    maxSym: number,
    al: number
): FSETable
    local size = POW2[al]
    local T = {}
    local nextState = {}
    local high = size - 1

    for s = 0, maxSym do
        local p = probs[s] or 0

        if p == -1 then
            T[high] = s
            high -= 1
            nextState[s] = 1
        else
            nextState[s] = p
        end
    end

    local step = size // 2 + size // 8 + 3
    local pos = 0

    for s = 0, maxSym do
        local p = probs[s] or 0

        for _ = 1, p do
            T[pos] = s
            pos = (pos + step) % size

            while pos > high do
                pos = (pos + step) % size
            end
        end
    end

    assert(pos == 0, "invalid predefined FSE distribution")

    local sym = {}
    local nb = {}
    local base = {}
    local reverse = {}

    for u = 0, size - 1 do
        local s = T[u]
        assert(s ~= nil, "incomplete FSE table")

        local ns = nextState[s]
        nextState[s] = ns + 1

        local bits = al - highbit(ns)
        local first = ns * POW2[bits] - size

        sym[u] = s
        nb[u] = bits
        base[u] = first

        local symbolMap = reverse[s]
        if symbolMap == nil then
            symbolMap = {}
            reverse[s] = symbolMap
        end

        -- Invert the decoder transition:
        -- target = base[state] + readBits(nb[state]).
        for value = 0, POW2[bits] - 1 do
            local target = first + value

            assert(
                symbolMap[target] == nil,
                "ambiguous FSE reverse transition"
            )

            symbolMap[target] = {
                state = u,
                value = value,
                bits = bits,
            }
        end
    end

    return {
        al = al,
        sym = sym,
        nb = nb,
        base = base,
        reverse = reverse,
    }
end

local LL_FSE = buildFSEEncoder(LL_DEFAULT, 35, 6)
local OF_FSE = buildFSEEncoder(OF_DEFAULT, 28, 5)
local ML_FSE = buildFSEEncoder(ML_DEFAULT, 52, 6)

type FSETransition = {
    value: number,
    bits: number,
}

local function encodeFSEStream(symbols, table)
    local count = #symbols
    if count == 0 then
        return 0, {}
    end

    local transitions = {}

    -- The terminal state must decode to the final symbol.
    for terminal = 0, POW2[table.al] - 1 do
        if table.sym[terminal] == symbols[count] then
            local state = terminal
            local candidate = {}
            local valid = true

            -- Reverse the decoder's state transitions.
            for i = count - 1, 1, -1 do
                local symbol = symbols[i]
                local reverseMap = table.reverse[symbol]
                local transition = reverseMap and reverseMap[state]

                if not transition then
                    valid = false
                    break
                end

                candidate[i] = {
                    value = transition.value,
                    bits = transition.bits,
                }

                state = transition.state
            end

            if valid and table.sym[state] == symbols[1] then
                return state, candidate
            end
        end
    end

    return nil, nil
end

-- Pack sequence extra bits into the backward bitstream used by Zstd.
-- chunks are listed in decoder-read order.
local function writeReverseBits(chunks)
    local totalBits = 0

    for _, chunk in ipairs(chunks) do
        totalBits += chunk.bits
    end

    local bytes = {}
    local pos = 0

    -- The first decoder-read bits must be nearest the sentinel.
    for i = #chunks, 1, -1 do
        local chunk = chunks[i]

        for j = 0, chunk.bits - 1 do
            if bit32.band(bit32.rshift(chunk.value, j), 1) ~= 0 then
                local index = pos // 8 + 1
                bytes[index] = bit32.bor(
                    bytes[index] or 0,
                    bit32.lshift(1, pos % 8)
                )
            end

            pos += 1
        end
    end

    -- End marker.
    local index = pos // 8 + 1
    bytes[index] = bit32.bor(
        bytes[index] or 0,
        bit32.lshift(1, pos % 8)
    )

    local out = {}

    for i = 1, math.ceil((totalBits + 1) / 8) do
        out[i] = string.char(bytes[i] or 0)
    end

    return table.concat(out)
end

local function emitRawLiterals(literals)
    local size = #literals
    local header

    if size <= 31 then
        header = string.char(size * 8)
    elseif size <= 4095 then
        local v = bit32.bor(
            bit32.lshift(size % 16, 4),
            4
        )

        header = string.char(
            v,
            size // 16
        )
    else
        local v = bit32.bor(
            bit32.lshift(size % 16, 4),
            12
        )

        header = string.char(
            v,
            (size // 16) % 256,
            size // 4096
        )
    end

    return header .. literals
end

local function emitSequenceCount(count)
    if count < 128 then
        return string.char(count)
    elseif count < 0x7F00 then
        return string.char(
            128 + count // 256,
            count % 256
        )
    else
        local v = count - 0x7F00

        return string.char(
            255,
            v % 256,
            v // 256
        )
    end
end


local function emitRLESequences(sequences: {Sequence}): string?
    local count = #sequences

    if count == 0 then
        return nil
    end

    local llSymbols = {}
    local ofSymbols = {}
    local mlSymbols = {}

    local llExtras = {}
    local ofExtras = {}
    local mlExtras = {}

    for i, seq in ipairs(sequences) do
        local llCode, llExtra, llBits =
            findCode(seq.literalLength, LL_BASE, LL_BITS, 35)

        local mlCode, mlExtra, mlBits =
            findCode(seq.matchLength, ML_BASE, ML_BITS, 52)

        if llCode == nil or mlCode == nil then
            return nil
        end

        -- offsetValue > 3 avoids repeat-offset coding.
        local offsetValue = seq.offset + 3

        local ofCode = 0
        local power = 1

        while power * 2 <= offsetValue do
            power *= 2
            ofCode += 1
        end

        if ofCode > 28 then
            return nil
        end

        llSymbols[i] = llCode
        ofSymbols[i] = ofCode
        mlSymbols[i] = mlCode

        llExtras[i] = {
            value = llExtra,
            bits = llBits,
        }

        ofExtras[i] = {
            value = offsetValue - power,
            bits = ofCode,
        }

        mlExtras[i] = {
            value = mlExtra,
            bits = mlBits,
        }
    end

    -- Reverse-encode each independent FSE stream.
    local llInitial, llTransitions =
        encodeFSEStream(llSymbols, LL_FSE)

    local ofInitial, ofTransitions =
        encodeFSEStream(ofSymbols, OF_FSE)

    local mlInitial, mlTransitions =
        encodeFSEStream(mlSymbols, ML_FSE)

    local chunks = {}

    -- Decoder reads initial states in LL, OF, ML order.
    chunks[#chunks + 1] = {
        value = llInitial,
        bits = LL_FSE.al,
    }

    chunks[#chunks + 1] = {
        value = ofInitial,
        bits = OF_FSE.al,
    }

    chunks[#chunks + 1] = {
        value = mlInitial,
        bits = ML_FSE.al,
    }

    -- Decoder reads extras OF, ML, LL, then updates
    -- states LL, ML, OF for every sequence except the last.
    for i = 1, count do
        chunks[#chunks + 1] = ofExtras[i]
        chunks[#chunks + 1] = mlExtras[i]
        chunks[#chunks + 1] = llExtras[i]

        if i < count then
            chunks[#chunks + 1] = {
                value = llTransitions[i].value,
                bits = llTransitions[i].bits,
            }

            chunks[#chunks + 1] = {
                value = mlTransitions[i].value,
                bits = mlTransitions[i].bits,
            }

            chunks[#chunks + 1] = {
                value = ofTransitions[i].value,
                bits = ofTransitions[i].bits,
            }
        end
    end

    -- All three tables use predefined mode (00).
    local modes = 0x00

    return emitSequenceCount(count)
        .. string.char(modes)
        .. writeReverseBits(chunks)
end


local function encodeSequenceTables(sequences)
    if #sequences == 0 then
        return nil
    end

    return emitRLESequences(sequences)
end

local function emitCompressedBlock(parsed, last, originalSize)
    local sequences = encodeSequenceTables(parsed.sequences)

    if sequences == nil then
        return nil
    end

    local payload = emitRawLiterals(parsed.literals) .. sequences

    if #payload >= originalSize then
        return nil
    end

    if #payload > MAX_BLOCK_SIZE then
        return nil
    end

    local header = bit32.bor(
        last and 1 or 0,
        bit32.lshift(2, 1),
        bit32.lshift(#payload, 3)
    )

    return writeU24(header) .. payload
end


local function emitRawBlock(data: string, last: boolean): string
    local size = #data

    local header = bit32.bor(
        last and 1 or 0,
        bit32.lshift(size, 3)
    )

    return writeU24(header) .. data
end

local function emitRLEBlock(data: string, last: boolean): string
    local size = #data
    local byte = string.byte(data, 1)

    local header = bit32.bor(
        last and 1 or 0,
        bit32.lshift(1, 1),
        bit32.lshift(size, 3)
    )

    return writeU24(header) .. string.char(byte)
end


local function emitBlock(data: string, last: boolean): string
    local size = #data

    -- RLE detection.
    if size >= 3 then
        local first = string.byte(data, 1)
        local isRLE = true

        for i = 2, size do
            if string.byte(data, i) ~= first then
                isRLE = false
                break
            end
        end

        if isRLE then
            return emitRLEBlock(data, last)
        end
    end

    local parsed = findSequences(data)

    print("[DEBUG] input:", size)
    print("[DEBUG] sequences:", #parsed.sequences)
    print("[DEBUG] literals:", #parsed.literals)

    if #parsed.sequences > 0 then
        local compressed = emitCompressedBlock(parsed, last, size)

        if compressed ~= nil then
            return compressed
        end
    end

    return emitRawBlock(data, last)
end


-- Optional diagnostic API.
function C.findSequences(data: string): MatchResult
    if type(data) ~= "string" then
        error("BreachZstdCompressor: input must be a string", 2)
    end

    return findSequences(data)
end

function C.compress(data: string): string
    if type(data) ~= "string" then
        error("BreachZstdCompressor: input must be a string", 2)
    end

    local n = #data
    local output = {}

    output[#output + 1] = writeU32(ZSTD_MAGIC)
    output[#output + 1] = string.char(0xA0)
    output[#output + 1] = writeU32(n)

    if n == 0 then
        output[#output + 1] = writeU24(1)
        return table.concat(output)
    end

    local pos = 1

    while pos <= n do
        local size = math.min(MAX_BLOCK_SIZE, n - pos + 1)
        local block = string.sub(data, pos, pos + size - 1)

        local last = pos + size - 1 == n

        output[#output + 1] = emitBlock(block, last)

        pos += size
    end

    return table.concat(output)
end

return C

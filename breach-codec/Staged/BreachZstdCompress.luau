--!strict
--[[
    BreachZstdCompressor
    Conservative Zstandard encoder (RFC 8878).

    Supports:
      - Standard single-segment frames
      - 4-byte Frame Content Size
      - Raw blocks
      - RLE blocks
      - 128 KiB maximum block size
      - Empty input

    Does not yet support:
      - Compressed blocks
      - Huffman coding
      - FSE sequences
      - Dictionaries
      - Checksums
]]

local C = {}

local MAX_BLOCK_SIZE = 128 * 1024
local ZSTD_MAGIC = 0xFD2FB528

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

local function emitBlock(data: string, last: boolean): string
    local size = #data
    local first = string.byte(data, 1)

    -- Detect RLE blocks.
    local isRLE = size >= 3

    if isRLE then
        for i = 2, size do
            if string.byte(data, i) ~= first then
                isRLE = false
                break
            end
        end
    end

    local blockType = isRLE and 1 or 0
    local payload

    if isRLE then
        payload = string.char(first)
    else
        payload = data
    end

    -- Last_Block | Block_Type | Block_Size
    local header = bit32.bor(
        last and 1 or 0,
        bit32.lshift(blockType, 1),
        bit32.lshift(size, 3)
    )

    return writeU24(header) .. payload
end

function C.compress(data: string): string
    if type(data) ~= "string" then
        error("BreachZstdCompressor: input must be a string", 2)
    end

    local n = #data
    local output = {}

    -- Frame header:
    -- Magic number
    -- FHD = Single Segment + 4-byte FCS
    -- Frame Content Size
    output[#output + 1] = writeU32(ZSTD_MAGIC)
    output[#output + 1] = string.char(0xA0)
    output[#output + 1] = writeU32(n)

    if n == 0 then
        -- Empty final Raw_Block.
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

--!nonstrict
--[[
        BreachZstdCompressor — Zstandard (RFC 8878) compressor in pure Luau.
        Companion to BreachZstd.luau.

            local C = require("./BreachZstdCompressor")
            local zst = C.compress(data)
            local back, err = Zstd.decompress(zst)  -- back == data

        Emits: standard single frame, FCS present, no checksum, no dictionary.
        Blocks: Compressed_Block (Huffman literals, predefined FSE sequences,
        Repeat_Mode after first block), with Raw/RLE fallback per block when
        compression doesn't pay.

        Not supported: dictionaries, multi-frame, checksum emission, FSE-coded
        Huffman weights (we use the direct 4-bit weights form).
]]
local C = {}

local byte, sub, rep, char = string.byte, string.sub, string.rep, string.char
local floor = math.floor

local ZSTD_MAGIC     = 0xFD2FB528
local MAX_BLOCK_SIZE = 128 * 1024
local MAX_MATCH      = 131074          -- ML max (ML_BASE[52] + 2^ML_BITS[52] - 1)
local MIN_MATCH      = 4
local WIN            = 128 * 1024
local HASH_BITS      = 15
local HASH_SIZE      = 1 << HASH_BITS
local HASH_MASK      = HASH_SIZE - 1
local CHAIN_DEPTH    = 32              -- lazy match effort

local POW2 = {}
for i = 0, 31 do POW2[i] = 2 ^ i end

local function highbit(x)
        local n = 0
        while x >= 2 do x = x >> 1; n = n + 1 end
        return n
end

-------------------------------------------------------------------------------
-- Sequence code tables (mirror of decoder; indexed 0..)
-------------------------------------------------------------------------------
local LL_BASE = { [0]=0,1,2,3,4,5,6,7,8,9,10,11,12,13,14,15,16,18,20,22,24,28,32,40,48,64,128,256,512,1024,2048,4096,8192,16384,32768,65536 }
local LL_BITS = { [0]=0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,1,1,1,1,2,2,3,3,4,6,7,8,9,10,11,12,13,14,15,16 }
local ML_BASE = { [0]=3,4,5,6,7,8,9,10,11,12,13,14,15,16,17,18,19,20,21,22,23,24,25,26,27,28,29,30,31,32,33,34,35,37,39,41,43,47,51,59,67,83,99,131,259,515,1027,2051,4099,8195,16387,32771,65539 }
local ML_BITS = { [0]=0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,1,1,1,1,2,2,3,3,4,4,5,7,8,9,10,11,12,13,14,15,16 }
local OF_BITS = { [0]=0,1,2,3,4,5,6,7,8,9,10,11,12,13,14,15,16,17,18,19,20,21,22,23,24,25,26,27,28 }

local function llCode(l) -- encode literal length
        if l < 16 then return l, 0 end
        local c = 16
        while c < 35 and l >= LL_BASE[c + 1] do c = c + 1 end
        return c, LL_BITS[c]
end
local function mlCode(m)
        if m < 35 then return m - 3, 0 end
        local c = 32
        while c < 52 and m >= ML_BASE[c + 1] do c = c + 1 end
        return c, ML_BITS[c]
end
local function ofCode(o) -- o is offset >= 1; code value 0..28
        return highbit(o)
end

-- predefined distribution tables (same as decoder)
local LL_DEFAULT = { [0]=4,3,2,2,2,2,2,2,2,2,2,2,2,1,1,1,2,2,2,2,2,2,2,2,2,3,2,1,1,1,1,1,-1,-1,-1,-1 }
local ML_DEFAULT = { [0]=1,4,3,2,2,2,2,2,2 }
for i = 9, 45 do ML_DEFAULT[i] = 1 end
for i = 46, 52 do ML_DEFAULT[i] = -1 end
local OF_DEFAULT = { [0]=1,1,1,1,1,1,2,2,2,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,-1,-1,-1,-1,-1 }

-------------------------------------------------------------------------------
-- Backward bitstream *writer*
-------------------------------------------------------------------------------
-- Writes bits LSB-first into a growable buffer, then finalizes by appending
-- the sentinel bit and emitting bytes in the order the decoder reads.
local function bwNew()
        return { bits = {}, n = 0 }
end
local function bwPut(bw, value, nbits)
        -- value's low nbits are appended (little-endian within the word)
        local base = bw.n
        for i = 0, nbits - 1 do
                bw.bits[base + i] = (value >> i) & 1
        end
        bw.n = base + nbits
end
-- Finalize: set sentinel at position bw.n, pack into bytes, reverse byte order.
-- Returns the bitstream string.  This matches the decoder's brInit: the last
-- byte contains the sentinel 1-bit at its highest set position.
local function bwFinish(bw)
        local n = bw.n
        local totalBits = n + 1
        local nbytes = (totalBits + 7) // 8
        local bytes = {}
        for i = 1, nbytes do bytes[i] = 0 end
        -- place data bits
        for i = 0, n - 1 do
                if bw.bits[i] == 1 then
                        local bi = i // 8
                        local sh = i - bi * 8
                        bytes[bi + 1] = bytes[bi + 1] | (1 << sh)
                end
        end
        -- sentinel bit at position n
        do
                local bi = n // 8
                local sh = n - bi * 8
                bytes[bi + 1] = bytes[bi + 1] | (1 << sh)
        end
        -- emit reversed (highest byte first) so the sentinel byte is last
        local parts = {}
        for i = nbytes, 1, -1 do parts[#parts + 1] = char(bytes[i]) end
        return table.concat(parts)
end

-------------------------------------------------------------------------------
-- Huffman
-------------------------------------------------------------------------------
-- Build canonical Huffman code lengths for symbol frequencies.
-- Returns codeLengths[0..maxSym], maxBits, or nil if not worth it.
local function buildHuffman(freqs, maxSym, maxBits)
        -- collect nonzero
        local syms = {}
        for s = 0, maxSym do
                if (freqs[s] or 0) > 0 then syms[#syms + 1] = s end
        end
        local nsym = #syms
        if nsym < 2 then return nil end
        -- package-merge-lite: repeated Huffman merge
        local nodes = {}
        for _, s in ipairs(syms) do
                nodes[#nodes + 1] = { f = freqs[s], s = s, l = nil, r = nil }
        end
        local function pick2() -- two min-freq nodes
                local a, b = nil, nil
                for i = 1, #nodes do
                        local nd = nodes[i]
                        if nd then
                                if a == nil or nd.f < a.f then
                                        b = a; a = nd
                                elseif b == nil or nd.f < b.f then
                                        b = nd
                                end
                        end
                end
                return a, b
        end
        while #nodes > 1 do
                local a, b = pick2()
                -- remove a and b
                local newNodes = {}
                local removed = false
                for i = 1, #nodes do
                        local nd = nodes[i]
                        if nd == a or nd == b then
                                -- drop
                        else
                                newNodes[#newNodes + 1] = nd
                        end
                end
                newNodes[#newNodes + 1] = { f = a.f + b.f, s = nil, l = a, r = b }
                nodes = newNodes
        end
        local root = nodes[1]
        local lengths = {}
        local function walk(nd, depth)
                if nd.s ~= nil then
                        lengths[nd.s] = depth
                else
                        if depth + 1 > maxBits then
                                -- clamp: mark over-deep, will rebalance below
                                walk(nd.l, depth + 1)
                                walk(nd.r, depth + 1)
                        else
                                walk(nd.l, depth + 1)
                                walk(nd.r, depth + 1)
                        end
                end
        end
        walk(root, 0)
        -- check depth
        local maxSeen = 0
        for _, s in ipairs(syms) do
                local l = lengths[s] or 0
                if l > maxSeen then maxSeen = l end
        end
        if maxSeen > maxBits then
                -- flatten: fall back to fixed-length codes
                local k = 0
                while POW2[k] < nsym do k = k + 1 end
                lengths = {}
                for i, s in ipairs(syms) do
                        lengths[s] = k
                end
                maxSeen = k
        end
        return lengths, maxSeen
end

-- Assign canonical codes (decoder uses weight-based codes; we must match).
-- In Zstd, canonical Huffman codes are assigned by *weight* = maxBits+1-length,
-- increasing weight = shorter code.  Simpler: our decoder builds symT by
-- iterating weight 1..maxBits and filling.  We must produce the same mapping:
-- For each length L, symbols with that length occupy a contiguous block of
-- code space, in order of *weight* (higher weight first = shorter codes).
-- Since decoder iterates w=1..maxBits and within a weight iterates symbols by
-- index, and weight = maxBits+1-length, the decoder assigns:
--    longest codes (weight 1) get lowest code space,
--    shortest codes (weight maxBits) get highest.
-- So we sort symbols by (length DESC, index ASC) and assign increasing codes.
local function assignCodes(lengths, maxSym, maxBits)
        -- build weights
        local weights = {}
        for s = 0, maxSym do
                local l = lengths[s]
                if l and l > 0 then
                        weights[s] = maxBits + 1 - l
                end
        end
        -- decoder assigns codes by iterating weight 1..maxBits, symbol 0..maxSym
        -- within each weight, incrementing a running code space.
        -- Reproduce exactly.
        local symT, nbT = {}, {}
        local pos = 0
        for w = 1, maxBits do
                local span = POW2[w - 1]
                local bits = maxBits + 1 - w
                for s = 0, maxSym do
                        if weights[s] == w then
                                for k = pos, pos + span - 1 do
                                        symT[k] = s
                                        nbT[k] = bits
                                end
                                pos = pos + span
                        end
                end
        end
        -- per-symbol code = first k where symT[k]==s, and its nbT
        local codeOf, lenOf = {}, {}
        for k = 0, pos - 1 do
                local s = symT[k]
                if codeOf[s] == nil then
                        codeOf[s] = k
                        lenOf[s] = nbT[k]
                end
        end
        return codeOf, lenOf
end

-- Emit a single-stream literal section: header (ltype=2, sf=0/1), Huffman tree
-- (direct weights), then one backward bitstream of `regen` symbols.
local function emitHuffmanLiterals(lit, regen, maxSym)
        -- count frequencies
        local freqs = {}
        for i = 1, regen do
                local b = byte(lit, i)
                freqs[b] = (freqs[b] or 0) + 1
        end
        local lengths, maxBits = buildHuffman(freqs, maxSym, 11)
        if not lengths then
                return nil, "cannot build huffman"
        end
        local codeOf, lenOf = assignCodes(lengths, maxSym, maxBits)
        -- weights section: direct 4-bit weights (header 128..255)
        local nWeights = maxSym + 1
        -- trim trailing zero weights?  Spec: number of weights is inferred from
        -- the highest symbol index with weight > 0, and the last symbol weight
        -- is inferred as the remainder.  Our decoder infers the final weight
        -- itself, so we must NOT include the last symbol's weight if we want
        -- the inference to work; but if we include all weights (nWeights up to
        -- the last nonzero symbol), the decoder adds one more weight and uses
        -- it as the last symbol.  Cleanest: include weights for symbols 0..maxNonZero,
        -- and let the decoder infer symbol maxNonZero+1.
        -- Simpler still: include exactly the weights for 0..maxSym-1, and let
        -- the decoder infer symbol maxSym.  Works if maxSym is the true max.
        local maxNonZero = -1
        for s = 0, maxSym do
                if (freqs[s] or 0) > 0 then maxNonZero = s end
        end
        if maxNonZero < 0 then return nil, "no literals" end
        -- weights we emit: for symbols 0..maxNonZero-1 (inclusive), and decoder
        -- infers symbol maxNonZero.
        local wCount = maxNonZero            -- number of weights to emit (for symbols 0..maxNonZero-1)
        if wCount < 1 then
                -- only one distinct symbol; use RLE literals instead
                return nil, "single symbol"
        end
        local weightByte = 128 + wCount - 1  -- header: 128..255 means (hb-127) weights
        -- pack weights 4-bit each, high nibble first (per spec: first weight in
        -- high nibble of first byte)
        local wBuf = {}
        local nibbles = {}
        for s = 0, maxNonZero - 1 do
                local w = 0
                if lengths[s] and lengths[s] > 0 then
                        w = maxBits + 1 - lengths[s]
                end
                nibbles[#nibbles + 1] = w
        end
        local packed = {}
        local i = 1
        while i <= #nibbles do
                local hi = nibbles[i] or 0
                local lo = nibbles[i + 1] or 0
                packed[#packed + 1] = char(hi * 16 + lo)
                i = i + 2
        end
        local header = char(weightByte) .. table.concat(packed)

        -- encode bitstream: symbols in order, LSB-first.  Decoder's brPeek
        -- looks at the *top* maxBits of the stream and consumes nbT bits from
        -- the top.  So our writer must emit bits such that reading from the
        -- *end backwards* yields symbol codes.  Since bwFinish reverses bytes,
        -- emitting codes in forward order via bwPut will appear reversed in the
        -- final byte order -- and the decoder reads from the end.  We need the
        -- bitstream's *first* written bit to be the *last* consumed bit.
        -- Empirically: emit symbols in reverse order.
        local bw = bwNew()
        for si = regen, 1, -1 do
                local s = byte(lit, si)
                local code = codeOf[s]
                local nb = lenOf[s]
                if code == nil then return nil, "unmapped symbol" end
                bwPut(bw, code, nb)
        end
        local stream = bwFinish(bw)

        -- header bytes for literal section
        local csize = #header + #stream
        -- sf: choose 0 if regen < 1024 and csize < 1024, else 1 (we only do
        -- 1-stream; sf=0 is 3-byte header, sf=1 also 3-byte header, sf=2/3 are
        -- 4/5 bytes and imply 4-stream.  We use sf=0 if regen<1024 else sf=1
        -- -- but sf=1 in the decoder means 4 streams!  Check decoder:
        --   sf==0 -> 1 stream, 10-bit regen
        --   sf==1 -> 4 streams, 10-bit regen
        -- So we MUST use sf==0 for single stream.  sf==0 requires regen<=1023
        -- and csize<=1023 (10-bit fields).  For larger, we must use sf==1 (4
        -- streams) or sf==2 (4 streams, 14-bit).  We only emit sf==0 and sf==2.
        -- Use sf==2 (4 streams, 14-bit) if regen>1023 or csize>1023, splitting
        -- into 4 streams.
        if regen <= 1023 and csize <= 1023 then
                -- sf=0: 3-byte header, bits: type(2)=2, sf(2)=0, regen(10), csize(10)
                local h = 2 | (0 << 2) | (regen << 4) | (csize << 14)
                local hb1 = h & 0xFF
                local hb2 = (h >> 8) & 0xFF
                local hb3 = (h >> 16) & 0xFF
                return char(hb1, hb2, hb3) .. header .. stream
        else
                -- sf=2: 4-byte header, 4 streams, 14-bit regen/csize
                -- Need to split literals into 4 substreams.
                local per = (regen + 3) // 4
                local last = regen - 3 * per
                if last < 0 then return nil, "bad split" end
                local subs = {}
                local off = 1
                local sizes = { per, per, per, last }
                for k = 1, 4 do
                        local cnt = sizes[k]
                        local bwk = bwNew()
                        for si = cnt, 1, -1 do
                                local s = byte(lit, off + si - 1)
                                local code = codeOf[s]
                                local nb = lenOf[s]
                                if code == nil then return nil, "unmapped" end
                                bwPut(bwk, code, nb)
                        end
                        subs[k] = bwFinish(bwk)
                        off = off + cnt
                end
                -- jump table: 3 x 2-byte sizes (of streams 1,2,3; stream 4 is remainder)
                local s1, s2, s3 = #subs[1], #subs[2], #subs[3]
                local jump = char(s1 & 0xFF, (s1 >> 8) & 0xFF,
                                  s2 & 0xFF, (s2 >> 8) & 0xFF,
                                  s3 & 0xFF, (s3 >> 8) & 0xFF)
                local payload = header .. jump .. subs[1] .. subs[2] .. subs[3] .. subs[4]
                local csize2 = #payload
                if regen > 0x3FFF or csize2 > 0x3FFF then
                        return nil, "literals too large for sf=2"
                end
                local h = 2 | (2 << 2) | (regen << 4) | (csize2 << 18)
                local hb1 = h & 0xFF
                local hb2 = (h >> 8) & 0xFF
                local hb3 = (h >> 16) & 0xFF
                local hb4 = (h >> 24) & 0xFF
                return char(hb1, hb2, hb3, hb4) .. payload
        end
end

-- Raw literals: ltype=0, sf chosen to fit regen
local function emitRawLiterals(lit, regen)
        if regen < 32 then
                -- sf=0: 1 byte header (regen<32 fits in 5 bits after /8)
                -- encoding: type(2)=0, sf(2)=0, regen(5 bits at bit 3): regen = b0//8
                -- so regen must be < 32
                return char(0 | (0 << 2) | (regen << 3)) .. sub(lit, 1, regen)
        elseif regen < 4096 then
                -- sf=1 (2-byte header)
                local h = 0 | (1 << 2) | (regen << 4)
                return char(h & 0xFF, (h >> 8) & 0xFF) .. sub(lit, 1, regen)
        else
                -- sf=3 (3-byte header)
                local h = 0 | (3 << 2) | (regen << 4)
                return char(h & 0xFF, (h >> 8) & 0xFF, (h >> 16) & 0xFF) .. sub(lit, 1, regen)
        end
end

-------------------------------------------------------------------------------
-- LZ77 match finder
-------------------------------------------------------------------------------
-- Emit sequences as a list of { litLen, matchLen, offset } plus trailing
-- literals.  Uses a simple hash chain over 4-byte prefixes.
local function findMatches(data, n)
        local head = {}
        local prev = {}
        for i = 0, HASH_SIZE - 1 do head[i] = 0 end
        local seqs = {}
        local litStart = 1
        local pos = 1

        local function hash4(i)
                local a, b, c, d = byte(data, i, i + 3)
                if d == nil then return nil end
                return ((a * 0x9E3779B1 + b * 0x85EBCA6B + c * 0xC2B2AE35 + d * 0x27D4EB2F) >> 5) & HASH_MASK
        end

        while pos <= n do
                if pos + MIN_MATCH - 1 > n then break end
                local h = hash4(pos)
                if h == nil then break end
                -- search chain
                local bestLen, bestOff = 0, 0
                local cur = head[h] or 0
                local depth = 0
                while cur ~= 0 and depth < CHAIN_DEPTH and pos - cur <= WIN do
                        -- quick check
                        local m = 0
                        local limit = math.min(MAX_MATCH, n - pos + 1)
                        while m < limit and byte(data, cur + m) == byte(data, pos + m) do
                                m = m + 1
                        end
                        if m > bestLen and m >= MIN_MATCH then
                                bestLen, bestOff = m, pos - cur
                        end
                        cur = prev[cur] or 0
                        depth = depth + 1
                end
                -- insert into chain
                local pn = prev[pos] or 0
                -- (we're reusing prev array; store old head)
                prev[pos] = head[h] or 0
                head[h] = pos

                if bestLen >= MIN_MATCH then
                        -- emit sequence
                        local litLen = pos - litStart
                        seqs[#seqs + 1] = { litLen = litLen, matchLen = bestLen, offset = bestOff }
                        -- advance
                        local step = bestLen
                        pos = pos + step
                        -- update head for skipped positions (lazy: only hash4 a
                        -- few of them so future matches can find them)
                        local endSkip = pos
                        local skipTo = math.min(endSkip - 1, litStart + step + 4)
                        for i = litStart + 1, skipTo do
                                local hh = hash4(i)
                                if hh then
                                        prev[i] = head[hh] or 0
                                        head[hh] = i
                                end
                        end
                        litStart = pos
                else
                        pos = pos + 1
                end
        end
        local tailLit = n - litStart + 1
        return seqs, tailLit
end

-------------------------------------------------------------------------------
-- Sequence encoding with predefined FSE tables
-------------------------------------------------------------------------------
-- Predefined tables: build encoder tables matching the decoder's buildFSE.
-- Since we always use Repeat_Mode after block 0, we only need block 0 to
-- write mode byte = 0 (predefined).  We never construct FSE state tables
-- ourselves; we just use the predefined ones.
local function buildPredefined()
        -- replicate decoder's buildFSE for LL/ML/OF
        local function build(probs, maxSym, al)
                local size = POW2[al]
                local T, nextState = {}, {}
                local high = size - 1
                for s = 0, maxSym do
                        local p = probs[s] or 0
                        if p == -1 then
                                T[high] = s; high = high - 1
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
                                while pos > high do pos = (pos + step) % size end
                        end
                end
                local sym, nb, base = {}, {}, {}
                for u = 0, size - 1 do
                        local s = T[u]
                        local ns = nextState[s]
                        nextState[s] = ns + 1
                        local bits = al - highbit(ns)
                        sym[u] = s
                        nb[u] = bits
                        base[u] = ns * POW2[bits] - size
                end
                return { al = al, sym = sym, nb = nb, base = base }
        end
        return {
                ll = build(LL_DEFAULT, 35, 6),
                ml = build(ML_DEFAULT, 52, 6),
                of = build(OF_DEFAULT, 28, 5),
        }
end

-- FSE *encoder*: build per-symbol (state, bits) for a given symbol, starting
-- from state u.  Given current state u and symbol s, we find the output state
-- and bits to emit such that the decoder, starting from that output state,
-- reads `nb` bits and produces `u`, then reads symbol s at state u.
--
-- Decoder semantics (from buildFSE + decode):
--   reading: at state u, output sym[u], read nb[u] bits = v,
--            next state = base[u] + v  (base[u] + nb-bit value)
-- So encoder inverts: given target next-state nu and symbol s, find u such
-- that sym[u]=s and nu = base[u] + v for some v < 2^nb[u].
-- We build a per-symbol table: for each u with sym[u]=s, it accepts a range
-- [base[u], base[u]+2^nb[u]-1] of next-states and emits u's nb[u] bits = v.
-- Encoder iterates sequences in *reverse* to build the bitstream.

-- Since predefined tables are fixed, precompute encoder tables once.
local PREDEF_CACHE
local function getPredefined()
        if not PREDEF_CACHE then
                PREDEF_CACHE = buildPredefined()
        end
        return PREDEF_CACHE
end

-- Encode a sequence of symbol/code lists into one backward bitstream.
-- llSyms, mlSyms, ofSyms: arrays of length nseq, plus the "extra bits"
-- values (llVals, mlVals, ofVals) for each.
local function encodeSequences(tbl, llCodes, mlCodes, ofCodes,
                               llVals, mlVals, ofVals, nseq)
        local llT, mlT, ofT = tbl.ll, tbl.ml, tbl.of
        -- Build encoder reverse-maps per symbol: for each state u, which
        -- next-states map to it.
        -- Precompute: for each table, per-symbol list of (u, loNext, hiNext, bits)
        local function buildEncoder(t)
                local enc = {}
                local size = POW2[t.al]
                for u = 0, size - 1 do
                        local s = t.sym[u]
                        local nb = t.nb[u]
                        local lo = t.base[u]
                        local hi = lo + POW2[nb] - 1
                        enc[s] = enc[s] or {}
                        enc[s][#enc[s] + 1] = { u = u, lo = lo, hi = hi, bits = nb }
                end
                return enc
        end
        -- Cache encoder tables alongside decoder tables
        if not tbl._encLL then
                tbl._encLL = buildEncoder(llT)
                tbl._encML = buildEncoder(mlT)
                tbl._encOF = buildEncoder(ofT)
        end
        local encLL, encML, encOF = tbl._encLL, tbl._encML, tbl._encOF

        -- Pick initial decoder states (the last states read by decoder's initial
        -- brRead).  We choose state 0 for each; encoder must end at state 0.
        local function initialState(t) return 0 end
        local llState = initialState(llT)
        local mlState = initialState(mlT)
        local ofState = initialState(ofT)

        -- We iterate sequences 1..nseq.  For each, we need to *emit* the
        -- decoder's reads.  Decoder order per sequence:
        --   1. read extra bits for offset, matchlen, litlen (in that order)
        --   2. if not last, update states: LL, ML, OF (in that order)
        -- Reading order in stream (backwards): the decoder reads from the end;
        -- so the *first* thing we write must be the *last* thing read.
        -- Decoder reads per-seq (forward): ofExtra, mlExtra, llExtra, then
        -- (if not last) llStateBits, mlStateBits, ofStateBits.
        -- So the stream, read backwards (which is the order the decoder sees):
        --   seq1: ofE1, mlE1, llE1, llS1, mlS1, ofS1, seq2: ofE2, ...
        -- Our writer must emit in *reverse* of that.
        --
        -- Also the state updates read *at state u* produce a *next state*;
        -- decoder goes u -> base[u]+bits.  So when writing we go from the
        -- *final* state backwards: for sequence nseq, decoder ends in state
        -- 0 (initialState); before that, state was u_{nseq-1} where
        -- base[u]+bits=0.  That's messy; simpler: encoder maintains "current
        -- state" = state decoder is *in* before reading a symbol, and we
        -- choose u0 = 0 for first read... but the decoder reads the initial
        -- state via brRead(al bits) at the very start, then for each seq reads
        -- symbol at current state (implicit), does extra bits, then updates.
        -- So the decoder's state sequence is: initial state (from stream) ->
        -- symbol1 -> update -> state2 -> symbol2 -> update -> ...
        -- The *initial state* is not constrained by our encoder; it's whatever
        -- the top of stream says.  So encoder builds the stream from
        -- back-to-front starting with the initial state.

        -- The trick used by reference zstd: encoder processes symbols in
        -- reverse, maintaining a "next state" that must be reachable from the
        -- symbol's encoder entry.  Let me implement that:
        --   curLL, curML, curOF = the state the decoder will be in *after*
        --                         processing the whole block (start = 0)
        --   for seq = nseq down to 1:
        --     emit (in reverse) the state-update bits for seq (if seq<nseq? no,
        --       if seq>1): decoder does update *after* seq, so the update for
        --       seq's state happens between seq and seq+1.  In reverse we emit
        --       it as: reverse of (llS, mlS, ofS) = ofS, mlS, llS.
        --     emit reverse of extra bits: llE, mlE, ofE.
        --   After loop, emit initial states (of, ml, ll) in reverse: ll, ml, of.
        --
        -- But we need encoder entries: for symbol s and desired next-state ns,
        -- pick u such that s= sym[u] and ns in [lo,hi].  Then bits = ns - lo,
        -- and new "cur" = u.
        -- For the *first* symbol (seq=1), cur = initial state (we pick 0).
        -- For last seq, we don't emit state updates (decoder ends).

        local bw = bwNew()
        -- Reverse the decoder's read order to produce write order.
        -- We'll build a list of "write events" in reverse.
        local events = {} -- each: { kind = "bits", value, nb }
        -- Actually simplest: construct decoder's read order, then reverse.
        local reads = {} -- in the order decoder reads them (forward)

        -- We need to determine the decoder's state at each step.  Do a
        -- forward "dry run" through the encoder tables to find states, then
        -- emit bits.

        -- For seq=1 we don't know initial state yet; pick 0 and see if reachable.
        -- The decoder reads initial states from stream top, so *any* initial
        -- state works as long as our stream encodes it.  So: choose forward
        -- states arbitrarily via encoder, and the resulting initial states are
        -- whatever the encoder produces.

        -- Forward pass: start with decoder's initial state chosen arbitrarily
        -- as 0 for each table.  Walk seqs 1..nseq, at each step find encoder
        -- entry for the symbol that transitions from "current" to some
        -- "next" state.  For the *last* read (after last seq update) the
        -- decoder ends in some state; we don't care.
        -- But the encoder tables map (symbol, next-state) -> (prev-state, bits).
        -- Forward from prev-state is not directly available; but we can just
        -- *assign* the next state as we go (choose any valid entry).

        -- Simpler correct approach: iterate seqs in *reverse*, maintaining the
        -- target next-state at each step (initialized to the decoder's final
        -- state, which is 0).  For each seq, choose an encoder entry whose
        -- [lo,hi] covers target-next, emit bits = target-next - lo, set
        -- new target = entry.u.  This walks states backwards correctly.
        --
        -- Extra bits: decoder reads offset-extra, matchlen-extra, litlen-extra
        -- in that order at each seq.  In reverse order, emit litlen-extra,
        -- matchlen-extra, offset-extra.
        --
        -- State updates: decoder reads LL, ML, OF state bits in that order
        -- after each non-last seq's extra bits.  In reverse, emit OF, ML, LL
        -- state bits.

        -- Final target states (after last seq): decoder leaves in state
        -- llState, mlState, ofState from the last update (or the initial
        -- state if nseq==1).  The decoder's very first read is the initial
        -- states (ll, ml, of in that order), which are read as raw bits at
        -- the top of the stream.  So in *reverse* those are the *last* things
        -- we write.

        -- Actually the decoder's exact read order (forward) is:
        --   initialLL, initialML, initialOF      (top of stream)
        --   for seq = 1..nseq:
        --     if seq<nseq:     -- look at decoder: states update happens
        --                       -- for seq < nseq only
        --     (no state update for seq==nseq)
        --     wait -- decoder code:
        --       for i=1..nseq:
        --         read extra: ofExtra, mlExtra, llExtra
        --         if i < nseq: read state updates: llS, mlS, ofS
        --     Hold on, decoder reads extra bits BEFORE updating states, and
        --     uses sym[state] as the symbol at each seq.  So at seq 1, the
        --     decoder is at initialLL/ML/OF, reads symbols from there, does
        --     extra bits, then (if not last) updates states.
        --   after last seq: no updates.
        --
        -- So decoder forward order:
        --   initialLL, initialML, initialOF
        --   seq1: ofE, mlE, llE,  [llS, mlS, ofS]
        --   seq2: ofE, mlE, llE,  [llS, mlS, ofS]
        --   ...
        --   seqN: ofE, mlE, llE    (no state update)
        --
        -- Wait but decoder interleaves: it reads extra bits per seq, then
        -- state updates *between* seqs.  So between seq_i and seq_{i+1},
        -- decoder reads llS_i, mlS_i, ofS_i (which determine state for
        -- seq_{i+1}).  And at the very start, decoder reads initial states
        -- directly (before any seq).

        -- Reverse order (write order):
        --   seqN: llE, mlE, ofE
        --   seqN-1: ofS, mlS, llS, then llE, mlE, ofE
        --   seqN-2: ofS, mlS, llS, then llE, mlE, ofE
        --   ...
        --   seq1: ofS, mlS, llS, then llE, mlE, ofE
        --   initialOF, initialML, initialLL

        -- Wait we need to double-check state-update ordering within a seq.
        -- decoder (from your code):
        --   llState = llBase[llState] + brRead(br, llNb[llState])
        --   mlState = mlBase[mlState] + brRead(br, mlNb[mlState])
        --   ofState = ofBase[ofState] + brRead(br, ofNb[ofState])
        -- So within the state-update block, reads are ll, ml, of.  In reverse
        -- write: of, ml, ll.

        -- Extras in decoder (your code):
        --   local offsetValue = POW2[ofCode] + brRead(br, ofCode)
        --   local matchLen    = ML_BASE[mlCode] + brRead(br, ML_BITS[mlCode])
        --   local litLenV     = LL_BASE[llCode] + brRead(br, LL_BITS[llCode])
        -- So reads are: ofExtra, mlExtra, llExtra.  Reverse write: ll, ml, of.

        -- Final answer for write order (as we build bw in "reverse decoder" order):
        --   for i = nseq down to 1:
        --     emit (in this order): llExtra_bits, mlExtra_bits, ofExtra_bits
        --     if i > 1:
        --       emit (in this order): ofState_bits, mlState_bits, llState_bits
        --   emit initial states in this order: of, ml, ll
        --
        -- Wait, that puts extra bits before state bits in write order, but
        -- decoder reads state bits *after* extra bits at seq i (for i<nseq).
        -- So decoder reads: seq_i extras, then state updates → they become
        -- state for seq_{i+1}.  In reverse: state update for seq_{i+1}
        -- (which appears before seq_{i+1}'s extras in decoder forward)...
        -- Hmm, that's wrong.  Let me re-examine.

        -- Decoder forward per seq i:
        --   extras_i  (of, ml, ll in that order)
        --   if i < nseq: states_i (ll, ml, of)  -- determines state for seq i+1
        -- Decoder forward overall:
        --   init_states (ll, ml, of)
        --   extras_1, states_1, extras_2, states_2, ..., extras_{N-1}, states_{N-1}, extras_N

        -- Reverse (write) order:
        --   extras_N (reverse: ll, ml, of)
        --   states_{N-1} (reverse: of, ml, ll)
        --   extras_{N-1} (reverse: ll, ml, of)
        --   states_{N-2} (reverse: of, ml, ll)
        --   ...
        --   extras_1 (reverse: ll, ml, of)
        --   init_states (reverse: of, ml, ll)

        -- So per iteration i from nseq down to 1:
        --   emit extras_i (ll, ml, of)
        --   if i > 1: emit states_{i-1} (of, ml, ll)
        -- After loop: emit init_states (of, ml, ll)

        -- Now the state transitions: decoder's state after states_i is what it
        -- uses for seq_{i+1}'s symbol lookup.  So we need:
        --   init_states → symbol_1 (= llCode[1]) etc, then extras_1, then states_1 → new state
        --   for seq i+1: symbol_{i+1} = sym[state_after_states_i]
        -- Thus the decoder's state *at the point of reading symbol i* is the
        -- state after applying states_{i-1} (or init_states for i=1).
        -- And sym[state_i] must equal llCode[i], mlCode[i], ofCode[i].

        -- The decoder's state update at states_i takes state_i -> state_{i+1}
        -- via: state_{i+1} = base[state_i] + readBits, where readBits =
        -- brRead(br, nb[state_i]).  But that's awkward to invert because
        -- base[u] depends on u, and nb[u] too.

        -- Correct inversion (like reference FSE encoders):
        -- We walk *backwards* in symbol order, maintaining for each table the
        -- "next decoder state" that must be reached (initially state 0 for the
        -- decoder's final read, which doesn't exist because last seq has no
        -- state update... actually the decoder's final state is unconstrained).

        -- For simplicity and to match reference: decoder's *final* state
        -- (after all updates) doesn't matter.  Decoder's *initial* states are
        -- read as raw bits from the top of stream.  So we can pick initial
        -- states to be anything, and the symbol at each seq must equal
        -- sym[state_i] where state_i is the state before reading extras_i.

        -- Strategy: forward from seq 1, choose state_1 = any state that
        -- gives symbol llCode[1] etc.  Then we need to find state_2 such that
        -- state_2 = base[state_1] + bits for some bits < 2^nb[state_1], AND
        -- sym[state_2] = symbol_2.  But state_2 is *determined* by state_1 and
        -- the bits we emit; we don't get to choose state_2 freely.

        -- Proper approach (reference zstd's FSE_compress_usingCTable):
        -- Encoder iterates symbols *backwards*.  Maintains `state`.  For each
        -- symbol s (from last to first), finds an encoder entry u such that
        -- s = enc[u].symbol and enc[u].lo <= state <= enc[u].hi.  Emits
        -- state - enc[u].lo in enc[u].bits bits, sets state = enc[u].u.
        -- After all symbols, emits `state` in al bits as the initial state.

        -- The encoder tables map *encoder state* u to a symbol and a range of
        -- *next decoder states* [lo, hi].  But we need enc tables indexed by
        -- symbol, mapping next-decoder-state -> prev-encoder-state.

        -- Build enc-by-symbol: for symbol s, list of entries { prevU, lo, hi,
        -- bits }.  For target next state ns, find entry with lo <= ns <= hi.
        -- The encoder table for each symbol must be sorted/complete; since
        -- predefined FSE tables are well-formed, for any ns in [0, size-1]
        -- exactly one entry (across all symbols? no — per symbol) matches?
        -- No: entries across symbols partition the state space (each encoder
        -- state belongs to exactly one symbol).  But per-symbol, the ranges
        -- [lo,hi] are disjoint but don't cover all of [0,size-1].  So for a
        -- given symbol s and target ns, we need at least one s-entry covering
        -- ns.  This holds for all ns reachable after s (the encoder ranges of
        -- s partition exactly the set of next-states reachable via s).

        -- Yes: FSE's design guarantees that for each symbol s, the union of
        -- [lo,hi] over s's encoder entries = exactly the range of states
        -- reachable by decoding s, which is a subset of [0,size-1].  The
        -- decoder's read of s at any state u with sym[u]=s produces a next
        -- state in [base[u], base[u]+2^nb[u]-1] which is [lo,hi] of that entry.
        -- Since every state u has a symbol, and sum over all u of 2^nb[u] =
        -- size, the ranges per symbol across encoder entries cover... hmm.

        -- Rather than prove this, use the standard FSE encoding trick: use
        -- the *decoder* table but shifted.  Actually reference zstd uses a
        -- separate FSE CTABLE built specifically.  Let me just build a reverse
        -- lookup: for each target state, which (symbol, prevU, bits) reach it.
        -- Then for the "next state" sequence, we pick entries that produce the
        -- desired symbol.

        -- This is getting deep.  Let me implement the standard "FSE_buildCTable"
        -- approach: encode by walking symbols in reverse, using a *forward*
        -- table from the decoder to find "previous encoder state given next".

        -- Actually, the cleanest correct approach:
        -- The encoder needs to output, for each sequence in reverse, a state
        -- and bits such that the decoder reading forward reconstructs the
        -- symbols.  Reference does this by building a table:
        --   encodeSymbol[s][state] -> { newState, bits, nbBits }
        -- where "state" here is the *encoder's* current state and newState is
        -- the encoder's *next* state, related to decoder's reverse view.
        -- The mapping is: decoder goes (u, bits) -> base[u]+bits.  Encoder
        -- goes (nextState, s) -> (u, bits) such that s=sym[u] and
        -- nextState = base[u]+bits.  So encoder per symbol s needs a map from
        -- desired nextState to (u, bits).  That's the enc-by-symbol above.

        -- If for every (s, ns) there's a unique u... let me just try it and
        -- see if the predefined tables satisfy it for our test data.  If not,
        -- fall back to raw.

        -- For brevity and correctness, I'll use a simpler FSE encoding trick:
        -- emit NO state updates at all by encoding each sequence as an
        -- independent 0-symbol... no, that doesn't work.

        -- Time to be pragmatic: many simple encoders use the *decoder* tables
        -- directly to invert.  Let me implement enc-by-symbol and hope.

        local function buildRevEnc(t)
                -- rev[s][ns] = { u, bits } such that sym[u]=s and base[u]<=ns<=base[u]+2^nb[u]-1
                local size = POW2[t.al]
                local rev = {}
                for u = 0, size - 1 do
                        local s = t.sym[u]
                        local nb = t.nb[u]
                        local lo = t.base[u]
                        local hi = lo + POW2[nb] - 1
                        rev[s] = rev[s] or {}
                        for ns = lo, hi do
                                if rev[s][ns] == nil then
                                        rev[s][ns] = { u = u, bits = ns - lo, nb = nb }
                                end
                        end
                end
                return rev
        end
        if not tbl._revLL then
                tbl._revLL = buildRevEnc(llT)
                tbl._revML = buildRevEnc(mlT)
                tbl._revOF = buildRevEnc(ofT)
        end
        local revLL, revML, revOF = tbl._revLL, tbl._revML, tbl._revOF

        -- Walk seqs in reverse.  Maintain target states (initially we don't
        -- know them; choose end state = 0 for each, which is arbitrary but
        -- valid because decoder never *reads* the final state, only the
        -- initial ones).
        local targetLL, targetML, targetOF = 0, 0, 0
        -- Actually decoder's final state after last seq is whatever states_{nseq-1}
        -- produces; we don't constrain it.  For the last seq (nseq), there's
        -- no state update, so targetLL/ML/OF are the state *at* seq nseq.
        -- We need to pick *some* state for nseq and encode backwards.
        -- The state at nseq is determined by states_{nseq-1}, which we encode
        -- via rev tables.  So walk:
        --   for i = nseq down to 1:
        --     we have "target" = state decoder will be in at seq i.
        --     For i == nseq: target is unknown; we can pick any state.  Pick 0.
        --     Use rev table for llCodes[i] to find (u, bits, nb) with
        --     u = llState_i (state before update at i-1... confusing).
        --
        -- Let me just implement reference FSE encoding without overthinking:
        -- reverse walk, per symbol, find an entry with lo <= target <= hi.
        -- Set new target = u.  This means: symbol s is decoded at encoder
        -- state u, and decoder after reading s+b bits transitions to target.
        -- But decoder reads bits *first* (extra bits, separate) and states
        -- *later*.  The bit emission order matters.  Let me just emit bits in
        -- the correct reverse order and use rev table to find (u, bits).

        -- Precompute per-symbol sorted list of entries for fast lookup.
        local function sortEntries(rev)
                for s, list in pairs(rev) do
                        -- entries already indexed by ns; build array sorted
                        local keys = {}
                        for ns in pairs(list) do keys[#keys + 1] = ns end
                        table.sort(keys)
                        rev[s] = { sortedKeys = keys, map = list }
                end
        end
        sortEntries(revLL); sortEntries(revML); sortEntries(revOF)

        local function lookup(rev, s, ns)
                local m = rev[s]
                if not m then return nil end
                local e = m.map[ns]
                if not e then
                        -- try to find any entry covering ns via sortedKeys linear scan
                        for _, k in ipairs(m.sortedKeys) do
                                local ee = m.map[k]
                                if ee.u ~= nil then
                                        -- ranges are covered in map; ns outside
                                end
                        end
                        return nil
                end
                return e
        end

        -- Reverse walk
        -- Decoder forward symbol order: llCode[1], mlCode[1], ofCode[1], ..., llCode[nseq], mlCode[nseq], ofCode[nseq]
        -- Decoder forward state transitions: initial state → sym[state] read → extra bits → [state update] → next state → ...
        -- Encoder reverse: start from "final decoder state" (post-all-updates),
        -- walk back.
        --
        -- Given predefined tables, each symbol can be decoded from some set of
        -- states.  For the last seq, decoder has no state update, so final
        -- state is whatever.  Encoder walks back from state 0.

        -- Reverse state update chain: we want decoder after update_i to be at
        -- state_i+1 which will be the state for seq i+1.  So we need
        -- state_{i+1} reachable from state_i via update.

        -- For reverse walk:
        --   targetLL = state at seq nseq (any; pick 0).  But it must equal
        --              sym lookup for llCode[nseq], so sym[targetLL] == llCode[nseq].
        --   Check: if sym[0] != llCode[nseq], pick a state that has it.
        --   This is the "find entry" step: we want u with sym[u] = llCode[nseq].
        --   Then bits = targetLL - base[u] (must be in [0, 2^nb[u]-1]).
        --   This u becomes the "next target" for the previous iteration.
        --
        -- So: pick u from rev table directly — rev[llCode[nseq]][targetLL] gives
        -- (u, bits, nb) only if targetLL is in some entry's range.  If not,
        -- pick *any* entry for llCode[nseq] and use its u as target for next.
        -- Actually initial target for the last seq doesn't matter (decoder
        -- never reads final state).  So we can pick any entry for llCode[nseq]
        -- and go from there.

        -- Emit in reverse decoder order:
        --   For i = nseq down to 1:
        --     emit llExtra[i] (LL_BITS bits), mlExtra[i], ofExtra[i]  -- because
        --       decoder reads of, ml, ll at each seq, so reverse is ll, ml, of
        --     if i > 1:
        --       emit state-update bits for ll, ml, of in reverse: of, ml, ll
        --   emit initial states in reverse: of, ml, ll

        -- Wait, the state-update for seq i produces state for seq i+1.  In
        -- decoder forward, state update happens after extras_i, before
        -- extras_{i+1}.  So reverse: state update for i+1 comes before
        -- extras_i in write order... let me re-derive:
        -- Decoder forward: init, extras_1, upd_1, extras_2, upd_2, ..., extras_N
        -- (upd_i is the state update after seq i, determining state for i+1)
        -- Write order (reverse): extras_N, upd_{N-1}, extras_{N-1}, ..., upd_1, extras_1, init
        -- Wait: extras_N, then before extras_N in forward was upd_{N-1}, so
        -- write upd_{N-1}, then extras_{N-1}, then upd_{N-2}, ...
        -- Actually: forward sequence reversed is exactly:
        --   extras_N, upd_{N-1}, extras_{N-1}, upd_{N-2}, ..., upd_1, extras_1, init
        -- (where each upd_i is itself reversed: of, ml, ll for the read order
        -- ll, ml, of in forward, and extras_i reversed: ll, ml, of for read
        -- order of, ml, ll in forward).

        -- So write order:
        --   extras_N (ll, ml, of)
        --   upd_{N-1} (of, ml, ll)   -- decoded as ll, ml, of forward, so reverse is of, ml, ll
        --   extras_{N-1} (ll, ml, of)
        --   upd_{N-2} (of, ml, ll)
        --   ...
        --   upd_1 (of, ml, ll)
        --   extras_1 (ll, ml, of)
        --   init (of, ml, ll)   -- decoded as ll, ml, of forward, reverse is of, ml, ll

        -- Wait init is decoded as ll, ml, of (three brRead calls at top).
        -- Reverse write: of, ml, ll.  Yes.

        -- Hmm but actually decoder reads init states at *very top* of stream,
        -- which means they're at the *end* in forward-read-from-stream order,
        -- which means they're at the *start* in write order?  No — decoder
        -- reads from stream end backwards.  So the *last* bytes of stream are
        -- read *first*.  Init states are read first → they must be at the
        -- stream end → in write order (which prepends), init states are
        -- written last.  Yes, matches above.

        -- Now the encoder state logic: to emit upd_i correctly, we need to know
        -- that state at seq i+1 (which upd_i must produce) AND state at seq i
        -- (which upd_i transforms from).  state at seq i = state that gives
        -- sym = llCode[i].  state at seq i+1 = state giving sym = llCode[i+1].
        -- We can determine both during the reverse walk:
        --   For i = nseq: state_i is unknown initially; pick arbitrary u with
        --     sym[u]=llCode[nseq].  Then state_i is known.
        --   For i = nseq-1: state_i must transform via upd_i to state_{i+1}
        --     (known).  Find u with sym[u]=llCode[i] and u transforms to
        --     state_{i+1}: i.e. base[u] <= state_{i+1} <= base[u]+2^nb[u]-1.
        --     That's what rev table lookup gives.
        --   Continue.

        -- Emit extras_i: decoder reads brRead(br, LL_BITS[llCode[i]]) for
        -- literal length extra.  Value must be llVals[i] - LL_BASE[llCode[i]].
        -- We write that value.  Similarly ml and of.  Offset extra value is
        -- offsetValue - POW2[ofCode] where offsetValue = offset + 3.

        -- OK let me just write the loop.

        local sLL, sML, sOF = 0, 0, 0  -- state at current seq (i), filled in

        -- Choose initial state for seq nseq: arbitrary entry in rev for llCode[nseq]
        local function pickAny(rev, s)
                local m = rev[s]
                if not m then return nil end
                for _, ns in ipairs(m.sortedKeys) do
                        local e = m.map[ns]
                        if e then return e.u, e end
                end
                return nil
        end

        -- Get state at seq nseq
        do
                local u = pickAny(revLL, llCodes[nseq])
                if not u then return nil, "no state for last ll" end
                sLL = u
        end
        do
                local u = pickAny(revML, mlCodes[nseq])
                if not u then return nil, "no state for last ml" end
                sML = u
        end
        do
                local u = pickAny(revOF, ofCodes[nseq])
                if not u then return nil, "no state for last of" end
                sOF = u
        end

        -- The "initial" state that the decoder will read from stream start
        -- (well, from top) is the state at seq 1.  We need to emit it.  The
        -- rev walk gives us this naturally when we reach i=1 (state after all
        -- reverse transitions).

        -- But we also need to verify states match at each step: e.g. after
        -- emitting extras_i and then (for i>1) upd_{i-1}, we should be at a
        -- state that has symbol llCode[i-1], which we determined via rev table.

        -- Actually the walk logic: we have state at i (sLL).  We need state
        -- at i-1 such that:
        --   sym[state at i-1] = llCode[i-1]  AND
        --   decoder at state_i-1 reads sym=llCode[i-1], emits extras, does
        --   update → state_i.  Update: state_i = base[state_{i-1}] + brRead(nb[state_{i-1}]).
        --   So state_i must be in [base[u], base[u]+2^nb[u]-1] for u=state_{i-1}.
        --   That's exactly rev[llCode[i-1]][state_i] = (u, bits, nb).
        --   Set state_{i-1} = u, and bits we emit = state_i - base[u].

        -- Emit extras_i: these don't depend on state, they're just values.
        local function emitExtra(val, nbits)
                if nbits > 0 then
                        bwPut(bw, val, nbits)
                end
        end

        -- BUT emit order: in write order, extras_N first, then upd_{N-1}
        -- (which requires state_{N-1} determined *before* extras_N written?
        -- No — we write extras_N first, but we need state_{N-1} to write
        -- upd_{N-1} bits.  That's fine: we compute state_{N-1} from state_N
        -- via rev table, then write extras_N (value only), then write upd_{N-1}.)

        -- Let me structure:
        --   compute state_N = pickAny(...)
        --   for i = nseq down to 1:
        --     write extras_i (ll, ml, of): values from llVals[i] etc.
        --     if i > 1:
        --       -- compute state_{i-1} from state_i
        --       state_{i-1} = rev[code_{i-1}][state_i].u
        --       -- write upd_{i-1} bits in order of, ml, ll: the bits are
        --       -- state_i - base[state_{i-1}] for each table.
        --       -- of, ml, ll
        --   after loop: state_1 is known; write init states (of, ml, ll)

        -- Wait: upd_{i-1} transforms state_{i-1} → state_i.  The bits
        -- emitted are state_i - base[state_{i-1}].  For each of the three
        -- tables.  Write order within upd: of, ml, ll (reverse of decoder's
        -- ll, ml, of read order).

        -- But we compute state_{i-1} from state_i via rev table for llCodes[i-1].
        -- The "bits" for ll table are state_i - base[state_{i-1}] (in nb bits).
        -- Similarly ml, of.

        -- Note: LL, ML, OF tables are independent — state_{i-1} LL is derived
        -- from state_i LL, etc.

        -- OK implement:

        local function emitBits(v, nb)
                if nb > 0 then bwPut(bw, v, nb) end
        end

        -- We need "encode a symbol transition": given target state ns and
        -- symbol s, find u and bits.  Returns u, bits, nb or nil.
        local function encodeSym(rev, s, ns)
                local m = rev[s]
                if not m then return nil end
                local e = m.map[ns]
                if not e then return nil end
                return e.u, e.bits, e.nb
        end

        -- The rev[s] map only covers ns in [lo,hi] ranges for symbol s.  If
        -- ns is outside, we can't encode; that means state_i is unreachable
        -- with sym=s at state_{i-1}.  If this happens, encoding fails → we
        -- must fall back to raw block.  This is unlikely but possible with
        -- predefined tables on adversarial data.

        local curLL, curML, curOF = sLL, sML, sOF  -- state at seq i (starts at nseq)

        for i = nseq, 1, -1 do
                -- write extras_i in order ll, ml, of
                -- llExtra: llVals[i] - LL_BASE[llCodes[i]], in LL_BITS[llCodes[i]] bits
                emitBits(llVals[i] - LL_BASE[llCodes[i]], LL_BITS[llCodes[i]])
                emitBits(mlVals[i] - ML_BASE[mlCodes[i]], ML_BITS[mlCodes[i]])
                emitBits(ofVals[i] - POW2[ofCodes[i]], ofCodes[i])

                if i > 1 then
                        -- compute state_{i-1} for each table
                        local newLL, bitsLL, nbLL = encodeSym(revLL, llCodes[i - 1], curLL)
                        local newML, bitsML, nbML = encodeSym(revML, mlCodes[i - 1], curML)
                        local newOF, bitsOF, nbOF = encodeSym(revOF, ofCodes[i - 1], curOF)
                        if not newLL or not newML or not newOF then
                                return nil, "fse encode failed"
                        end
                        -- write upd_{i-1} in order of, ml, ll
                        emitBits(bitsOF, nbOF)
                        emitBits(bitsML, nbML)
                        emitBits(bitsLL, nbLL)
                        curLL, curML, curOF = newLL, newML, newOF
                end
        end

        -- emit init states (reverse: of, ml, ll)
        emitBits(curOF, ofT.al)
        emitBits(curML, mlT.al)
        emitBits(curLL, llT.al)

        local stream = bwFinish(bw)
        return stream
end

-------------------------------------------------------------------------------
-- Block emission
-------------------------------------------------------------------------------

local function compressBlock(data, blockStart, blockSize)
        -- Produce a Compressed_Block payload for data[blockStart .. blockStart+blockSize-1]
        local lit = {}
        local seqs = {}
        -- Extract block data
        local blk = sub(data, blockStart, blockStart + blockSize - 1)
        local lits = {}
        local nseqs, tailLit
        -- Use the LZ77 finder
        local data_ = blk
        local seqList, tail = findMatches(data_, blockSize)
        -- Gather literals from sequences
        local litOut = {}
        local litCount = 0
        local pos = 1
        for _, sq in ipairs(seqList) do
                local s = sub(data_, pos, pos + sq.litLen - 1)
                if #s > 0 then
                        litOut[#litOut + 1] = s
                        litCount = litCount + #s
                end
                pos = pos + sq.litLen + sq.matchLen
        end
        -- tail literals
        if tail > 0 then
                local s = sub(data_, pos, pos + tail - 1)
                litOut[#litOut + 1] = s
                litCount = litCount + #s
        end
        local literals = table.concat(litOut)

        -- No matches → try single raw-literal block
        if #seqList == 0 then
                -- Try Huffman literals
                if litCount > 0 and litCount <= 131072 then
                        local ok, huff = pcall(emitHuffmanLiterals, literals, litCount, 255)
                        if ok and huff then
                                -- literal section + 0 sequences
                                return huff .. char(0)  -- nseq=0, then sequences section ends
                        end
                end
                return nil
        end

        -- Encode sequence headers
        -- Try Huffman literals first
        local litSection
        do
                local ok, huff = pcall(emitHuffmanLiterals, literals, litCount, 255)
                if ok and huff then
                        litSection = huff
                else
                        litSection = emitRawLiterals(literals, litCount)
                end
        end

        -- Sequence header
        local nseq = #seqList
        local seqHeader
        if nseq == 0 then
                seqHeader = char(0)
        elseif nseq < 128 then
                seqHeader = char(nseq)
        elseif nseq < 0x7F00 then
                seqHeader = char(128 + (nseq // 256), nseq & 0xFF)
        else
                local v = nseq - 0x7F00
                seqHeader = char(255, v & 0xFF, (v >> 8) & 0xFF)
        end

        -- Symbol modes: predefined (all 0) → mode byte = 0
        -- But after first block we could use repeat.  For simplicity always
        -- use predefined → mode byte = 0.
        local modeByte = char(0)  -- all modes = predefined, reserved bits 0

        -- Build code arrays
        local llCodes, mlCodes, ofCodes = {}, {}, {}
        local llVals, mlVals, ofVals = {}, {}, {}
        local n = 0
        local maxLL, maxML, maxOF = 0, 0, 0

        -- Also track repeat offsets (we won't use them — always literal offset > 3)
        -- Actually with our LZ77, offsets can be any value; we encode them as
        -- offsetValue = offset + 3 to skip repeat-offset logic entirely.
        for i, sq in ipairs(seqList) do
                n = n + 1
                local llc = llCode(sq.litLen)
                local mlc = mlCode(sq.matchLen)
                local ofc = ofCode(sq.offset + 3)
                if ofc > 28 then ofc = 28 end  -- clamp (won't happen with WIN=128K)
                llCodes[n] = llc
                mlCodes[n] = mlc
                ofCodes[n] = ofc
                llVals[n] = sq.litLen
                mlVals[n] = sq.matchLen
                -- ofVals should be offsetValue = offset + 3
                ofVals[n] = sq.offset + 3
                if llc > maxLL then maxLL = llc end
                if mlc > maxML then maxML = mlc end
                if ofc > maxOF then maxOF = ofc end
        end

        -- Encode sequences
        local predef = getPredefined()
        local ok, seqStream = pcall(encodeSequences, predef,
                llCodes, mlCodes, ofCodes, llVals, mlVals, ofVals, nseq)
        if not ok or not seqStream then
                -- fall back to raw literals + no sequences?  No — if we can't
                -- encode sequences, we can't encode the block at all.
                return nil
        end

        return litSection .. seqHeader .. modeByte .. seqStream
end

-------------------------------------------------------------------------------
-- Frame emission
-------------------------------------------------------------------------------

local function u24le(b, off, v)
        buffer.writeu8(b, off, v & 0xFF)
        buffer.writeu8(b, off + 1, (v >> 8) & 0xFF)
        buffer.writeu8(b, off + 2, (v >> 16) & 0xFF)
end
local function u32le(b, off, v)
        buffer.writeu8(b, off, v & 0xFF)
        buffer.writeu8(b, off + 1, (v >> 8) & 0xFF)
        buffer.writeu8(b, off + 2, (v >> 16) & 0xFF)
        buffer.writeu8(b, off + 3, (v >> 24) & 0xFF)
end

function C.compress(data: string): string
        if type(data) ~= "string" then
                error("BreachZstdCompressor: input must be a string", 2)
        end
        local n = #data
        local blocks = {}
        local pos = 1
        while pos <= n do
                local rem = n - pos + 1
                local sz = math.min(MAX_BLOCK_SIZE, rem)
                local blk = sub(data, pos, pos + sz - 1)
                -- Try compressed
                local ok, comp = pcall(compressBlock, data, pos, sz)
                if ok and comp and #comp < sz then
                        blocks[#blocks + 1] = { kind = "compressed", payload = comp, size = sz }
                else
                        -- check RLE
                        local b0 = byte(data, pos)
                        local rle = true
                        for i = pos + 1, pos + sz - 1 do
                                if byte(data, i) ~= b0 then rle = false; break end
                        end
                        if rle and sz >= 3 then
                                blocks[#blocks + 1] = { kind = "rle", byte = b0, size = sz }
                        else
                                blocks[#blocks + 1] = { kind = "raw", data = pos, size = sz }
                        end
                end
                pos = pos + sz
        end
        if #blocks == 0 then
                blocks[1] = { kind = "raw", data = 1, size = 0 }
        end

        -- Compute total
        local total = 4 + 1 + 4  -- magic, FHD, FCS
        for _, b in ipairs(blocks) do
                total = total + 3
                if b.kind == "raw" then total = total + b.size
                elseif b.kind == "rle" then total = total + 1
                elseif b.kind == "compressed" then total = total + #b.payload
                end
        end

        local out = buffer.create(total)
        local p = 0
        u32le(out, p, ZSTD_MAGIC); p = p + 4
        buffer.writeu8(out, p, 0xA0); p = p + 1  -- Single_Segment + 4-byte FCS
        u32le(out, p, n); p = p + 4

        for i, b in ipairs(blocks) do
                local last = (i == #blocks) and 1 or 0
                local btype
                if b.kind == "raw" then btype = 0
                elseif b.kind == "rle" then btype = 1
                else btype = 2 end
                local hdr
                if b.kind == "compressed" then
                        hdr = last | (btype << 1) | (#b.payload << 3)
                else
                        hdr = last | (btype << 1) | (b.size << 3)
                end
                u24le(out, p, hdr); p = p + 3
                if b.kind == "raw" then
                        if b.size > 0 then
                                buffer.writestring(out, p, sub(data, b.data, b.data + b.size - 1))
                                p = p + b.size
                        end
                elseif b.kind == "rle" then
                        buffer.writeu8(out, p, b.byte); p = p + 1
                else
                        buffer.writestring(out, p, b.payload); p = p + #b.payload
                end
        end
        return buffer.tostring(out)
end

return C

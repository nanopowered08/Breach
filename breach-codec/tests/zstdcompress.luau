--!nonstrict
-- tests/zstdcompress.luau
-- Run: luau tests/zstdcompress.luau

local Zstd = require("../BreachZstd")
local C = require("../Staged/BreachZstdCompress")

local passed, failed = 0, 0
local failures = {}

local function check(cond, msg)
        if cond then
                passed = passed + 1
        else
                failed = failed + 1
                failures[#failures + 1] = msg
                print("  FAIL: " .. msg)
        end
end

local function eq(a, b, msg)
        check(a == b, ("%s (got %s, want %s)"):format(msg, tostring(a), tostring(b)))
end

local function roundtrip(data, label)
        local compressed = C.compress(data)
        local back, err = Zstd.decompress(compressed)
        if back == nil then
                failed = failed + 1
                local m = ("roundtrip [%s]: decompress failed: %s"):format(label or "?", tostring(err))
                failures[#failures + 1] = m
                print("  FAIL: " .. m)
                return nil
        end
        if back ~= data then
                failed = failed + 1
                local m = ("roundtrip [%s]: mismatch in=%d out=%d compressed=%d")
                        :format(label or "?", #data, #back, #compressed)
                failures[#failures + 1] = m
                print("  FAIL: " .. m)
                return nil
        end
        passed = passed + 1
        return compressed
end

local function group(name, fn)
        print("[group] " .. name)
        fn()
end

-- ============================================================
group("frame structure", function()
        local z = C.compress("hello")
        local b1, b2, b3, b4 = string.byte(z, 1, 4)
        eq(b1, 0x28, "magic byte 1")
        eq(b2, 0xB5, "magic byte 2")
        eq(b3, 0x2F, "magic byte 3")
        eq(b4, 0xFD, "magic byte 4")
        eq(string.byte(z, 5), 0xA0, "FHD = 0xA0")

        local data = "the quick brown fox"
        local z2 = C.compress(data)
        local c1, c2, c3, c4 = string.byte(z2, 6, 9)
        local fcs = c1 + c2 * 256 + c3 * 65536 + c4 * 16777216
        eq(fcs, #data, "FCS matches input length")

        roundtrip("", "empty")
        roundtrip("a", "1 byte ascii")
        roundtrip("\0", "1 null byte")
        roundtrip("\255", "1 high byte")
end)

-- ============================================================
group("raw fallback", function()
        local buf = buffer.create(4096)
        local state = 12345
        for i = 0, 4095 do
                state = (state * 1103515245 + 12345) % 2147483648
                buffer.writeu8(buf, i, state % 256)
        end
        roundtrip(buffer.tostring(buf), "random 4K")

        roundtrip("xyzzy", "short ascii")
        roundtrip("\1\2\3\4\5\6\7\8\9", "bytes 1..9")
end)

-- ============================================================
group("RLE path", function()
        local data = string.rep("\0", 10000)
        local z = roundtrip(data, "zeros 10K")
        if z then
                check(#z < #data / 100, "zeros compress >100x")
        end

        roundtrip(string.rep("A", 5000), "A 5K")
        roundtrip(string.rep("\255", 70000), "0xFF 70K")
        roundtrip(string.rep("z", 1000) .. "!", "z*1000 + !")
end)

-- ============================================================
group("literal-only compressed blocks", function()
        local s = ""
        for i = 0, 255 do s = s .. string.char(i) end
        roundtrip(s, "all 256 bytes")

        local s2 = string.rep("a", 1000) .. string.rep("b", 100)
                .. string.rep("c", 10) .. "d"
        roundtrip(s2, "skewed a/b/c/d")
end)

-- ============================================================
group("LZ77 / sequences", function()
        roundtrip(string.rep("hello world ", 100), "hello*100")
        roundtrip(string.rep("abcdefgh", 2000), "periodic 8")
        roundtrip(string.rep("0123456789ABCDEF", 1000), "16-byte motif")
        roundtrip(string.rep("ab", 5000), "ab*5000")

        local data = string.rep("x", 10000) .. "marker" .. string.rep("x", 10000)
        roundtrip(data, "long offset match")

        local lorem = "Lorem ipsum dolor sit amet, consectetur adipiscing elit. "
        roundtrip(string.rep(lorem, 50) .. "end", "lorem * 50")

        local z = roundtrip(string.rep("A", 100000), "A*100K")
        if z then check(#z < 200, "A*100K compresses <200 bytes") end
end)

-- ============================================================
group("Huffman literals", function()
        local buf = {}
        local rng = 1
        for i = 1, 5000 do
                rng = (rng * 1103515245 + 12345) % 2147483648
                buf[i] = string.char(65 + (rng % 4))
        end
        roundtrip(table.concat(buf), "4-symbol random")

        buf = {}
        rng = 7
        for i = 1, 4000 do
                rng = (rng * 1103515245 + 12345) % 2147483648
                buf[i] = string.char(rng % 256)
        end
        roundtrip(table.concat(buf), "256-symbol random")

        roundtrip(string.rep("q", 500), "q*500 (single-symbol fallback)")

        for _, n in ipairs({ 100, 500, 1000, 1023, 1024, 1100, 2000, 5000 }) do
                roundtrip(string.rep("abc", n), ("abc*%d"):format(n))
        end
end)

-- ============================================================
group("sequences with predefined FSE", function()
        roundtrip("ABCDABCD", "1 seq")
        roundtrip("ABCABCABCABCABC", "several seqs")

        local parts = {}
        for i = 1, 200 do
                parts[#parts + 1] = "pattern" .. tostring(i % 10)
        end
        roundtrip(table.concat(parts), "200 seqs")

        roundtrip(string.rep("a", 1000) .. "BCDE" .. string.rep("a", 1000), "large LL")
        roundtrip("ABCD" .. string.rep("ABCD", 500), "large ML")
        roundtrip("ABCD" .. string.rep("x", 60000) .. "ABCD", "large OF")
end)

-- ============================================================
group("block boundaries", function()
        roundtrip(string.rep("ab", 65536), "exact 128K block")
        roundtrip(string.rep("cd", 131072), "2 x 128K")
        roundtrip(string.rep("ef", 65536) .. "tail", "128K + tail")

        local data = string.rep("\0", 50000)
                .. string.rep("hello world ", 10000)
                .. string.rep("x", 30000)
        roundtrip(data, "mixed 200K")
end)

-- ============================================================
group("size sanity", function()
        local data = string.rep("the quick brown fox jumps over the lazy dog. ", 500)
        local z = C.compress(data)
        check(#z < #data, "repeated text compresses")
        roundtrip(data, "repeated text")

        local buf = {}
        local rng = 99
        for i = 1, 1024 do
                rng = (rng * 1103515245 + 12345) % 2147483648
                buf[i] = string.char(rng % 256)
        end
        local noise = table.concat(buf)
        local zn = C.compress(noise)
        check(#zn < #noise + 32, "incompressible doesn't expand much")
        roundtrip(noise, "noise 1K")
end)

-- ============================================================
group("FSE encoder edge cases", function()
        roundtrip("test" .. "test", "1 seq direct")
        roundtrip(string.rep("abcdefghij", 20000), "matches across blocks")
        roundtrip(string.rep("Z", 65536) .. "match" .. string.rep("Z", 65536), "LL=35")
        roundtrip("ABCD" .. string.rep("ABCD", 40000), "ML=52")
end)

-- ============================================================
group("fuzz", function()
        local rng = 424242
        local function rnd(n)
                rng = (rng * 1103515245 + 12345) % 2147483648
                return rng % n
        end
        for trial = 1, 50 do
                local len = 1 + rnd(500)
                local alphabet = 1 + rnd(8)
                local parts = {}
                for i = 1, len do
                        parts[i] = string.char(rnd(alphabet))
                end
                local data = table.concat(parts)
                roundtrip(data, ("fuzz #%d len=%d alpha=%d"):format(trial, len, alphabet))
        end

        rng = 987654
        for trial = 1, 10 do
                local parts = {}
                local n = 100 + rnd(500)
                for _ = 1, n do
                        local k = rnd(6)
                        if k == 0 then parts[#parts + 1] = "abc"
                        elseif k == 1 then parts[#parts + 1] = "defgh"
                        elseif k == 2 then parts[#parts + 1] = "XY"
                        elseif k == 3 then parts[#parts + 1] = string.rep("z", 1 + rnd(20))
                        elseif k == 4 then parts[#parts + 1] = tostring(rnd(1000))
                        else parts[#parts + 1] = string.char(65 + rnd(26))
                        end
                end
                roundtrip(table.concat(parts), ("struct #%d"):format(trial))
        end
end)

-- ============================================================
print(("\n%d passed, %d failed"):format(passed, failed))
if failed > 0 then
        print("\nFailures:")
        for _, m in ipairs(failures) do print("  - " .. m) end
        error("test suite failed", 0)
end

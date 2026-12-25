#!/usr/bin/env python3
"""Turn a binary .rbxm (a mission template or Props.rbxm) into a Luau data module the offline tests can require.

    python3 tools/rbxm_to_lua.py TheDeposit.rbxm breach-codec/tests/_embedded_deposit.luau

Needs `lz4` and `zstandard`. The output of a mission or prop library is CC BY-NC-SA 4.0 data: it matches the
gitignored `tests/_embedded_*.luau` pattern on purpose. Never commit it."""
import math, struct, sys
import lz4.block, zstandard

MATERIALS = {256: "Plastic", 272: "SmoothPlastic", 288: "Neon", 512: "Wood", 528: "WoodPlanks", 784: "Marble", 788: "Basalt",
             800: "Slate", 816: "Concrete", 820: "Limestone", 832: "Granite", 836: "Pavement", 848: "Brick", 864: "Pebble",
             880: "Cobblestone", 896: "Rock", 912: "Sandstone", 1040: "CorrodedMetal", 1056: "DiamondPlate", 1072: "Foil",
             1088: "Metal", 1280: "Grass", 1284: "LeafyGrass", 1296: "Sand", 1312: "Fabric", 1328: "Snow", 1536: "Ice",
             1568: "Glass", 1584: "ForceField",
             1344: "Mud", 1360: "Ground", 1376: "Asphalt", 2304: "Cardboard", 2305: "Carpet", 2306: "CeramicTiles", 2307: "ClayRoofTiles", 2308: "RoofShingles",
             2309: "Leather", 2310: "Plaster", 2311: "Rubber"}
SHAPES = {0: "Ball", 1: "Block", 2: "Cylinder", 3: "Wedge", 4: "CornerWedge"}
AXES = [(1, 0, 0), (0, 1, 0), (0, 0, 1), (-1, 0, 0), (0, -1, 0), (0, 0, -1)]


class R:
    def __init__(self, b): self.b, self.p = b, 0
    def take(self, n):
        v = self.b[self.p:self.p + n]; self.p += n; return v
    def u8(self): return self.take(1)[0]
    def u32(self): return struct.unpack("<I", self.take(4))[0]
    def f32(self): return struct.unpack("<f", self.take(4))[0]
    def f64(self): return struct.unpack("<d", self.take(8))[0]
    def s(self): return self.take(self.u32())
    def done(self): return self.p >= len(self.b)


def words(r, n):
    raw = r.take(4 * n)
    return [(raw[i] << 24) | (raw[n + i] << 16) | (raw[2 * n + i] << 8) | raw[3 * n + i] for i in range(n)]
def zig(v): return (v >> 1) ^ -(v & 1)
def floats(r, n): return [struct.unpack(">f", struct.pack(">I", ((v >> 1) | ((v & 1) << 31)) & 0xFFFFFFFF))[0] for v in words(r, n)]
def refs(r, n):
    out, acc = [], 0
    for v in words(r, n):
        acc += zig(v); out.append(acc)
    return out


def euler_xyz(m):
    """Row-major rotation -> Roblox ToEulerAnglesXYZ (R = Rx * Ry * Rz)."""
    r00, r01, r02, r10, r11, r12, r20, r21, r22 = m
    sy = max(-1.0, min(1.0, r02))
    if abs(sy) < 0.999999:
        return math.atan2(-r12, r22), math.asin(sy), math.atan2(-r01, r00)
    return math.atan2(r21, r11), math.asin(sy), 0.0


def attributes(blob):
    if not blob: return {}
    r, out = R(blob), {}
    for _ in range(r.u32()):
        name = r.s().decode("utf-8", "replace"); t = r.u8()
        if t == 0x02: v = r.s().decode("utf-8", "replace")
        elif t == 0x03: v = r.u8() != 0
        elif t == 0x04: v = struct.unpack("<i", r.take(4))[0]
        elif t == 0x05: v = r.f32()
        elif t == 0x06: v = r.f64()
        elif t == 0x09: v = {"Scale": r.f32(), "Offset": struct.unpack("<i", r.take(4))[0]}
        elif t == 0x0A: v = [r.take(16)] and {}
        elif t == 0x0E: v = r.u32()
        elif t == 0x0F: v = {"R": r.f32(), "G": r.f32(), "B": r.f32()}
        elif t == 0x10: v = {"X": r.f32(), "Y": r.f32()}
        elif t == 0x11: v = {"X": r.f32(), "Y": r.f32(), "Z": r.f32()}
        elif t == 0x14:
            pos = {"X": r.f32(), "Y": r.f32(), "Z": r.f32()}
            if r.u8() == 0: r.take(36)
            v = {"Position": pos}
        elif t == 0x17: v = [{"Time": a, "Value": b, "Envelope": c} for c, a, b in [(r.f32(), r.f32(), r.f32()) for _ in range(r.u32())]]
        elif t == 0x19: v = [(r.f32(), r.f32(), r.f32(), r.f32(), r.f32()) and {} for _ in range(r.u32())]
        elif t == 0x1B: v = {"Min": r.f32(), "Max": r.f32()}
        else:
            sys.stderr.write("attribute %s: type 0x%02x not read, rest of this blob skipped\n" % (name, t)); break
        out[name] = v
    return out


def read(path):
    r = R(open(path, "rb").read())
    assert r.take(8) == b"<roblox!", "not a binary rbxm"
    r.take(8 + 16)
    classes, inst, parent_of, order = {}, {}, {}, []
    while not r.done():
        name = r.take(4); clen, ulen, _ = r.u32(), r.u32(), r.u32()
        if clen == 0: data = r.take(ulen)
        else:
            comp = r.take(clen)
            if comp[:4] == b"\x28\xb5\x2f\xfd": data = zstandard.ZstdDecompressor().decompress(comp, max_output_size=ulen)
            else: data = lz4.block.decompress(comp, uncompressed_size=ulen)
        c = R(data)
        if name == b"INST":
            cid = c.u32(); cname = c.s().decode(); c.u8(); n = c.u32(); ids = refs(c, n)
            classes[cid] = ids
            for i in ids: inst[i] = {"ClassName": cname, "Name": cname, "Attrs": {}, "Props": {}, "Children": []}
        elif name == b"PROP":
            cid = c.u32(); pname = c.s().decode(); t = c.u8(); ids = classes[cid]; n = len(ids)
            if t == 0x01:
                vals = [c.s() for _ in range(n)]
                for i, v in zip(ids, vals):
                    if pname == "Name": inst[i]["Name"] = v.decode("utf-8", "replace")
                    elif pname == "AttributesSerialize": inst[i]["Attrs"] = attributes(v)
                    elif pname in ("Source", "Value"): inst[i]["Props"][pname] = v.decode("utf-8", "replace")
            elif t == 0x02:
                for i in ids:
                    v = c.u8() != 0
                    if pname in ("Value", "CanCollide"): inst[i]["Props"][pname] = v
            elif t in (0x03, 0x04, 0x05):
                vals = [zig(v) for v in words(c, n)] if t == 0x03 else floats(c, n) if t == 0x04 else [c.f64() for _ in range(n)]
                if pname in ("Value", "Transparency"):
                    for i, v in zip(ids, vals): inst[i]["Props"][pname] = v
            elif t == 0x0E:
                x, y, z = floats(c, n), floats(c, n), floats(c, n)
                if pname.lower() == "size":
                    for k, i in enumerate(ids): inst[i]["Props"]["Size"] = {"X": x[k], "Y": y[k], "Z": z[k]}
            elif t == 0x10:
                rots = []
                for _ in range(n):
                    rid = c.u8()
                    if rid == 0: rots.append([c.f32() for _ in range(9)])
                    else:
                        right, up = AXES[(rid - 1) // 6], AXES[(rid - 1) % 6]
                        back = (right[1] * up[2] - right[2] * up[1], right[2] * up[0] - right[0] * up[2], right[0] * up[1] - right[1] * up[0])
                        rots.append([right[0], up[0], back[0], right[1], up[1], back[1], right[2], up[2], back[2]])
                x, y, z = floats(c, n), floats(c, n), floats(c, n)
                if pname == "CFrame":
                    for k, i in enumerate(ids):
                        rx, ry, rz = euler_xyz(rots[k])
                        inst[i]["Props"]["CFrame"] = {"Position": {"X": x[k], "Y": y[k], "Z": z[k]}, "EulerXYZ": {"X": rx, "Y": ry, "Z": rz}}
            elif t == 0x1A:
                raw = c.take(3 * n)
                if pname == "Color3uint8":
                    for k, i in enumerate(ids): inst[i]["Props"]["Color"] = {"R": raw[k] / 255, "G": raw[n + k] / 255, "B": raw[2 * n + k] / 255}
            elif t == 0x12:
                vals = words(c, n)
                table = MATERIALS if pname == "Material" else SHAPES if pname == "shape" else None
                if table:
                    for i, v in zip(ids, vals): inst[i]["Props"]["Material" if pname == "Material" else "Shape"] = table.get(v, v)
        elif name == b"PRNT":
            c.u8(); n = c.u32(); kids, pars = refs(c, n), refs(c, n)
            for k, p in zip(kids, pars):
                if p == -1: order.append(k)
                else: inst[p]["Children"].append(inst[k])
        elif name == b"END\0": break
    return [inst[i] for i in order]


def lua(v):
    if v is None: return "nil"
    if isinstance(v, bool): return "true" if v else "false"
    if isinstance(v, str):
        return '"' + "".join("\\\\" if ch == "\\" else '\\"' if ch == '"' else "\\n" if ch == "\n" else
                              "\\%03d" % ord(ch) if ord(ch) < 32 else ch for ch in v) + '"'
    if isinstance(v, (int, float)):
        if v != v: return "0/0"
        if v in (math.inf, -math.inf): return "math.huge" if v > 0 else "-math.huge"
        return str(int(v)) if float(v).is_integer() and abs(v) < 2 ** 53 else repr(round(float(v), 6))
    if isinstance(v, (list, tuple)): return "{" + ",".join(lua(x) for x in v) + "}"
    return "{" + ",".join("[%s]=%s" % (lua(k), lua(x)) for k, x in v.items()) + "}"


def emit(roots, out):
    """One builder function per batch of nodes: Luau limits the constants a single function can hold."""
    lines, count = ["-- GENERATED by tools/rbxm_to_lua.py. CC BY-NC-SA data: do not commit.", "local N, F = {}, {}"], 0
    flat = []
    def walk(node, parent):
        nonlocal count
        count += 1; me = count
        flat.append((me, parent, node))
        for child in node["Children"]: walk(child, me)
    for root in roots: walk(root, 0)
    for start in range(0, len(flat), 200):
        lines.append("F[#F+1]=function()")
        for me, parent, node in flat[start:start + 200]:
            lines.append("N[%d]={ClassName=%s,Name=%s,Attrs=%s,Props=%s,Children={}}" % (me, lua(node["ClassName"]), lua(node["Name"]), lua(node["Attrs"]), lua(node["Props"])))
            if parent: lines.append("table.insert(N[%d].Children,N[%d])" % (parent, me))
        lines.append("end")
    lines.append("for _,f in ipairs(F) do f() end")
    lines.append("return {%s}" % ",".join("N[%d]" % me for me, p, _ in flat if p == 0))
    open(out, "w", encoding="utf-8", newline="\n").write("\n".join(lines) + "\n")
    return count


if __name__ == "__main__":
    print(emit(read(sys.argv[1]), sys.argv[2]), "instances")

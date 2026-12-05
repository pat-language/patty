#!/usr/bin/env python3
"""Random scripts for tools/vt_replay: terminal output mixing text (wide,
combining, invalid UTF-8), controls, CSI, SGR, modes, ESC, OSC, DCS and
APC strings, cut at random points, with resizes, view scrolls and
selections between the pieces.

    tools/vt_replay/fuzz.py SEED COUNT OUTDIR
"""
import os, random, sys, base64

TEXT = ["a", "b", "hello", "x y", "  ", "é", "é", "中", "文字", "😀", "a‍b", "❤️",
        "(x)", "[a]", "{b}", "<c>", "a,b", "path/to", " ", "ab̈c", "\U0001f468‍\U0001f469"]
CSI_FINALS = "@ABCDEFGHIJKLMPSTXZ`abcdefghlmnrstu"
MODES = [1, 3, 6, 7, 12, 25, 47, 1000, 1002, 1003, 1004, 1005, 1006, 1007, 1042, 1047, 1049, 2004, 2026, 9999]

def num(r):
    return str(r.choice([0, 1, 1, 2, 3, 5, 8, 13, 20, 40, 100, 300, 70000]))

def piece(r):
    k = r.random()
    if k < 0.30:
        return r.choice(TEXT).encode()
    if k < 0.40:
        return bytes([r.choice([13, 10, 9, 8, 7, 11, 12, 14, 15, 24, 26, 0, 127])])
    if k < 0.43:
        return bytes(r.choice([[0xe2, 0x82], [0xff], [0x80], [0xc3], [0xf0, 0x9f, 0x98], [0xed, 0xa0, 0x80], [0xc2, 0x85]]))
    if k < 0.62:
        n = r.choice([0, 1, 1, 2, 3])
        ps = ";".join(num(r) for _ in range(n))
        pre = r.choice(["", "", "", "?", ">", "<", "="])
        inter = r.choice(["", "", "", "", "$", " ", "?$"])
        if inter == "?$":
            pre, inter = "?", "$"
        return f"\x1b[{pre}{ps}{inter}{r.choice(CSI_FINALS)}".encode()
    if k < 0.72:
        parts = []
        for _ in range(r.randint(1, 4)):
            c = r.random()
            if c < 0.4:
                parts.append(str(r.choice([0, 1, 2, 3, 4, 7, 8, 9, 21, 22, 23, 24, 27, 28, 29, 39, 49, 31, 42, 93, 104, 5])))
            elif c < 0.6:
                parts.append(f"38;5;{r.randint(0, 260)}")
            elif c < 0.75:
                parts.append(f"48;2;{r.randint(0, 255)};{r.randint(0, 255)};{r.randint(0, 255)}")
            elif c < 0.85:
                parts.append(f"38:2::{r.randint(0, 255)}:{r.randint(0, 255)}:{r.randint(0, 255)}")
            elif c < 0.9:
                parts.append(f"4:{r.randint(0, 5)}")
            else:
                parts.append(r.choice(["38", "38;5", "48;2;1", "58;5;3", "38:5:200"]))
        return f"\x1b[{';'.join(parts)}m".encode()
    if k < 0.80:
        ms = ";".join(str(r.choice(MODES)) for _ in range(r.randint(1, 2)))
        return f"\x1b[?{ms}{r.choice('hl')}".encode()
    if k < 0.86:
        return ("\x1b" + r.choice(["7", "8", "D", "E", "H", "M", "c", "=", ">", "(0", "(B", ")0", "#8", "Z", "\\", "%G", "*0", "+B"])).encode()
    if k < 0.94:
        term = r.choice(["\x07", "\x1b\\"])
        c = r.random()
        if c < 0.25:
            body = f"{r.choice(['0', '2'])};{r.choice(['title', 'é t', ' sp ', 'a;b'])}"
        elif c < 0.4:
            body = f"4;{r.randint(0, 20)};{r.choice(['rgb:ff/00/80', 'rgb:f/0/8', '#123', '#112233', '?', 'bad'])}"
        elif c < 0.55:
            body = r.choice(["10;?", "11;?", "12;?", "10;rgb:11/22/33", "104", "104;1", "110", "111"])
        elif c < 0.7:
            body = "52;" + r.choice(["c", "p", "s", "x", ""]) + ";" + r.choice([base64.b64encode(r.choice(["copied", "é", "two\nlines"]).encode()).decode(), "?", "!!"])
        elif c < 0.8:
            body = "8;;http://x/y"
        else:
            body = ";".join(r.choice(["1", "a", ""]) for _ in range(r.randint(0, 20)))
        return f"\x1b]{body}{term}".encode()
    if k < 0.97:
        return r.choice([b"\x1bP1$qm\x1b\\", b"\x1b_Gf=24;AAAA\x1b\\", b"\x1bX junk \x1b\\", b"\x1bPq#0;2\x18", b"\x1b^pm\x07x"])
    return f"\x1b[{r.randint(1, 3)};{r.randint(1, 30)}r".encode()

def case(r):
    cols, rows = r.randint(2, 30), r.randint(1, 12)
    ops = [f"N {cols} {rows} {r.choice([0, 5, 50])}"]
    for _ in range(r.randint(5, 60)):
        data = b"".join(piece(r) for _ in range(r.randint(1, 30)))
        # cut the bytes at random points
        while data:
            cut = r.randint(1, max(1, len(data)))
            ops.append("F " + data[:cut].hex())
            data = data[cut:]
        k = r.random()
        if k < 0.15:
            cols, rows = max(2, cols + r.randint(-8, 8)), max(1, rows + r.randint(-4, 4))
            ops.append(f"R {cols} {rows}")
        elif k < 0.22:
            ops.append(f"S {r.randint(-5, 5)} {r.choice([0, 0, 0, 1])}")
        elif k < 0.32:
            ops.append(f"L {r.choice([0, 1, 1, 2, 3, 4])} {r.randint(-1, cols + 1)} {r.randint(0, rows - 1)}")
        elif k < 0.35:
            ops.append("Y")
        if r.random() < 0.5:
            ops.append("C")
    ops.append("C")
    ops.append("H")
    return "\n".join(ops) + "\n"

def main():
    seed, count, out = int(sys.argv[1]), int(sys.argv[2]), sys.argv[3]
    os.makedirs(out, exist_ok=True)
    for i in range(count):
        r = random.Random(seed * 100003 + i)
        with open(os.path.join(out, f"fuzz_{seed}_{i}.txt"), "w") as f:
            f.write(case(r))

main()

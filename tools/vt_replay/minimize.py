#!/usr/bin/env python3
"""Shrink a script whose patty.vt and alacritty outputs differ: drop
operations (then bytes of the fed ones) while the outputs still differ.

    tools/vt_replay/minimize.py CASE   (after tools/vt_replay/diff.sh built both)
"""
import os, subprocess, sys, tempfile

HERE = os.path.dirname(os.path.abspath(__file__))
ALAC = os.path.join(HERE, "alac/target/release/alac")
PAT = os.path.join(HERE, "target/release/vt_replay")

def differs(ops):
    with tempfile.NamedTemporaryFile("w", suffix=".txt", delete=False) as f:
        f.write("\n".join(ops + ["C", "H"]) + "\n")
        name = f.name
    try:
        a = subprocess.run([ALAC, name], capture_output=True, timeout=30).stdout
        p = subprocess.run([PAT, name], capture_output=True, timeout=30).stdout
    finally:
        os.unlink(name)
    return a != p

def main():
    ops = [l for l in open(sys.argv[1]).read().split("\n") if l and l not in ("C", "H")]
    # chunks of operations, halving their size (ddmin), the first kept
    n = 2
    while len(ops) > 2:
        size = max(1, (len(ops) - 1) // n)
        removed = False
        i = 1
        while i < len(ops):
            trial = ops[:i] + ops[i + size:]
            if differs(trial):
                ops = trial
                removed = True
            else:
                i += size
        if not removed:
            if size == 1:
                break
            n *= 2
    # then the bytes of each feed
    for j in range(len(ops)):
        if not ops[j].startswith("F "):
            continue
        data = bytes.fromhex(ops[j][2:])
        k = 0
        while k < len(data):
            trial = data[:k] + data[k + 1:]
            t = ops[:j] + ["F " + trial.hex()] + ops[j + 1:]
            if differs(t):
                data = trial
                ops = t
            else:
                k += 1
    for o in ops:
        if o.startswith("F "):
            print("F", repr(bytes.fromhex(o[2:])))
        else:
            print(o)

main()

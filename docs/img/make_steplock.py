#!/usr/bin/env python3
"""Draws docs/img/steplock.svg, the catalog picture (16:10, the shape of a catalog card; same look as the MPC Skipback one)."""
import math, os
INK, OR, PAPER, BG, LINE, GREY, LANE = "#1B1B1A", "#FF5A1F", "#F4F1EA", "#E4E1D9", "#CBC6BA", "#8B877C", "#E9E5DB"
MONO = "'Liberation Mono', 'DejaVu Sans Mono', Menlo, monospace"
SANS = "'Helvetica Neue', Helvetica, Arial, 'Liberation Sans', sans-serif"
o = []
def rect(x, y, w, h, r, fill, stroke=None, sw=0):
    o.append(f'<rect x="{x:g}" y="{y:g}" width="{w:g}" height="{h:g}" rx="{r:g}" fill="{fill}"' + (f' stroke="{stroke}" stroke-width="{sw}"' if stroke else "") + "/>")
def circ(x, y, r, fill, stroke=None, sw=0):
    o.append(f'<circle cx="{x:g}" cy="{y:g}" r="{r:g}" fill="{fill}"' + (f' stroke="{stroke}" stroke-width="{sw}"' if stroke else "") + "/>")
def text(x, y, s, size, fill=INK, sp=0, anchor="start", bold=False, font=MONO):
    x += sp / 2 if anchor == "middle" else 0
    o.append(f'<text x="{x:g}" y="{y:g}" text-anchor="{anchor}" font-family="{font}" font-size="{size}" letter-spacing="{sp}"' + (' font-weight="700"' if bold else "") + f' fill="{fill}">{s}</text>')
def path(d, stroke, sw, fill="none"):
    o.append(f'<path d="{d}" fill="{fill}" stroke="{stroke}" stroke-width="{sw}" stroke-linecap="round" stroke-linejoin="round"/>')
def polar(cx, cy, r, deg):          # 0 = up, clockwise
    a = math.radians(deg)
    return cx + r * math.sin(a), cy - r * math.cos(a)
def arc(cx, cy, r, a, b, stroke, sw):
    (x1, y1), (x2, y2) = polar(cx, cy, r, a), polar(cx, cy, r, b)
    path(f"M {x1:.1f} {y1:.1f} A {r} {r} 0 {int(b - a > 180)} 1 {x2:.1f} {y2:.1f}", stroke, sw)

rect(0, 0, 1600, 1000, 0, BG)
rect(40, 40, 1520, 920, 36, PAPER, LINE, 2)
for x in (78, 1522):
    for y in (78, 922): circ(x, y, 7, BG, LINE, 2)
text(112, 206, "step lock", 132, sp=-2, bold=True, font=SANS)
text(116, 262, "MPC + FORCE  /  PARAMETER LOCKS", 26, GREY, 4)
rect(116, 288, 96, 8, 4, OR)
for i, s in enumerate(("HOLD A STEP", "TURN A Q-LINK", "THAT STEP KEEPS THE VALUE")):
    y = 366 + 66 * i
    circ(128, y, 19, "none", INK, 2.5)
    text(128, y + 6, f"0{i + 1}", 17, anchor="middle", bold=True)
    text(166, y + 10, s, 30, sp=1.5)

# hold a step ...
o.append('<g transform="translate(-115 8) scale(1.12)">')
rect(800, 166, 170, 116, 22, OR, INK, 3.5)
rect(807, 173, 156, 102, 16, "none", PAPER, 2)
text(884, 243, "13", 54, PAPER, anchor="middle", bold=True, font=SANS)
text(885, 318, "HOLD", 20, sp=3, anchor="middle")
path("M 1016 224 L 1050 224 M 1033 207 L 1033 241", INK, 4)
# ... and turn a Q-Link
cx, cy = 1270, 236
for k in range(11): 
    a = -135 + 27 * k
    (x1, y1), (x2, y2) = polar(cx, cy, 116, a), polar(cx, cy, 128, a)
    path(f"M {x1:.1f} {y1:.1f} L {x2:.1f} {y2:.1f}", INK if a <= 68 else LINE, 4)
circ(cx, cy, 100, PAPER, INK, 4)
circ(cx, cy, 74, INK)
(x1, y1), (x2, y2) = polar(cx, cy, 30, 68), polar(cx, cy, 62, 68)
path(f"M {x1:.1f} {y1:.1f} L {x2:.1f} {y2:.1f}", OR, 12)
arc(cx, cy, 152, -40, 58, OR, 9)
tx, ty = polar(cx, cy, 152, 70)
(ax, ay), (bx, by) = polar(cx, cy, 134, 57), polar(cx, cy, 170, 57)
o.append(f'<path d="M {tx:.1f} {ty:.1f} L {ax:.1f} {ay:.1f} L {bx:.1f} {by:.1f} Z" fill="{OR}"/>')
text(cx, 398, "TURN", 20, sp=3, anchor="middle")

o.append('</g>')

# the lane: 16 steps, three of them locked
X, W, Y, H = 112, 1376, 660, 210
rect(X, Y, W, H, 14, LANE, LINE, 2)
base, lock = 0.42, {5: 0.68, 8: 0.2, 13: 0.88}
inner, bottom, cell = H - 28, Y + H - 14, (W - 20) / 16
by = bottom - inner * base
for n in range(1, 17):
    x, v = X + 10 + cell * (n - 1), lock.get(n, base)
    h = inner * v
    rect(x + 9, bottom - h, cell - 18, h, 7, OR if n in lock else "#B8B3A6")
    text(x + cell / 2, 910, str(n), 24, OR if n in lock else GREY, anchor="middle", bold=n in lock)
xl = X + 10 + cell * 12
path(f"M {xl + 9:g} {Y - 14} L {xl + 9:g} {Y - 26} L {xl + cell - 9:g} {Y - 26} L {xl + cell - 9:g} {Y - 14}", OR, 5)
rect(xl + cell / 2 - 92, Y - 80, 184, 42, 21, OR)
text(xl + cell / 2, Y - 50, "LOCKED", 26, PAPER, 3, "middle", True)
out = os.path.join(os.path.dirname(os.path.abspath(__file__)), "steplock.svg")
open(out, "w").write('<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 1600 1000" width="1600" height="1000">\n' + "\n".join(o) + "\n</svg>\n")

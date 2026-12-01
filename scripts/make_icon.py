#!/usr/bin/env python3
"""Builds icon.svg / icon.png: the ninja (assets/ninja.png) with a gold reset arrow orbiting him."""
import base64, math, subprocess, sys
from pathlib import Path

root = Path(__file__).resolve().parent.parent
ninja = base64.b64encode((root / "assets/ninja.png").read_bytes()).decode()
background = "--bg" in sys.argv  # rounded-square tile for the app icon

# Tilted ellipse the arrow travels along. Back half (t in pi..2pi) is drawn behind the ninja.
cx, cy, rx, ry, tilt = 512, 610, 390, 128, math.radians(-14)

def point(t):
    x, y = rx * math.cos(t), ry * math.sin(t)
    return (cx + x * math.cos(tilt) - y * math.sin(tilt), cy + x * math.sin(tilt) + y * math.cos(tilt))

def path(t0, t1, steps=80):
    pts = [point(t0 + (t1 - t0) * i / steps) for i in range(steps + 1)]
    return "M " + " L ".join(f"{x:.1f} {y:.1f}" for x, y in pts)

back = path(math.pi - 0.25, 2 * math.pi - 0.42)       # left -> over the top -> near the right
front = path(math.pi + 0.05, 0.30)                              # left -> under the front -> right, then arrowhead
# Arrowhead continues the direction of travel (decreasing t) from the end of the front arc.
end, ahead = point(0.30), point(0.30 - 0.06)
dx, dy = ahead[0] - end[0], ahead[1] - end[1]
length = math.hypot(dx, dy); ux, uy = dx / length, dy / length
nx, ny = -uy, ux
tip = (end[0] + ux * 104, end[1] + uy * 104)
base_l = (end[0] + nx * 66 - ux * 8, end[1] + ny * 66 - uy * 8)
base_r = (end[0] - nx * 66 - ux * 8, end[1] - ny * 66 - uy * 8)
head = f"M {tip[0]:.1f} {tip[1]:.1f} L {base_l[0]:.1f} {base_l[1]:.1f} L {base_r[0]:.1f} {base_r[1]:.1f} Z"

tile = """
  <rect x="64" y="64" width="896" height="896" rx="200" fill="url(#bg)"/>
  <rect x="64" y="64" width="896" height="896" rx="200" fill="none" stroke="#C9D4EA" stroke-width="4"/>""" if background else ""

svg = f"""<svg xmlns="http://www.w3.org/2000/svg" xmlns:xlink="http://www.w3.org/1999/xlink" viewBox="0 0 1024 1024" width="1024" height="1024">
  <defs>
    <linearGradient id="bg" x1="0" y1="0" x2="0" y2="1">
      <stop offset="0" stop-color="#FFFFFF"/><stop offset="1" stop-color="#D9E3F5"/>
    </linearGradient>
    <!-- Both halves share the colour at the left join (x ~ 120), so the seam disappears. -->
    <linearGradient id="gold" gradientUnits="userSpaceOnUse" x1="110" y1="0" x2="940" y2="0">
      <stop offset="0" stop-color="#F7C548"/><stop offset="0.6" stop-color="#F2B22B"/><stop offset="1" stop-color="#E39A12"/>
    </linearGradient>
    <linearGradient id="goldBack" gradientUnits="userSpaceOnUse" x1="110" y1="0" x2="940" y2="0">
      <stop offset="0" stop-color="#F7C548"/><stop offset="0.3" stop-color="#C98A12"/><stop offset="1" stop-color="#9C6508"/>
    </linearGradient>
    <linearGradient id="arrowHead" x1="0" y1="0" x2="1" y2="1">
      <stop offset="0" stop-color="#FFE08A"/><stop offset="1" stop-color="#E39A12"/>
    </linearGradient>
  </defs>{tile}
  <!-- Back half of the arrow, behind the ninja -->
  <path d="{back}" fill="none" stroke="#B8A47E" stroke-width="54" stroke-linecap="round"/>
  <path d="{back}" fill="none" stroke="url(#goldBack)" stroke-width="44" stroke-linecap="round"/>
  <image x="137" y="110" width="750" height="750" xlink:href="data:image/png;base64,{ninja}"/>
  <!-- Front half and arrowhead, in front of the ninja -->
  <path d="{front}" fill="none" stroke="#B8A47E" stroke-width="54" stroke-linecap="butt"/>
  <path d="{front}" fill="none" stroke="url(#gold)" stroke-width="44" stroke-linecap="butt"/>
  <path d="{head}" fill="url(#arrowHead)" stroke="#8A5A06" stroke-width="6" stroke-linejoin="round"/>
</svg>
"""
name = "icon" if background else "assets/logo"
(root / f"{name}.svg").write_text(svg)
subprocess.run(["rsvg-convert", "-w", "1024", "-h", "1024", str(root / f"{name}.svg"), "-o", str(root / f"{name}.png")], check=True)
print(root / f"{name}.png")

"""Photo -> lithophane STL (flat plate with a frame, dark = thick).

Usage: python lithophane.py in.jpg out.stl [--width 150] [--px 0.2]
"""
import argparse

import numpy as np
import trimesh
from PIL import Image, ImageOps


def heightmap(img: Image.Image, width_mm: float, px_mm: float,
              t_min: float, t_max: float, frame_mm: float, frame_t: float) -> np.ndarray:
    img = ImageOps.exif_transpose(img).convert("L")
    img = ImageOps.mirror(img)  # viewed from the flat back side against light
    cols = int(round(width_mm / px_mm))
    rows = int(round(cols * img.height / img.width))
    img = ImageOps.autocontrast(img.resize((cols, rows), Image.LANCZOS), cutoff=0.5)
    lum = np.asarray(img, dtype=np.float64) / 255.0
    h = t_min + (1.0 - lum) * (t_max - t_min)
    f = int(round(frame_mm / px_mm))
    h = np.pad(h, f, constant_values=frame_t)
    return h


def plate_mesh(h: np.ndarray, px: float) -> trimesh.Trimesh:
    rows, cols = h.shape
    ys, xs = np.mgrid[0:rows, 0:cols]
    x = xs.ravel() * px
    y = (rows - 1 - ys).ravel() * px
    top = np.column_stack([x, y, h.ravel()])
    bot = np.column_stack([x, y, np.zeros_like(x)])
    verts = np.vstack([top, bot])
    n = rows * cols
    idx = np.arange(n).reshape(rows, cols)
    a, b = idx[:-1, :-1].ravel(), idx[:-1, 1:].ravel()
    c, d = idx[1:, :-1].ravel(), idx[1:, 1:].ravel()
    top_f = np.concatenate([np.column_stack([a, c, b]), np.column_stack([b, c, d])])
    bot_f = top_f[:, ::-1] + n
    edge = np.concatenate([idx[0, :], idx[1:, -1], idx[-1, -2::-1], idx[-2:0:-1, 0]])
    e0, e1 = edge, np.roll(edge, -1)
    side_f = np.concatenate([np.column_stack([e0, e1, e1 + n]),
                             np.column_stack([e0, e1 + n, e0 + n])])
    m = trimesh.Trimesh(verts, np.vstack([top_f, bot_f, side_f]), process=True)
    trimesh.repair.fix_normals(m)
    return m


def main() -> None:
    p = argparse.ArgumentParser()
    p.add_argument("src")
    p.add_argument("dst")
    p.add_argument("--width", type=float, default=150.0, help="image width in mm")
    p.add_argument("--px", type=float, default=0.2, help="mm per pixel")
    p.add_argument("--tmin", type=float, default=0.8)
    p.add_argument("--tmax", type=float, default=3.2)
    p.add_argument("--frame", type=float, default=5.0, help="frame width mm")
    p.add_argument("--frame-t", type=float, default=6.0, help="frame thickness mm")
    a = p.parse_args()
    h = heightmap(Image.open(a.src), a.width, a.px, a.tmin, a.tmax, a.frame, a.frame_t)
    m = plate_mesh(h, a.px)
    m.export(a.dst)
    ext = m.bounds[1] - m.bounds[0]
    print(f"{a.dst}: {ext[0]:.1f} x {ext[1]:.1f} x {ext[2]:.1f} mm, "
          f"{len(m.faces)} faces, watertight={m.is_watertight}, volume={m.volume/1000:.1f} cm3")


if __name__ == "__main__":
    main()

# /// script
# requires-python = ">=3.11"
# dependencies = ["numpy", "pillow", "trimesh", "lxml", "networkx", "scipy"]
# ///
"""Photo -> lithophane standing on its long edge (3MF) plus a backlit preview.

Uses emo's lithophane.py for the heightmap and mesh, with his settings:
0.2 mm per pixel, 0.8 to 3.2 mm, 5 mm frame at 6 mm, image mirrored.

Usage: uv run --script build.py photo.jpg outdir [--long 160]
Writes outdir/lithophane.3mf and outdir/preview.jpg.
"""
import argparse
import sys
from pathlib import Path

import numpy as np
import trimesh
from PIL import Image, ImageOps

sys.path.insert(0, str(Path(__file__).resolve().parent))
from lithophane import heightmap, plate_mesh

PX, T_MIN, T_MAX, FRAME, FRAME_T = 0.2, 0.8, 3.2, 5.0, 6.0


def main() -> None:
    p = argparse.ArgumentParser()
    p.add_argument("photo")
    p.add_argument("outdir")
    p.add_argument("--long", type=float, default=160.0,
                   help="long side of the photo in mm; the frame adds 10 mm")
    a = p.parse_args()
    out = Path(a.outdir)
    out.mkdir(parents=True, exist_ok=True)

    img = Image.open(a.photo)
    w, h = ImageOps.exif_transpose(img).size
    hm = heightmap(img, a.long * w / max(w, h), PX, T_MIN, T_MAX, FRAME, FRAME_T)
    m = plate_mesh(hm, PX)
    flat = m.extents.copy()

    # Stand it on the long edge: the long side lies on the bed, the short side is the height.
    axis = [0, 1, 0] if flat[1] >= flat[0] else [1, 0, 0]
    m.apply_transform(trimesh.transformations.rotation_matrix(np.pi / 2, axis))
    m.apply_translation(-m.bounds[0])
    m.export(out / "lithophane.3mf")

    # Backlit view from the smooth side: light falls off with thickness, then screen gamma.
    v = (np.exp(-hm[:, ::-1]) / np.exp(-T_MIN)) ** (1 / 2.2)
    prev = Image.fromarray(np.stack([v * 255, v * 232, v * 190], -1).clip(0, 255).astype(np.uint8))
    prev.thumbnail((640, 640))
    prev.save(out / "preview.jpg", quality=85)

    e = m.extents
    print(f"flat {flat[0]:.1f} x {flat[1]:.1f} x {flat[2]:.1f} mm, "
          f"standing {e[0]:.1f} x {e[1]:.1f} x {e[2]:.1f} mm, {len(m.faces)} faces, "
          f"watertight={m.is_watertight}")
    print(out / "lithophane.3mf")
    print(out / "preview.jpg")


if __name__ == "__main__":
    main()

"""Generate Beam's app and in-app icons from one simple directional mark."""

from pathlib import Path
from PIL import Image, ImageDraw


ROOT = Path(__file__).resolve().parents[2]
INDIGO = (55, 56, 167)
BLUE = (69, 91, 239)
CYAN = (38, 201, 220)
NAVY = (19, 25, 55)


def mark(size: int, monochrome=None) -> Image.Image:
    scale = 4
    canvas = Image.new("RGBA", (size * scale, size * scale))
    layer = Image.new("RGBA", canvas.size)
    draw = ImageDraw.Draw(layer)
    # Three rising rays converge on the same destination. The spaces between
    # them keep the mark legible at tray and notification sizes.
    rays = [
        ((118, 314), (254, 178), 56, INDIGO),
        ((201, 342), (359, 184), 66, BLUE),
        ((302, 331), (390, 243), 45, CYAN),
    ]
    for start, end, width, color in rays:
        points = [tuple(round(v * size * scale / 512) for v in point) for point in (start, end)]
        brush = monochrome or color
        stroke = round(width * size * scale / 512)
        draw.line(points, fill=brush, width=stroke, joint="curve")
        for x, y in points:
            draw.ellipse((x - stroke // 2, y - stroke // 2, x + stroke // 2, y + stroke // 2), fill=brush)
    return layer.resize((size, size), Image.Resampling.LANCZOS)


def app_icon(size: int) -> Image.Image:
    canvas = Image.new("RGB", (size, size), NAVY)
    canvas.paste(mark(size), mask=mark(size).getchannel("A"))
    return canvas


def save(image: Image.Image, path: Path):
    path.parent.mkdir(parents=True, exist_ok=True)
    image.save(path)


assets = ROOT / "app/assets/img"
for size in (32, 128, 256, 512):
    save(mark(size), assets / f"logo-{size}.png")
save(mark(512, (255, 255, 255)), assets / "logo-512-white.png")
save(mark(32, (255, 255, 255)), assets / "logo-32-white.png")
save(mark(32, (0, 0, 0)), assets / "logo-32-black.png")
for name in ("logo.ico",):
    app_icon(256).save(assets / name, sizes=[(16, 16), (32, 32), (48, 48), (64, 64), (128, 128), (256, 256)])
    app_icon(256).save(ROOT / "app/assets/packaging" / name, sizes=[(16, 16), (32, 32), (48, 48), (64, 64), (128, 128), (256, 256)])
app_icon(256).save(ROOT / "app/windows/runner/resources/app_icon.ico", sizes=[(16, 16), (32, 32), (48, 48), (64, 64), (128, 128), (256, 256)])

for path in (ROOT / "app/android/app/src/main/res").glob("mipmap-*/*.png"):
    with Image.open(path) as existing:
        size = existing.size[0]
    if "monochrome" in path.name:
        save(mark(size, (255, 255, 255)), path)
    elif "foreground" in path.name or "quicktile" in path.name:
        save(mark(size), path)
    else:
        save(app_icon(size), path)

for path in (ROOT / "app/ios/Runner/Assets.xcassets/AppIcon.appiconset").glob("*.png"):
    with Image.open(path) as existing:
        size = existing.size[0]
    save(app_icon(size), path)

for path in (ROOT / "app/macos/Runner/Assets.xcassets/AppIcon.appiconset").glob("*.png"):
    with Image.open(path) as existing:
        size = existing.size[0]
    save(app_icon(size), path)

save(mark(32, (0, 0, 0)), ROOT / "app/macos/Runner/Assets.xcassets/StatusBarItemIcon.imageset/logo-32-black.png")

for state, accent in (("Success", CYAN), ("Error", (242, 105, 117))):
    path = ROOT / f"app/macos/Runner/Assets.xcassets/AppIconWith{state}Mark.imageset/logo-1024-mac-256.png"
    icon = app_icon(256)
    draw = ImageDraw.Draw(icon)
    draw.ellipse((175, 175, 247, 247), fill=accent, outline=NAVY, width=5)
    if state == "Success":
        draw.line(((194, 211), (205, 222), (228, 198)), fill=NAVY, width=7, joint="curve")
    else:
        draw.line(((197, 197), (225, 225)), fill=NAVY, width=7)
        draw.line(((225, 197), (197, 225)), fill=NAVY, width=7)
    save(icon, path)

for path in (ROOT / "support/build/msix/content/Images").glob("*.png"):
    with Image.open(path) as existing:
        width, height = existing.size
    canvas = Image.new("RGB", (width, height), NAVY)
    symbol_size = round(min(width, height) * 0.85)
    symbol = mark(symbol_size)
    canvas.paste(symbol, ((width - symbol_size) // 2, (height - symbol_size) // 2), symbol)
    save(canvas, path)

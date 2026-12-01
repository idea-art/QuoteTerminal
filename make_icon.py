#!/usr/bin/env python3
"""生成 QuoteTerminal 的 macOS App Icon。

设计语言：macOS squircle + 抽象 QT 字母组合字标。
Q 采用冷色玻璃质感，T 采用暖红渐变并置于前景；两者错位重叠，
通过挤出层、投影和边缘高光制造空间层次。4x 超采样输出 1024 主图、
iconset 和多尺寸预览图。

用法：
    python3 make_icon.py
"""
from pathlib import Path
from PIL import Image, ImageChops, ImageDraw, ImageFilter, ImageFont

ROOT = Path(__file__).resolve().parent
ASSETS = ROOT / "assets"
if not ASSETS.exists():
    ASSETS.mkdir(parents=True, exist_ok=True)

S = 4                      # 超采样倍率
N = 1024 * S               # 4096 画布


def u(v):
    """设计坐标 → 超采样像素。"""
    return int(round(v * S))


def lerp(a, b, t):
    return tuple(int(round(a[i] + (b[i] - a[i]) * t)) for i in range(3))


def smoothstep(t):
    t = max(0.0, min(1.0, t))
    return t * t * (3 - 2 * t)


def diagonal_gradient(size, top_left, bottom_right):
    """左上→右下的对角渐变；先在低分辨率生成再放大，避免逐像素扫 4096²。"""
    w, h = 512, 512
    img = Image.new("RGB", (w, h))
    px = img.load()
    for y in range(h):
        ny = y / (h - 1)
        for x in range(w):
            nx = x / (w - 1)
            t = smoothstep(nx * 0.42 + ny * 0.58)
            px[x, y] = lerp(top_left, bottom_right, t)
    return img.resize(size, Image.Resampling.BICUBIC)


def rounded_mask(size, radius, inset=0):
    m = Image.new("L", size, 0)
    d = ImageDraw.Draw(m)
    box = [inset, inset, size[0] - 1 - inset, size[1] - 1 - inset]
    d.rounded_rectangle(box, radius=radius, fill=255)
    return m


def ellipse_glow(size, center, radius, strength=255):
    m = Image.new("L", size, 0)
    d = ImageDraw.Draw(m)
    cx, cy = u(center[0]), u(center[1])
    r = u(radius)
    d.ellipse([cx - r, cy - r, cx + r, cy + r], fill=strength)
    return m.filter(ImageFilter.GaussianBlur(r * 0.62))


def tint_layer(size, color, mask):
    layer = Image.new("RGBA", size, (*color, 0))
    layer.putalpha(mask)
    return layer


def gradient_layer(size, c1, c2, mask):
    g = diagonal_gradient(size, c1, c2).convert("RGBA")
    g.putalpha(mask)
    return g


def offset_mask(mask, dx, dy):
    out = Image.new("L", mask.size, 0)
    out.paste(mask, (dx, dy))
    return out


def edge_mask(mask, dx, dy, blur=0):
    """取 mask 相对其位移版本的差值，得到某一侧的边缘。"""
    shifted = offset_mask(mask, dx, dy)
    edge = ImageChops.subtract(mask, shifted)
    if blur:
        edge = edge.filter(ImageFilter.GaussianBlur(blur))
    return edge


def dilate(mask, radius):
    k = radius if radius % 2 == 1 else radius + 1
    return mask.filter(ImageFilter.MaxFilter(k))


def make_q_mask():
    """几何 Q：粗环 + 右下尾巴，轮廓简洁，缩小后仍可辨认。"""
    m = Image.new("L", (N, N), 0)
    d = ImageDraw.Draw(m)
    # 外环 / 内孔
    d.ellipse([u(178), u(300), u(664), u(786)], fill=255)
    d.ellipse([u(286), u(408), u(556), u(678)], fill=0)
    # Q 尾：从左下向右下甩出，加圆头
    tail = [(u(505), u(620)), (u(704), u(812))]
    d.line(tail, fill=255, width=u(92), joint="curve")
    for x, y in tail:
        r = u(46)
        d.ellipse([x - r, y - r, x + r, y + r], fill=255)
    return m


def make_t_mask():
    """几何 T：错位压在 Q 上，横臂略向右伸，形成前进感。"""
    m = Image.new("L", (N, N), 0)
    d = ImageDraw.Draw(m)
    d.rounded_rectangle([u(334), u(268), u(858), u(386)], radius=u(30), fill=255)
    d.rounded_rectangle([u(556), u(340), u(682), u(770)], radius=u(28), fill=255)
    return m


def build_icon():
    # ---------- 背景：深色冷底 + 双向柔光 ----------
    bg = diagonal_gradient((N, N), (22, 30, 45), (9, 12, 20)).convert("RGBA")
    cool = ellipse_glow((N, N), (210, 150), 560, 105)
    warm = ellipse_glow((N, N), (860, 840), 500, 78)
    bg = Image.alpha_composite(bg, tint_layer((N, N), (78, 124, 178), cool))
    bg = Image.alpha_composite(bg, tint_layer((N, N), (158, 62, 76), warm))

    # 极淡的斜向纹理，增加材质但不抢字标
    tex = Image.new("RGBA", (N, N), (0, 0, 0, 0))
    td = ImageDraw.Draw(tex)
    for x in range(-N, N * 2, u(128)):
        td.line([(x, 0), (x - N, N)], fill=(190, 210, 240, 7), width=u(2))
    bg = Image.alpha_composite(bg, tex)

    art = bg

    # ---------- 字标落地阴影 ----------
    floor = Image.new("L", (N, N), 0)
    fd = ImageDraw.Draw(floor)
    fd.ellipse([u(205), u(760), u(850), u(918)], fill=120)
    floor = floor.filter(ImageFilter.GaussianBlur(u(52)))
    art = Image.alpha_composite(art, tint_layer((N, N), (0, 0, 0), floor))

    q = make_q_mask()
    t = make_t_mask()

    # ---------- Q：冷色玻璃环 ----------
    q_shadow = offset_mask(q, u(10), u(30)).filter(ImageFilter.GaussianBlur(u(24)))
    q_shadow = q_shadow.point(lambda v: int(v * 0.72))
    art = Image.alpha_composite(art, tint_layer((N, N), (0, 0, 0), q_shadow))

    q_extrude = offset_mask(q, 0, u(22))
    art = Image.alpha_composite(art, tint_layer((N, N), (10, 74, 92), q_extrude))

    art = Image.alpha_composite(
        art, gradient_layer((N, N), (126, 231, 218), (48, 118, 214), q)
    )
    q_hi = edge_mask(q, u(7), u(7), u(3)).point(lambda v: int(v * 0.42))
    art = Image.alpha_composite(art, tint_layer((N, N), (226, 255, 252), q_hi))
    q_lo = edge_mask(offset_mask(q, u(7), u(7)), u(-7), u(-7), u(4))
    q_lo = q_lo.point(lambda v: int(v * 0.30))
    art = Image.alpha_composite(art, tint_layer((N, N), (9, 24, 47), q_lo))

    # ---------- T：暖红前景，带轮廓与厚度 ----------
    t_shadow = offset_mask(t, u(12), u(28)).filter(ImageFilter.GaussianBlur(u(27)))
    t_shadow = t_shadow.point(lambda v: int(v * 0.78))
    art = Image.alpha_composite(art, tint_layer((N, N), (0, 0, 0), t_shadow))

    t_outline = ImageChops.subtract(dilate(t, u(5)), t)
    art = Image.alpha_composite(art, tint_layer((N, N), (8, 12, 22), t_outline))

    t_extrude = offset_mask(t, 0, u(18))
    art = Image.alpha_composite(art, tint_layer((N, N), (126, 30, 46), t_extrude))

    art = Image.alpha_composite(
        art, gradient_layer((N, N), (255, 146, 112), (235, 56, 78), t)
    )
    t_hi = edge_mask(t, u(8), u(8), u(4)).point(lambda v: int(v * 0.55))
    art = Image.alpha_composite(art, tint_layer((N, N), (255, 232, 218), t_hi))
    t_lo = edge_mask(offset_mask(t, u(8), u(8)), u(-8), u(-8), u(5))
    t_lo = t_lo.point(lambda v: int(v * 0.34))
    art = Image.alpha_composite(art, tint_layer((N, N), (86, 12, 25), t_lo))

    # 顶部细窄反光，强化玻璃感
    shine = Image.new("L", (N, N), 0)
    sd = ImageDraw.Draw(shine)
    sd.rounded_rectangle([u(356), u(288), u(836), u(316)], radius=u(14), fill=95)
    sd.rounded_rectangle([u(574), u(358), u(606), u(730)], radius=u(16), fill=70)
    shine = shine.filter(ImageFilter.GaussianBlur(u(5)))
    art = Image.alpha_composite(art, tint_layer((N, N), (255, 238, 228), shine))

    # ---------- squircle 裁切 ----------
    mask = rounded_mask((N, N), u(226))
    icon = Image.new("RGBA", (N, N), (0, 0, 0, 0))
    icon.paste(art, (0, 0), mask)
    icon = icon.resize((1024, 1024), Image.Resampling.LANCZOS)
    icon_path = ASSETS / "AppIcon.png"
    icon.save(icon_path)
    print(f"主图: {icon_path}")

    # ---------- iconset ----------
    iconset = ASSETS / "AppIcon.iconset"
    if not iconset.exists():
        iconset.mkdir(parents=True, exist_ok=True)
    sizes = [
        (16, "icon_16x16.png"), (32, "icon_16x16@2x.png"),
        (32, "icon_32x32.png"), (64, "icon_32x32@2x.png"),
        (128, "icon_128x128.png"), (256, "icon_128x128@2x.png"),
        (256, "icon_256x256.png"), (512, "icon_256x256@2x.png"),
        (512, "icon_512x512.png"), (1024, "icon_512x512@2x.png"),
    ]
    for sz, name in sizes:
        icon.resize((sz, sz), Image.Resampling.LANCZOS).save(iconset / name)
    print(f"iconset: {iconset} ({len(sizes)} 张)")

    # ---------- 多尺寸预览 ----------
    make_preview(icon)


def make_preview(icon):
    sheet = Image.new("RGBA", (1200, 470), (11, 14, 22, 255))
    d = ImageDraw.Draw(sheet)
    try:
        font = ImageFont.truetype("/System/Library/Fonts/SFNS.ttf", 19)
    except Exception:
        font = ImageFont.load_default()

    entries = [
        (512, 44, 74, "512 px"),
        (256, 620, 74, "256 px"),
        (128, 920, 74, "128 px"),
        (64, 1090, 74, "64 px"),
        (32, 1126, 154, "32 px"),
        (16, 1126, 202, "16 px"),
    ]
    for sz, x, y, label in entries:
        thumb = icon.resize((sz, sz), Image.Resampling.LANCZOS)
        sheet.alpha_composite(thumb, (x, y))
        d.text((x, y + sz + 12), label, font=font, fill=(190, 198, 214, 255))

    d.text((44, 24), "QuoteTerminal · QT monogram icon", font=font,
           fill=(235, 239, 246, 255))
    preview_path = ASSETS / "AppIcon_preview.png"
    sheet.convert("RGB").save(preview_path)
    print(f"预览: {preview_path}")


if __name__ == "__main__":
    build_icon()

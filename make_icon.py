#!/usr/bin/env python3
# 生成 LockTime 设置面板图标：冰蓝渐变圆角方块 + 白色时钟 + 右下锁屏徽章
# 输出 icon@2x(60) / icon@3x(90) / icon@4x(180)，另存 512 预览。
import math, os
import numpy as np
from PIL import Image, ImageDraw, ImageFilter

OUT = os.path.join(os.path.dirname(os.path.abspath(__file__)),
                   "LockTimePrefs", "Resources")
S = 1024
SS = 2  # 超采样抗锯齿
W = S * SS

C_TOP = np.array([0x36, 0xB7, 0xF3], dtype=np.float32)
C_BOT = np.array([0x0A, 0x5B, 0xA5], dtype=np.float32)
WHITE = (255, 255, 255, 255)

# ---------- 背景对角渐变 ----------
yy, xx = np.mgrid[0:W, 0:W].astype(np.float32)
t = np.clip(xx / W * 0.72 + yy / W * 0.28, 0, 1)[..., None]
grad = C_TOP * (1 - t) + C_BOT * t
img = Image.fromarray(np.repeat(grad, 1, axis=2).astype(np.uint8), "RGB").convert("RGBA")

# 顶部柔和高光
glow = Image.new("L", (W, W), 0)
ImageDraw.Draw(glow).ellipse([-W*0.25, -W*0.45, W*1.15, W*0.55], fill=72)
glow = glow.filter(ImageFilter.GaussianBlur(W*0.18))
hl = Image.new("RGBA", (W, W), (255, 255, 255, 0))
hl.putalpha(glow.point(lambda p: int(p*0.5)))
img = Image.alpha_composite(img, hl)

# 底部压暗
shade = Image.new("L", (W, W), 0)
ImageDraw.Draw(shade).ellipse([-W*0.3, W*0.55, W*1.3, W*1.35], fill=58)
shade = shade.filter(ImageFilter.GaussianBlur(W*0.22))
sh = Image.new("RGBA", (W, W), (4, 30, 60, 0))
sh.putalpha(shade.point(lambda p: int(p*0.45)))
img = Image.alpha_composite(img, sh)

def new_layer():
    return Image.new("RGBA", (W, W), (0, 0, 0, 0))

# ---------- 时钟投影（独立图层，先合成） ----------
cx, cy = W*0.50, W*0.452
R = W*0.282
ring_w = int(W*0.050)
csh = new_layer()
ImageDraw.Draw(csh).ellipse(
    [cx-R+W*0.010, cy-R+W*0.026, cx+R+W*0.010, cy+R+W*0.026],
    fill=(3, 28, 58, 95))
csh = csh.filter(ImageFilter.GaussianBlur(W*0.026))
img = Image.alpha_composite(img, csh)

# ---------- 时钟主体（独立图层，Draw 只绑定一次） ----------
clock = new_layer()
cd = ImageDraw.Draw(clock)
# 半透明白表盘
cd.ellipse([cx-R, cy-R, cx+R, cy+R], fill=(255, 255, 255, 30))
# 白色圆环
cd.ellipse([cx-R, cy-R, cx+R, cy+R], outline=WHITE, width=ring_w)
# 刻度：12 个，主刻度（12/3/6/9）更粗更长
for i in range(12):
    ang = math.radians(i*30 - 90)
    major = (i % 3 == 0)
    r1 = R - ring_w*0.95
    r2 = R - ring_w*(1.85 if major else 1.55)
    x1, y1 = cx + math.cos(ang)*r1, cy + math.sin(ang)*r1
    x2, y2 = cx + math.cos(ang)*r2, cy + math.sin(ang)*r2
    w = int(W*(0.011 if major else 0.006))
    cd.line([x1, y1, x2, y2], fill=(255, 255, 255, 235), width=w)

def hand(angle_deg, length, width):
    a = math.radians(angle_deg - 90)
    x, y = cx + math.cos(a)*length, cy + math.sin(a)*length
    cd.line([cx, cy, x, y], fill=WHITE, width=width)
    cd.ellipse([x-width/2, y-width/2, x+width/2, y+width/2], fill=WHITE)

hand(305, R*0.52, int(W*0.040))   # 时针 10 点
hand(60,  R*0.74, int(W*0.030))   # 分针 2 点
# 中心轴
cd.ellipse([cx-W*0.030, cy-W*0.030, cx+W*0.030, cy+W*0.030], fill=WHITE)
cd.ellipse([cx-W*0.013, cy-W*0.013, cx+W*0.013, cy+W*0.013], fill=(0x16, 0x9C, 0xE0, 255))
img = Image.alpha_composite(img, clock)

# ---------- 锁屏徽章投影 ----------
bx, by = W*0.715, W*0.715
br = W*0.138
bsh = new_layer()
ImageDraw.Draw(bsh).ellipse(
    [bx-br+W*0.008, by-br+W*0.018, bx+br+W*0.008, by+br+W*0.018],
    fill=(3, 28, 58, 110))
bsh = bsh.filter(ImageFilter.GaussianBlur(W*0.018))
img = Image.alpha_composite(img, bsh)

# ---------- 锁屏徽章主体 ----------
badge = new_layer()
bd = ImageDraw.Draw(badge)
bd.ellipse([bx-br, by-br, bx+br, by+br], fill=WHITE,
           outline=(0x16, 0x9C, 0xE0, 255), width=int(W*0.011))
lock_col = (0x0E, 0x8F, 0xD1, 255)
lw = int(W*0.021)
# 锁梁（圆弧，两端向下插入锁体顶部，避免被锁体盖住）
sw = br*0.42
sh_top = by - br*0.66
sh_bot = by + br*0.02
bd.arc([bx-sw, sh_top, bx+sw, sh_bot], start=180, end=360,
       fill=lock_col, width=lw)
# 锁体
bw, bh = br*0.92, br*0.70
body_top = by - br*0.06
bd.rounded_rectangle([bx-bw/2, body_top, bx+bw/2, body_top+bh],
                     radius=int(W*0.016), fill=lock_col)
# 钥匙孔
kr = W*0.015
ky = body_top + bh*0.42
bd.ellipse([bx-kr, ky-kr, bx+kr, ky+kr], fill=WHITE)
bd.rectangle([bx-W*0.006, ky, bx+W*0.006, ky+W*0.042], fill=WHITE)
img = Image.alpha_composite(img, badge)

# ---------- 圆角 mask（四角透明） ----------
radius = int(W * 0.224)
mask = Image.new("L", (W, W), 0)
ImageDraw.Draw(mask).rounded_rectangle([0, 0, W-1, W-1], radius=radius, fill=255)
final = Image.new("RGBA", (W, W), (0, 0, 0, 0))
final.paste(img, (0, 0), mask)

def save(size, name):
    final.resize((size, size), Image.LANCZOS).save(os.path.join(OUT, name))
    print("saved", name, (size, size))

save(60, "icon@2x.png")
save(90, "icon@3x.png")
save(180, "icon@4x.png")
final.resize((512, 512), Image.LANCZOS).save("/tmp/locktime_icon_preview.png")
print("preview /tmp/locktime_icon_preview.png")

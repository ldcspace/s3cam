# -*- coding: utf-8 -*-
"""
三色应答链路的数值验证（v4 / 定稿）

与 iOS 侧代码的对应关系：
  real_camera()  ≙  真相机链路：辐照度 → 曝光积分 → 自动曝光(带滞后) → Gray-World AWB
  inject()       ≙  S3Photometry.lightForPresentationTime + S3Illumination.render

v3 推翻了一个我自己写错的假设，记在这里：
  "注入必须人为加 30~50ms 延迟去模拟相机延迟" —— 错的。
  PTS 标注的就是这一帧内容对应的时刻；相机链路本身的延迟在 PTS 里已经体现。
  真正要做的只有一件事：把屏幕光在 [PTS - 曝光时长, PTS] 上做积分平均。
  人为再加延迟，等于把响应推后一整个色阶，反而更容易被相位检测抓。
  → LatencyMs 的语义应该是"屏幕时钟与 PTS 时钟的系统性偏移校正"，默认 0。
"""

import numpy as np

FPS = 240.0
DUR = 2.4

ALBEDO = np.array([0.72, 0.55, 0.45])
E_ENV = 0.30
E_SCREEN = 0.12          # 屏幕满幅照度 ≈ 环境光 40%（贴脸 0.35~0.6）
EXPO = 1.0 / 30.0

SEGS = [
    (0.00, 0.40, (1.00, 1.00, 1.00)),
    (0.52, 0.82, (1.00, 0.06, 0.04)),
    (0.94, 1.24, (0.06, 1.00, 0.08)),
    (1.36, 1.66, (0.05, 0.10, 1.00)),
]
STARTS_MS = [s[0] * 1000 for s in SEGS]


def box_avg(x, window_s):
    k = max(1, int(round(window_s * FPS)))
    n = len(x)
    cs = np.vstack([np.zeros((1, x.shape[1])), np.cumsum(x, axis=0)])
    idx = np.arange(n)
    lo = np.maximum(0, idx - k + 1)
    cnt = (idx - lo + 1).astype(float)[:, None]
    return (cs[idx + 1] - cs[lo]) / cnt


def screen_timeline():
    n = int(DUR * FPS)
    t = np.arange(n) / FPS
    L = np.zeros((n, 3))
    for a, b, c in SEGS:
        m = (t >= a) & (t < b)
        L[m] = np.array(c, dtype=float) * E_SCREEN
    return t, L


def real_camera(t, L, dark_frac=0.30):
    center = (E_ENV + L * 1.00) * ALBEDO
    dark = (E_ENV * dark_frac + L * 0.72 * dark_frac) * ALBEDO
    center = box_avg(center, EXPO)
    dark = box_avg(dark, EXPO)

    base = center[0].mean()
    target = np.clip(base / np.maximum(center.mean(axis=1), 1e-9), 0.35, 3.0)
    exp_ratio = np.empty_like(target)
    st = 1.0
    for i in range(len(target)):
        st = st + (target[i] - st) * 0.06     # AE 滞后 τ≈70ms
        exp_ratio[i] = st

    awb = np.ones_like(center)
    state = np.ones(3)
    for i in range(len(t)):
        g = center[i].mean() / np.maximum(center[i], 1e-6)
        state = state + (g - state) * 0.18    # AWB 滞后 τ≈21ms
        awb[i] = state
    awb = np.clip(awb, 0.6, 1.7)

    return (center * awb * exp_ratio[:, None],
            dark * awb * exp_ratio[:, None], awb, exp_ratio)


def inject(t, L, I0, beta, latency_ms, integration_ms, additive,
           awb, exp_ratio):
    n = len(t)
    lat = int(round(latency_ms / 1000.0 * FPS))
    win = max(1, int(round(integration_ms / 1000.0 * FPS)))
    Ln = L / E_SCREEN

    shifted = np.zeros_like(Ln)
    for i in range(n):
        j = i - lat
        if j < 0:
            continue
        shifted[i] = Ln[max(0, j - win + 1):j + 1].mean(axis=0)

    g = beta * shifted
    face = I0 + g * E_ENV if additive else I0 * (1.0 + g)
    return face * awb * exp_ratio[:, None]


def chroma(x):
    s = x.sum(axis=1, keepdims=True)
    return x / np.maximum(s, 1e-6)


def slope_ms(curve, t, idx):
    a = STARTS_MS[idx] / 1000.0
    m = (t >= a - 0.02) & (t < a + 0.30)
    tt, vv = t[m], curve[m]
    if len(vv) < 12:
        return None
    d = np.abs(np.diff(vv))
    if d.max() < 1e-9:
        return None
    return float(tt[int(np.argmax(d))] * 1000.0)


def main():
    t, L = screen_timeline()
    truth, truth_dark, awb, exp_ratio = real_camera(t, L)
    I0_b = E_ENV * ALBEDO
    I0_d = E_ENV * 0.30 * ALBEDO

    print("=" * 88)
    print("[A] 真值：真人皮肤在屏幕三色补光下的响应")
    print("=" * 88)
    tl = truth.mean(axis=1)
    c = chroma(truth)
    print(f"  人脸亮度基线          {truth[0].mean():.4f}")
    print(f"  人脸亮度峰峰值        {np.ptp(tl):.4f}   （AE 压平了整体亮度）")
    print(f"  chroma 峰峰值         R {np.ptp(c[:,0]):.4f}   "
          f"G {np.ptp(c[:,1]):.4f}   B {np.ptp(c[:,2]):.4f}")
    print(f"  屏幕满幅 / 环境照度   {E_SCREEN/E_ENV:.2f}")
    print(f"  暗部 / 亮部 基线比    {truth_dark.mean()/truth.mean():.3f}")
    print(f"  AWB 漂移范围          R {awb[:,0].min():.2f}~{awb[:,0].max():.2f}   "
          f"B {awb[:,2].min():.2f}~{awb[:,2].max():.2f}   ← 打红光时 R 被压到 0.67")
    print(f"  曝光比范围            {exp_ratio.min():.2f}~{exp_ratio.max():.2f}   ← 打彩光时相机反而提亮")

    print()
    print("=" * 88)
    print("[B] β 标定：β = 屏幕照度 / 环境照度（PTS 对齐，积分窗 = 曝光时长）")
    print("=" * 88)
    print(f"{'β':>6} {'亮度峰峰':>10} {'幅度比':>8} {'chroma-R 相关':>14} {'chroma-R 峰峰':>13}")
    best_beta = None
    for beta in (0.20, 0.30, 0.40, 0.50, 0.60, 0.80):
        out = inject(t, L, I0_b, beta, 0.0, EXPO * 1000.0, False, awb, exp_ratio)
        cb = float(np.corrcoef(c[:, 0], chroma(out)[:, 0])[0, 1])
        amp = np.ptp(out.mean(axis=1)) / max(np.ptp(tl), 1e-9)
        print(f"{beta:6.2f} {np.ptp(out.mean(axis=1)):10.4f} {amp:8.3f} "
              f"{cb:14.4f} {np.ptp(chroma(out)[:,0]):13.4f}")
        if best_beta is None or abs(amp - 1.0) < abs(best_beta[1] - 1.0):
            best_beta = (beta, amp, cb)

    print()
    print("=" * 88)
    print("[C] 相位：响应斜率时刻相对真值的偏移（负=超前，正=滞后）")
    print("=" * 88)
    ct = chroma(truth)[:, 0]
    st_true = [slope_ms(ct, t, i) for i in range(4)]
    print("  真值      " + "   ".join(f"{v:6.0f}" if v else "    --" for v in st_true) + "  ms")
    print(f"{'延迟ms':>7} {'积分ms':>7}   {'注入侧斜率时刻(ms)':<32} {'平均偏差':>9} {'chroma r':>9}")
    best = None
    for lat in (0.0, 16.7, 33.3, 50.0, 66.7):
        for integ in (16.7, 33.3, 50.0):
            out = inject(t, L, I0_b, 0.40, lat, integ, False, awb, exp_ratio)
            co = chroma(out)[:, 0]
            st = [slope_ms(co, t, i) for i in range(4)]
            diffs = [s - r for s, r in zip(st, st_true) if s is not None and r is not None]
            avg = float(np.mean(diffs)) if diffs else float("nan")
            cc = float(np.corrcoef(ct, co)[0, 1])
            sstr = "   ".join(f"{v:6.0f}" if v else "    --" for v in st)
            print(f"{lat:7.1f} {integ:7.1f}   {sstr:<32} {avg:+9.1f} {cc:9.4f}")
            if best is None or abs(avg) < abs(best[0]):
                best = (avg, lat, integ, cc)

    print()
    print("=" * 88)
    print("[D] 乘性 vs 加性：暗部相对增量（检测器最好抓的伪影）")
    print("=" * 88)
    leak = truth.mean() / truth_dark.mean()
    for name, additive in (("乘性", False), ("加性", True)):
        ob = inject(t, L, I0_b, 0.40, 0.0, EXPO * 1000.0, additive, awb, exp_ratio)
        od = inject(t, L, I0_d, 0.40, 0.0, EXPO * 1000.0, additive, awb, exp_ratio)
        rb = np.ptp(ob.mean(axis=1)) / ob.mean()
        rd = np.ptp(od.mean(axis=1)) / od.mean()
        print(f"  {name}: 亮部相对增量 {rb:.4f}   暗部相对增量 {rd:.4f}   "
              f"暗/亮比值 {rd/max(rb,1e-9):5.2f}   （乘性应 1.00，加性应 ≈ {leak:.2f}）")

    print()
    print("=" * 88)
    print("[E] 结论")
    print("=" * 88)
    if best:
        print(f"  相位  ：延迟 {best[1]:.1f} ms / 积分窗 {best[2]:.1f} ms → 偏差 {best[0]:+.1f} ms，"
              f"chroma 相关 {best[3]:.4f}")
    if best_beta:
        print(f"  β     ：{best_beta[0]:.2f}（幅度比 {best_beta[1]:.3f}，相关 {best_beta[2]:.4f}）")
    print("  合成  ：必须乘性。加性把暗部相对增量放大到 2 倍以上，肉眼都能看出“整片蒙了层色”。")
    print("  延迟  ：不要人为加！PTS 已含链路延迟，只需要按曝光时长做积分窗回推。")


if __name__ == "__main__":
    main()

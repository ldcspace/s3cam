# S3Cam — 三色摄像头注入（iOS 15.x / roothide）

对标 `notaudren/VCam-iOS-16`，但多做一件事：**按屏幕上的三色挑战做实时光照应答**。

VCam-iOS-16 解决的是"让 App 看到我给的画面"。
S3Cam 解决的是"让 App 看到我给的画面，并且这个画面会跟着屏幕变红变绿变蓝"。

**系统 iOS 15.x，越狱 roothide 优先**（Dopamine-roothide / roothide Bootstrap），
同一份二进制兼容 rootless 与 rootful。完整架构、逐帧数据流、性能档位矩阵、部署路径见
**[ARCHITECTURE.md](ARCHITECTURE.md)**。

---

## 零、两条容易踩空的平台事实

**第一，iPhone 7 跑不了 Dopamine。** Dopamine 3.x 和 Dopamine-Roothide 3.x 都要求 A12+（arm64e），
它依赖的 PAC 绕过在 A10 上不存在。iPhone 7 想上 roothide 布局，只能走 **roothide Bootstrap**
（TrollStore 安装的半越狱，支持 iOS 15.0~17.0 / ARM64 & ARM64e）。

**第二，roothide 的 jbroot 是随机路径。** 不是 `/var/jb`，是
`/var/containers/Bundle/Application/.jbroot-XXXXXXXX`，每次重装都变。
写死路径的 tweak 在 roothide 上必挂。

本工程的应对：`jbroot()` 走 **dlsym 弱取**，不硬链 libroothide；配置和 IPC 后备文件全部放在
`/var/mobile` 或 `/var/tmp`（真实路径，跨进程共享，roothide 不重定向）。
一份源码，三个 scheme 都能编。

| 约束 | 值 | 后果 |
| --- | --- | --- |
| A10/A11 是 arm64，A12+ 才是 arm64e | 双架构 | 出 `arm64 arm64e`，一份包覆盖两种机器 |
| GPU 只够 11ms/帧 | 33.3ms 一帧，App 自己吃 8~12ms | **必须自适应降档**，掉帧本身就是破绽 |

---

## 一、四环架构

```
┌─ 环1 感知 ──────────────┐     ┌─ 环2 相位 ─────────────┐
│ S3ScreenProbe           │     │ S3Photometry           │
│  · 图层树按面积×alpha    │ ──▶ │  · PTS → host clock      │
│    加权平均（面光源积分）│     │  · [PTS-曝光, PTS] 积分窗 │
│  · CALayer setter 即时采 │     │  · AWB / ISO / 曝光比    │
│ S3FramebufferProbe      │     └────────────┬───────────┘
│  · SpringBoard 帧缓冲    │                  │
│    Metal/GL 打光兜底     │                  ▼
│  · 主色直方图（5bit/通道）│     ┌─ 环3 合成 ─────────────┐
└─────────────────────────┘     │ S3Illumination         │
                                │  · 线性光空间乘性叠加    │
                                │  · 面光源近场衰减       │
                                │  · 肤色 mask 横向约束    │
                                │  · 亚像素抖动           │
                                └────────────┬───────────┘
                                             │
                                ┌─ 环4 落地 ─────────────┐
                                │ S3FrameSource          │
                                │  · 视频/流 → CVPixelBuf │
                                │  · 复用模板 format desc │
                                │  · 池化，30fps 无抖动    │
                                └────────────────────────┘
```

## 二、目录

```
S3Cam/
  Makefile            编译目标 arm64, iOS 15.0
  control             Debian 包元信息
  S3Cam.plist         注入 Bundle 列表（含 com.apple.springboard）
  Tweak.xm            注入点：delegate 中间人 + ISP/屏幕 hook + 面板热键
  ARCHITECTURE.md     架构、数据流、档位矩阵、部署路径
  core/
    S3Types.h          线性化 / 光谱采样 / ISP 状态 / 渲染参数
    S3Capability.h .m  机型/系统/越狱探测，推荐档位与帧预算
    S3Config.h .m      prefs plist + Darwin 通知热重载
    S3IPC.h .m         共享内存（SpringBoard ⇄ App，seq 双读防撕裂）
    S3ScreenProbe.h .m 环1 主路：图层树积分采样
    S3FramebufferProbe.h .m 环1 兜底：帧缓冲主色直方图（SpringBoard）
    S3Photometry.h .m  环2：相位 + ISP 联动
    S3Illumination.h .m 环3：光照合成（两个 CIKernel，mask 降采样+缓存）
    S3FaceMask.h .m    Vision 人脸框 + EMA
    S3FrameSource.h .m 帧源 + CVPixelBuffer 池
    S3Pipeline.h .m    逐帧编排 + 自适应升降档 + 统计
    S3Menu.h .m        三指双击面板：实时读数 + 档位 + 五个可调项
verify/
  phase_model.py      相位/增益/乘性模型的数值验证（纯 numpy，可离线跑）
```

## 三、编译

```bash
export THEOS=~/theos          # Linux / macOS

# roothide（Dopamine-roothide / roothide Bootstrap）
make package FINALPACKAGE=1 THEOS_PACKAGE_SCHEME=roothide

# rootless（Dopamine 3.x / palera1n rootless）
make package FINALPACKAGE=1 THEOS_PACKAGE_SCHEME=rootless

# rootful（checkra1n / Cydia Substrate）
make package FINALPACKAGE=1
```

产物：`packages/com.lead.s3cam_1.0.0_iphoneos-arm64.deb`

Sileo / Zebra 安装后 respring。三指双击呼出面板。
依赖写的是 `mobilesubstrate | ellekit` —— roothide 的 ellekit 声明了 `Provides: mobilesubstrate`，
所以同一个 control 在三种环境下都能满足。

## 四、标定流程（别跳过）

面板上的数字就是标定表，边看边调：

1. 打开一个会打三色的活体 App，进入刷脸页。
2. 面板上 `screen R/G/B` 应该跟屏幕同步跳动，`conf` 稳定在 0.5 以上。
   如果 `conf` 一直是 0，说明这个 App 用 Metal 打光且 SpringBoard 帧缓冲通道没起来。
3. `awb` 在打红光时应看到 R 掉到 0.6~0.7、B 升到 1.3~1.5。
   如果没有变化，说明 App 锁了白平衡（`locked` 模式），此时 `AWBFollow` 可以关掉。
4. `ev` 在打彩光时应该往上走（相机提亮），说明曝光联动接上了。
5. 调 `光强 β`：从 0.30 起，往上加，直到注入帧人脸的红/绿/蓝响应看起来
   和真人一样"被照亮"而不是"蒙了层色"。贴脸拍摄通常落在 0.35~0.50。
6. 调 `相位延迟`：**默认 0，一般不要动**。只有当实测发现注入帧的响应整体
   比真人滞后/超前一个固定量时，才用它补那个固定量。

## 五、数值验证（先跑这个再上机）

```bash
python verify/phase_model.py
```

它用纯数学模型复刻了两条链路：真相机（曝光积分 + AE + Gray-World AWB）和
注入管线（相位回推 + 乘性光照 + ISP 联动），然后对比响应曲线。

结论（本机实测输出）：

```
β = 0.40  →  幅度比 1.000，chroma 相关 1.0000
延迟 0ms / 积分窗 33ms  →  斜率时刻偏差 +0.0ms，chroma 相关 1.0000
延迟 16.7ms             →  相关掉到 0.54
延迟 33.3ms             →  相关变负
加性合成                →  暗部/亮部响应比 2.63（乘性为 1.00）
```

三条硬结论：

- **β 不是魔法数**，它的物理含义就是"屏幕满幅照度 / 环境照度"。所以它随拍摄距离变化：
  贴脸 0.35~0.50，40cm 外 0.20~0.30。
- **不要人为加延迟**。PTS 已标注内容时刻，只需要按曝光时长做积分窗回推。
  凭空加 45ms 会让响应整整推后一个色阶，chroma 相关直接从 1.0 掉成负数。
- **合成必须乘性**。加法会让暗部（头发、鼻翼阴影、背景）的相对增量放大 2~3 倍，
  这是 RGB 活体检测最容易抓的一处伪影。

## 六、已知坑

- **拍照路径（AVCapturePhotoOutput）没接**。本工程只换视频流。走 video data output
  的活体 SDK 全覆盖；纯拍照校验的 App 仍然会拿到真相机。
- **10bit HDR 帧缓冲**（`R10k` / `x444`）不解析，帧缓冲通道会自动降级到图层采样。
- **模板像素格式**若是 420f/420v，`CIContext` 在 iOS 上可直接渲染；若出现花屏，
  在 prefs 里打开 `S3ForceBGRA` 开关走 BGRA 中转。
- **AWB 读法**：连续自动白平衡模式下要读 `deviceWhiteBalanceGains`（getter），
  `locked` 模式下 hook setter。两条都接了，日志里能看到实际值。
- **不要 hook App 自己合成全屏层的 Metal view**——会踩到 App 的渲染线程。
  用 SpringBoard 侧帧缓冲，进程隔离。


---

## 视频注入的两条路（1.4.0）

视频解码在 mediaserverd 里一律失败（AVFoundationErrorDomain -11800），
所以视频这条路不再依赖它，改由 JPEG 序列提供画面：

| | 谁生成 | 目录 | 说明 |
| --- | --- | --- | --- |
| 内部展开 | SpringBoard 解码 | /var/mobile/Library/Caches/com.lead.s3cam/frames | 选好素材后自动展开，约十几秒 |
| 外部预置 | PC 上的 ffmpeg | /var/mobile/Media/VCamFrames | 设备解不了视频时用，**优先级更高** |

两者都是 %05d.jpg 序列，mediaserverd 侧只用 ImageIO 逐帧读，没有任何解码器参与。

设备能解码时什么都不用做；日志里 JPEG 序列 那行显示 rames 增长就说明在展开。
设备解不了时，跑一次 	ools/make_frames.ps1，把目录拷进外部目录即可。

序列按 30fps 展开是刻意的：15fps 在 30fps 采集下每帧会被用两次，
连续两帧完全相同是可被检测的特征。

# S3Cam 功能架构（iOS 15.x）

系统：**iOS 15.0 ~ 15.8**。
越狱：**roothide 优先**（Dopamine-roothide / roothide Bootstrap），同时兼容 rootless 与 rootful。

---

## 零、先钉一条容易踩空的设备事实

**Dopamine 3.x 与 Dopamine-Roothide 3.x 的芯片支持范围一致，都是 A12 / A13 起（arm64e）。**
它依赖的 PAC（指针认证）绕过在 A10 上没有硬件基础 —— iPhone 7 是 A10 Fusion，纯 ARMv8-A。
[芯片支持表](https://xxtouch.app/en/docs/FAQ/faq-0002/)

所以 **iPhone 7 + iOS 15.x 上的 roothide 布局，在实现上只可能来自 roothide Bootstrap**
（TrollStore 安装的半越狱，[支持 iOS 15.0~17.0，ARM64 & ARM64e](https://theapplewiki.com/index.php?title=Bootstrap_(App))）。
功能上它和 Dopamine-roothide 提供同一套 jbroot + libroot + ellekit，对 tweak 来说差别很小；
差距在注入稳定性 —— 半越狱靠 launchd 劫持，SpringBoard 那一路偶尔会掉。

**代码对此不敏感**：`S3DetectJBType()` 是运行时探测（`jbroot` 符号 → `/var/jb` → `/Library/MobileSubstrate`），
探测到什么就用什么，不依赖外部告诉它"我们走的是哪个越狱"。所以不管现场是 Bootstrap 还是
Dopamine-roothide，同一份二进制都能起来，面板第一屏的 `jb` 和 `fb` 两个字段会说清实际状态。

| 设备 | 实际能用的 | 架构 | 默认档位 |
| --- | --- | --- | --- |
| iPhone 7（A10） | **roothide Bootstrap**（TrollStore） | arm64 | Balanced |
| iPhone XS 及更新（A12+） | **Dopamine-roothide** | arm64e | Full |
| 任意 A12+ | Dopamine 3.x（rootless） | 对应 | 同上 |
| 老设备 | checkra1n（rootful） | arm64 | Balanced |

工程出 **`arm64 arm64e` 双架构**，一份源码覆盖全部。

### A10 上 roothide 的已知薄弱点

| 现象 | 原因 | 检查 |
| --- | --- | --- |
| 面板 `fb=wait` 不动 | SpringBoard 没被注入，或 IOMFB 打不开 | Bootstrap App 里确认 tweak 注入已启用，再 respring |
| 面板 `fb=off` | A10 默认关（收益低、耗电） | 面板点「缓冲」按钮 → respring |
| 目标 App 里 `%ctor` 没跑 | Bootstrap 的 per-app 注入开关没开 | Bootstrap App → 该 App → 启用注入 |
| 配置写不进去 | `/var/mobile/Library/Preferences` 不可写 | 启动日志 `[S3Cam] shared dir → ...` 会落到 `/var/tmp` |

---

## 一、平台约束

这几条决定了后面所有设计，不能改：

| 约束 | 值 | 直接后果 |
| --- | --- | --- |
| A10 Fusion（PowerVR GT7600 Plus） | 纯 ARMv8-A，无 PAC | 只出 arm64 slice 也能跑，但为了 A12+ 设备保留 arm64e |
| 前置相机 | FaceTime HD 7MP，f/2.2，无 TrueDepth | 只能做 2D 面光源模型，没有深度/法线可用 |
| 采集分辨率 | 1280×720@30 或 1920×1080@30 | 1080p 时自动降档 |
| 屏幕 | 4.7" 1334×750 @60Hz | 帧预算 33.3ms，我们最多吃 11ms |
| 越狱形态 | rootful / rootless / **roothide** / trollstore 四种 | 路径与注入能力不同，必须运行时探测 |

**帧预算分配**：33.3ms 一帧，App 自己渲染取景约 8~12ms，我们最多 11ms。
超过就掉帧——**掉帧本身就是个破绽**，比光照做粗一点严重得多。所以自适应降档是架构级需求，不是优化项。

---

## 二、越狱形态适配（roothide 重点）

roothide 和 rootless 的核心差别是 **jbroot 路径随机化**：
rootless 是固定的 `/var/jb`，roothide 是
`/var/containers/Bundle/Application/.jbroot-XXXXXXXXXXXXXXXX`，每次重装都变。
所以任何写死 `/var/jb` 或 `/Library/...` 的路径在 roothide 上都会失效。

`S3Capability` 里做了三件事：

```c
S3JBType S3DetectJBType(void);          // 运行时判定四种形态
NSString *S3JBPath(NSString *path);     // 路径解析（rootless 加前缀 / roothide 走 jbroot）
NSString *S3SharedWritableDir(void);    // 跨进程可写目录，带三级 fallback
```

`jbroot()` **不硬链**，走 dlsym 弱取：

```c
fn = dlsym(RTLD_DEFAULT, "jbroot");
if (!fn) {
    void *h = dlopen("/usr/lib/libroothide.dylib", RTLD_LAZY);   // libroot 会重定向到真 jbroot
    if (h) fn = dlsym(h, "jbroot");
}
```

这样**同一份二进制**在 roothide / rootless / rootful 上都能跑，不需要为 roothide 单独编一个变体，
也不需要在编译机上装 roothide 的 tbd。

### 本工程的路径策略

好消息是：S3Cam **没有任何 jbroot 内的资源**。配置、共享内存后备文件、默认视频源全在 `/var/mobile` 下，
那是真实路径、跨进程共享、roothide 也不会重定向。

| 用途 | 路径 | 备注 |
| --- | --- | --- |
| 配置 | `S3SharedWritableDir()/com.lead.s3cam.plist` | 三级 fallback：`/var/mobile/Library/Preferences` → `/var/tmp` → `/tmp` |
| IPC 后备 | `S3SharedWritableDir()/.s3cam_light.bin` | `shm_open` 失败才用 |
| 默认视频 | `/var/mobile/Media/s3src.mp4` | 用户自己放 |

`S3SharedWritableDir()` 在启动时 `access(W_OK)` 探一次并打日志，面板第一屏能看到实际用的目录。

### 编译

```bash
# roothide（Dopamine-roothide 或 roothide Bootstrap）
make package FINALPACKAGE=1 THEOS_PACKAGE_SCHEME=roothide

# rootless（Dopamine 3.x / palera1n rootless）
make package FINALPACKAGE=1 THEOS_PACKAGE_SCHEME=rootless

# rootful（checkra1n / Cydia Substrate）
make package FINALPACKAGE=1
```

roothide scheme 只多两行：

```makefile
ifeq ($(THEOS_PACKAGE_SCHEME),roothide)
S3Cam_CFLAGS  += -DROOTHIDE
S3Cam_LDFLAGS += -Xlinker -rpath -Xlinker @loader_path/.jbroot/Library/Frameworks
endif
```

**不加 `-lroothide`** —— 因为 `jbroot` 是 dlsym 取的。这也意味着 rootless 包不需要另编一份。

依赖：`mobilesubstrate | ellekit`。roothide 的 ellekit 声明了 `Provides: mobilesubstrate`，
所以同一个 control 在三种环境下都能满足依赖。

---

## 二、分层

```
┌─────────────────────────── Control ───────────────────────────┐
│  S3Config      配置 + Darwin 通知热重载（/var/mobile/…plist）   │
│  S3Capability  机型 / 系统 / 越狱 / 推荐档位 / 帧预算            │
│  S3Menu        三指双击面板：实时读数 + 五个可调项               │
└───────────────────────────────┬───────────────────────────────┘
                                │
┌─────────────────────────── Pipeline ──────────────────────────┐
│  S3Pipeline   逐帧编排 · 耗时统计 · 自适应升降档                 │
└───┬───────────────┬───────────────┬───────────────┬───────────┘
    │               │               │               │
┌───▼────────┐ ┌────▼───────┐ ┌─────▼──────┐ ┌──────▼───────┐
│   Input    │ │   Model    │ │   Render   │ │    Output    │
├────────────┤ ├────────────┤ ├────────────┤ ├──────────────┤
│ScreenProbe │ │Photometry  │ │Illumination│ │FrameSource   │
│Framebuffer │ │FaceMask    │ │            │ │(池 + 帧源)   │
│Probe       │ │            │ │            │ │SampleBuffer  │
│ISP hook    │ │            │ │            │ │组装          │
└────────────┘ └────────────┘ └────────────┘ └──────────────┘
   数据进来        变成语义        变成图像        交还 App
```

### 模块职责

| 模块 | 干什么 | 不干什么 |
| --- | --- | --- |
| `S3ScreenProbe` | 图层树按 `面积×alpha` 积分，得出"屏幕这块面光源此刻对脸的照度" | 不解析 Metal/GL 打光 |
| `S3FramebufferProbe` | SpringBoard 侧读帧缓冲，主色直方图（5bit/通道），Metal 打光的唯一真值 | 不在 App 进程跑 |
| `S3IPC` | 上面两者之间的无锁共享内存（seq 双读防撕裂） | 不走 Darwin 通知（太慢） |
| `S3Photometry` | PTS→host clock、`[PTS−曝光, PTS]` 积分窗、AWB / ISO / 曝光比 | 不做图像 |
| `S3FaceMask` | Vision 人脸框，每 4 帧检测 + EMA 平滑 | 不做分割 |
| `S3Illumination` | 线性光空间乘性合成、面光源近场衰减、肤色约束、mask 缓存 | 不做几何变换 |
| `S3FrameSource` | 本地视频 / HLS 流 → CVPixelBuffer，内部缓冲池 | 不做渲染 |
| `S3Pipeline` | 上面全部串起来 + 自适应 + 统计 | 不持有 UI |
| `S3Capability` | 机型/系统/越狱探测，输出推荐档位和帧预算 | 不改运行时行为 |
| `S3Menu` | 面板 | 不做业务 |

---

## 三、逐帧数据流

```
                     ┌── 屏幕色阶切换（App 打光）
                     │
  CADisplayLink ─────┴──▶ ScreenProbe.scanWindows（每 4 拍）
       30Hz                · 遍历 window.layer 树
                           · 读 presentationLayer.backgroundColor
                           · 面积 × alpha 加权平均 → 线性光
                           · push 进 2048 条环形缓冲（带 hostTime）
                                │
  AVCaptureDevice hook ────────┤  AWB / ISO / 曝光写进 Photometry
                                │
  captureOutput ────────────────┤
                                ▼
                     ┌──────────────────────┐
                     │  Pipeline.frame      │
                     └──────────┬───────────┘
                                │
   ┌────────────────────────────┼─────────────────────────────┐
   │ 1 取源帧（下一帧视频 / 流） │
   │ 2 等比填充 + 旋转 + 镜像     │
   │ 3 Photometry.lightForPTS   │  ← [PTS−曝光, PTS] 积分平均
   │   → light, awbRatio, expRatio
   │ 4 Illumination.render      │  ← mask 按 maskID 缓存
   │   线性化 → 全局增益 → 光增量 → 回 sRGB → 抖动
   │ 5 CIContext → CVPixelBuffer │
   │ 6 复用模板 formatDesc 组装  │
   │ 7 记耗时 → 30 帧评估一次    │
   └────────────────────────────┴─────────────────────────────┘
                                │
                                ▼
                     delegate 收到 CMSampleBuffer
```

---

## 四、性能档位矩阵

档位是架构的一等公民。所有"要不要做这一步"的判断集中在 `S3TierProfileFor()`，不散落到各模块。

| 项 | Lite | Balanced（iPhone 7 默认） | Full（A12+） |
| --- | --- | --- | --- |
| 光照应答 | ✗ | ✓ | ✓ |
| 肤色约束 | ✗ | ✓ | ✓ |
| 中心高光 | ✗ | ✗ | ✓ |
| 光子噪声 | ✗ | ✗ | ✓ |
| AWB 漂移 | ✗ | ✓ | ✓ |
| 曝光联动 | ✗ | ✓ | ✓ |
| 亚像素抖动 | ✗ | ✓ | ✓ |
| mask 降采样 | 4× | 4× | 2× |
| mask 重算间隔 | 8 帧 | 2 帧 | 1 帧 |
| 典型耗时（720p） | 0.5ms | 4~8ms | 8~14ms |

降档路径：`Full → Balanced → Lite`。Lite 是兜底，任何情况下都能跑（只换帧）。

自适应规则（`S3Pipeline`）：

```
窗口 30 帧
avg > budget × 1.15        → 降一档，锁 90 帧
avg < budget × 0.55 连续两窗 → 升一档，锁 90 帧
上限 = S3Capability.recommendedTier
```

锁 90 帧是为了防抖：一帧偶发慢不该引起档位来回跳。

**mask 缓存是性能关键**：人脸 mask 变化远慢于光色。mask 按 `maskID` 缓存，只在 `maskRefreshEvery` 帧数到点、或人脸框漂移超过 2% 时重算。iPhone 7 上这一条能省掉一半开销。

---

## 五、功能开关表

`/var/mobile/Library/Preferences/com.lead.s3cam.plist`

| 键 | 类型 | 默认 | 说明 |
| --- | --- | --- | --- |
| `Enabled` | bool | true | 总开关 |
| `VideoPath` | string | `/var/mobile/Media/s3src.mp4` | 本地视频 |
| `StreamURL` | string | `""` | HLS / HTTP-MP4 地址（AVPlayer 不吃裸 RTMP） |
| `Loop` | bool | true | 循环播放 |
| `Mirror` | bool | false | 镜像 |
| `Rotation` | number | 0 | 0/90/180/270 |
| `TriColor` | bool | true | 三色应答总开关 |
| `Gain` | number | 0.55 | 光强 β |
| `Falloff` | number | 1.35 | 面光源近场衰减 |
| `Specular` | number | 0.22 | 高光（仅 Full） |
| `SkinBias` | number | 0.75 | 肤色约束权重 |
| `Noise` | number | 0.012 | 噪声（仅 Full） |
| `AWBFollow` | number | 1.0 | 跟随 ISP 白平衡漂移 |
| `ExposureFollow` | number | 1.0 | 跟随曝光变化 |
| `LatencyMs` | number | **0** | 时钟偏移校正，一般留 0 |
| `IntegrationMs` | number | **0** | 0 = 用实测曝光时长 |
| `JitterPx` | number | 1.0 | 亚像素抖动幅度 |
| `PinnedTier` | number | **-1** | -1 自适应；0/1/2 钉档 |
| `Verbose` | bool | false | 每 30 帧打一行日志 |
| `S3ForceBGRA` | bool | false | 渲染目标强制 BGRA（420f 花屏时开） |

---

## 六、部署路径

### 1) Dopamine-roothide（A12+，arm64e）

```bash
export THEOS=~/theos
cd S3Cam
make package FINALPACKAGE=1 THEOS_PACKAGE_SCHEME=roothide
# → packages/com.lead.s3cam_1.0.0_iphoneos-arm64.deb
```

Sileo 装，respring。`S3Capability.jbType` 会是 `roothide`，面板 `jb` 行显示 `roothide  sb=1`。

**注意**：这条路径要求 A12 或更新。iPhone 7 装不了 Dopamine，见开头第零节。

### 2) roothide Bootstrap（A10/A11/A12+，iOS 15.0~17.0）

iPhone 7 走这条。Bootstrap 是 TrollStore 装的半越狱，提供 roothide 的 libroot + ellekit，
**能注入 SpringBoard**，所以 `S3FramebufferProbe` 可用。

```bash
1. TrollStore 装好（iOS 15.0~15.5 走 Fugu15 / TrollStore 安装器）
2. Bootstrap 装好并启用（roothide 官方 App）
3. make package THEOS_PACKAGE_SCHEME=roothide，取 .deb
4. Sileo（Bootstrap 自带的）装包，respring
```

这条路径下 `jbType` 同样是 `roothide`。区别只在 arm64 slice 被加载。

### 3) Dopamine 3.x rootless（A12+）

```bash
make package FINALPACKAGE=1 THEOS_PACKAGE_SCHEME=rootless
```

`jbType` = `rootless`，路径走 `/var/jb`。

### 4) checkra1n rootful（老设备兜底）

iOS 15.0~15.7 可用。不指定 scheme：

```bash
make package FINALPACKAGE=1
```

`jbType` = `rootful`，`/var/jb` 不存在，路径原样。

### 5) 纯 TrollStore 注入（无 Bootstrap，iOS 15.0~15.5）

只能单 App 注入，`S3FramebufferProbe` 用不了（拿不到 SpringBoard）。

```
1. TrollStore + ElleKit for TrollStore（提供 MSHookMessageEx）
2. make package 后取 .dylib，用 TrollFools 注入目标 App
3. 配置写到 S3SharedWritableDir()，启动日志里能看到实际路径
```

`jbType` = `trollstore`，`canInjectSpringBoard` = NO。

---

## 七、iOS 15 兼容性巡检结果

| API | 最低版本 | 处理 |
| --- | --- | --- |
| `CAFrameRateRangeMake` / `preferredFrameRateRange` | iOS 15.0 | ✓ 直接用 |
| `AVCaptureInputPort.sourceDevice` | iOS 16.0 | 用 `valueForKey:` 兜底 |
| `VNDetectFaceRectanglesRequestRevision3` | iOS 15.0 | 不钉 revision，用默认 |
| `AVCaptureConnection.videoOrientation` | iOS 8（17 废弃） | ✓ 直接用 |
| `deviceWhiteBalanceGains` | iOS 10 | ✓ |
| `exposureDuration` / `ISO` | iOS 8 | ✓ |
| `kCVPixelBufferMetalCompatibilityKey` | iOS 10 | ✓ |
| `connectedScenes` / `initWithWindowScene:` | iOS 13 | ✓ |
| `CIColorKernel kernelWithString:` | iOS 8 | ✓ |
| `os_unfair_lock` | iOS 10 | ✓ |
| `jbroot()`（roothide） | roothide 专有 | **dlsym 弱取**，不硬链 libroothide |
| `shm_open()` | POSIX | roothide 下 `/dev/shm` 可能不可用，已加文件映射 fallback |

---

## 八、已知限制（写在前面，不藏）

- **iPhone 7 跑不了 Dopamine**。A10 没有 PAC，Dopamine / Dopamine-roothide 都要求 A12+。
  iPhone 7 想上 roothide 布局只能走 roothide Bootstrap（TrollStore 半越狱）。
- **拍照路径没接**。只换 `AVCaptureVideoDataOutput`。纯 `AVCapturePhotoOutput` 校验的 App 仍然拿到真相机。
- **Metal 全屏打光**在 App 内采不到。A10 上 `recommendCustomFramebuffer` 默认关（收益低、白耗电），
  这类 App 会退化成"只有 AWB/曝光联动、没有光增量"。手动开：`S3Framebuffer=1`。
- **420f 渲染**依赖 iOS CoreImage 的 YUV 输出能力。出现花屏就把 `S3ForceBGRA` 打开，代价是多一次 BGRA→420f 转换。
- **10bit HDR 帧缓冲**（`R10k`/`x444`）不解析。
- **roothide 重装越狱会换 jbroot 路径**。配置和 IPC 后备文件都在 `/var/mobile` 或 `/var/tmp`，
  不受影响；但如果你把视频源放进 jbroot，重装后路径会失效。
- **裸 RTMP 不支持**。AVPlayer 只吃 HLS / HTTP-MP4，推流要在 PC 端转一道：

```bash
ffmpeg -re -i rtmp://HOST/live/s -c copy -f hls -hls_time 1 -hls_list_size 3 /var/www/hls/s.m3u8
```

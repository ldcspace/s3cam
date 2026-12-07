# Ljx-VCam v2.0.1

**Ljx-VCam** 是一款面向越狱 iOS 设备（iOS 15.0+，同时支持 **RootHide** 与 **rootless**，`arm64 + arm64e`）的高性能虚拟相机插件，支持将 **OBS 实时直播流（WebRTC WHEP / 裸 H.264 TCP / HLS）**、**本地视频（最高 60 fps）** 或 **本地照片** 低延迟注入到系统相机实时流中，并内置 **5 路几何缓冲环渲染管线**、**1–2 帧超低延迟 6 色标定屏幕补光**、**6 槽素材库构图记忆** 以及 **独立透明磨砂玻璃悬浮日志窗**。

> [!IMPORTANT]
> **最新正式版下载（`v2.0.1`）**
> - **Release 发布页**：https://github.com/LjxLya/Ljx-VCam/releases/tag/v2.0.1
> - **全部历史版本**：https://github.com/LjxLya/Ljx-VCam/releases
>
> | 越狱环境 | 安装包直链 |
> |---|---|
> | **RootHide** | [ljx-vcam-roothide-2.0.1.deb](https://github.com/LjxLya/Ljx-VCam/releases/download/v2.0.1/ljx-vcam-roothide-2.0.1.deb) |
> | **rootless** | [ljx-vcam-rootless-2.0.1.deb](https://github.com/LjxLya/Ljx-VCam/releases/download/v2.0.1/ljx-vcam-rootless-2.0.1.deb) |

---

## 核心特性（v2.0.1）

### 1. 多源低延迟输入 & 无锁共享内存直传
- **OBS WebRTC（WHEP）毫秒级推流**：内置 `libdatachannel v0.24.8` + `Mbed TLS 3.6.3` 双架构静态库与 RFC 6184 H.264 RTP 解包器，支持 `whep://电脑IP:8889/vcam` / `http://电脑IP:8889/vcam/whep`；内置 RTP 序列号断层、padding 探测包过滤、4 MB 缓冲上限保护、0.5 s RTCP PLI 关键帧恢复与失效会话远端 `DELETE` 清理。
- **裸 H.264 TCP (`:9000`) & HLS 兼容**：完整保留低延迟裸流硬解与 HLS 直播回退，重连与销毁线程安全。
- **本地 6 槽照片/视频储存库 + 构图记忆**：
  - 独立 6 槽照片与 6 槽视频库，支持缩略图预览、一键切换与单槽更换；
  - 每个本地视频槽位独立持久化保存位移（`offsetX / offsetY`）、缩放（`zoom`）与旋转（`rotation`），Respring 后自动还原；
  - 「画面调整」面板内置单行快捷槽位切换栏。
- **跨进程无锁双缓冲 `mmap` 共享内存（BGRA）**：SpringBoard 与 `mediaserverd` / `cameracaptured` 通过 `/tmp/VCamMedia/live-frame.shm` + Darwin Notify 事件驱动交换原始帧（自动回退 JPEG），彻底消除每帧落盘编解码开销。

### 2. 相机渲染管线加固（5 缓冲环 & 零风暴）
- **5 路并发几何缓冲环（`VCAM_MAX_GEOMETRIES = 5`）**：覆盖预览流、BGRA 数据流、副流与拍照流，消除多流并发下的几何拒绝；所有 `≤ 5.2 MP` 流全速主线程渲染，仅 `> 5.2 MP` 超高像素拍照缓冲限频至 1 Hz。
- **硬件压缩格式白名单过滤（`VCamIsCopyablePixelFormat`）**：自动跳过苹果内部不可 CPU 锁定的硬件压缩 `BWNodeOutput` 格式（如 `&8f` / `q8f`），实测彻底消除 90+ Hz 拷贝失败与跳帧风暴。
- **异步对焦锁定与节点/App 追踪**：对焦锁（AF Lock）移出相机实时回调线程至独立 `sFocusLockQueue`；通过关联对象零分配缓存每路输出节点短名（`PixelXfer` / `RemoteQ` / `Preview` 等）及调用方 App Bundle ID。

### 3. 1–2 帧超低延迟屏幕补光 & 画面调色
- **60–120 Hz 高刷取色 + 14 ms 有界微等待**：SpringBoard 采用 `CADisplayLink` + 复用 `6×6` 位图上下文与中心留空十字准星（零自采样污染），经单寄存器 64 位 Darwin Notify 快通道直送相机服务；相机回调仅在颜色跳变帧触发 `≤ 14 ms` `NSCondition` 微等待，实现 **1 帧（33 ms）起效 / 2 帧（67 ms）稳定**。
- **物理面光源着色器（6 色实拍标定）**：
  - 全脸宽柔遮罩覆盖额头、双颊、下巴并柔接上颈（`elRy=1.125, yOff=0.025, rx=0.90, feather=0.30, side=0.25, neck=0.50`），内置肤色门控与暗部保护，灰墙与黑衣领零溢出；
  - 固定正前微偏下对称面光源（`dirX=0, dirY=-0.14, wrap=0.58`），压低白页泛白与 T 区塑料油光，按红/绿/蓝/青/黄/白 6 色实拍基准平衡光谱响应。
- **精简双色开关 + 6 项手动精调**：
  - 「补光参数」顶栏采用 2 个等宽配色按钮（**关闭 = 透明玻璃色**，**开启 = 浅绿色**）：
    - **`人脸补光`**：主开关与悬浮取色环联动；
    - **`闪光退色`**：中性白页瞬间清残色并收敛增益至 `0.20`，单一高饱和色停留 `≥ 300 ms` 平滑退色、切新色瞬间重装。
  - 支持 `补光强度`（`0%–200%`，`1%` 步进）、`曝光增强`（`0.10 EV` 步进）、`亮度`、`对比度`、`饱和度`、`色温` 实时微调与一键重置。

### 4. 独立磨砂玻璃悬浮日志窗 & 穿透式交互
- **独立可拖拽悬浮日志窗**：主菜单通过「日志浮窗」开关控制，透明磨砂玻璃样式（`UIBlurEffectStyleSystemUltraThinMaterialDark`）不遮挡主界面。
- **顶栏 4 钮高效排障**：`实时日志 v2.0.1` + **`完整 / 精简`**（点击展开可滚动完整诊断，再点秒回常驻视图）+ **`清零`**（通过 Darwin Notify 跨进程同步清零 `mediaserverd` 计数、峰值、报错与旧 App 缓存）+ **`复制`**（任何模式下均默认复制完整诊断报告）+ **`✕`**。
- **默认常驻视图清爽聚焦**：展示 `App`、细化性能（相机/提交帧率、渲染现/均/峰、拷贝 1 位小数与峰值、14 ms 微等均/命中）、`活跃缓冲环 (N/5)`，以及仅在异常发生时才浮出的红框告警。

---

## 源码目录结构

| 路径 | 所属进程 / 职责 |
|---|---|
| `Tweak.x` | 相机服务（`mediaserverd` / `cameracaptured`）`BWNodeOutput` Hook、节点与 App ID 缓存、异步对焦锁 |
| `image_utils.h / .m` | 5 路几何缓冲环、Core Image 渲染合成、Vision ~10 Hz 人脸追踪、6 色标定屏幕补光着色器、手动 5 项调色、跨进程清零与性能遥测 |
| `Menu.x` | SpringBoard 注入入口，挂载悬浮控制窗与帧发布器 |
| `menu_ui.m` / `vcam_menu.h` | 穿透式悬浮药丸、主菜单、二级面板（画面调整 / 补光参数 / 6 槽库）、`CADisplayLink` 取色环与退色状态机、独立磨砂玻璃悬浮日志窗 |
| `frame_publisher.h / .m` | SpringBoard 本地视频抽帧（最高 60 fps 零拷贝）与推流画面发布器 |
| `webrtc_whep_decoder.h / .m` | MediaMTX WebRTC WHEP 信令、RFC 6184 H.264 RTP 组包、VideoToolbox 硬解与 PLI 恢复 |
| `h264_tcp_decoder.h / .m` | 裸 Annex-B H.264 TCP (`:9000`) 接收与 VideoToolbox 硬解 |
| `vcam_shared.h / .m` | 持久化设置（`/var/mobile/Media/VCam/settings.plist`）、Darwin Notify 跨进程同步、补光 64 位快通道、日志清零通知与心跳状态 |
| `vcam_shm.h / .m` | 无锁双缓冲 `mmap` 共享内存（`/tmp/VCamMedia/live-frame.shm`，`acq_rel` 屏障） |
| `tools/geometry_ring_test.c` | 几何缓冲环核心状态机宿主机 C 回归测试 |
| `tools/shm_ring_test.c` | 共享内存双缓冲并发宿主机 C 回归测试 |
| `.github/workflows/build.yml` | `macos-15` 自动构建 `rootless` + `RootHide` DEB 与 Release 发布流水线 |

---

## OBS / MediaMTX 推流接入

### 方式一：MediaMTX WebRTC（WHEP，推荐・最低延迟）
1. 电脑端启动 [MediaMTX](https://github.com/bluenviron/mediamtx)，放行防火墙入站 `TCP 8889`、`UDP 8189`、`TCP 8189`（跨虚拟局域网时将虚拟 IP 填入 `webrtcAdditionalHosts`）。
2. OBS Studio（30+）推流服务选择 **`WHIP`**，服务器填 `http://127.0.0.1:8889/vcam/whip`（推荐关闭 B 帧、`tune=zerolatency`、关键帧间隔 `1–2 s`）。
3. 手机端在菜单点击「WHEP / H.264 / HLS 推流」，填入 `whep://电脑IP:8889/vcam` 或 `http://电脑IP:8889/vcam/whep`。

### 方式二：裸 H.264 TCP / HLS
- 裸 H.264 TCP：`h264://电脑IP:9000`
- HLS：`http://电脑IP:8888/vcam/index.m3u8`

---

## 安装与使用建议

1. 卸载旧版（如有）→ 使用 Sileo / Zebra / Filza 安装对应越狱环境的 `ljx-vcam-roothide-2.0.1.deb` 或 `ljx-vcam-rootless-2.0.1.deb`。
2. **安装后必须 Respring**（若悬浮日志提示服务版本未同步，请执行 `killall mediaserverd` 或重启用户空间）。
3. 打开悬浮日志窗确认顶栏显示 **`v2.0.1`**、无红框告警、活跃缓冲环正常递增。
4. 补光参数建议起步：**`人脸补光`（浅绿）**、**`闪光退色`（浅绿）**、**`补光强度 25%–35%`**、其余 5 项归零，按素材明暗与构图微调即可。

---

## 编译说明

本项目通过 GitHub Actions（`.github/workflows/build.yml`，`macos-15`）自动执行：
1. 宿主机 C 回归测试（`geometry_ring_test.c` + `shm_ring_test.c`）；
2. 构建并缓存 `Mbed TLS 3.6.3` + `libdatachannel v0.24.8`（`arm64 + arm64e`）；
3. 使用 Theos + iOS 16.5 SDK 分别打包 `rootless` 与 `RootHide` DEB 并发布 GitHub Release。

# Ljx-VCam (`LjxLya/Ljx-VCam`) 项目开发规范

本项目用于持续开发、维护与修复越狱 iOS 虚拟相机插件 **Ljx-VCam**（基于 Theos，iOS 15.0+ / iOS 16.5 SDK，`arm64 + arm64e`，同时产物支持 **RootHide** 与 **rootless**）。

## 仓库与构建信息
- **GitHub 仓库**：`https://github.com/LjxLya/Ljx-VCam`（Public）
- **默认分支**：`main`（单一主分支；新特性/大改动可建 `feat/<topic>` 测试后合并至 `main`）
- **CI 自动编译**：`.github/workflows/build.yml`（`macos-15` Runner）
  - 推送至 `feat/**` 自动编译并发布 **Pre-release**；
  - 推送/合并至 `main` 自动编译并将对应版本发布/升级为 **Latest 正式版**。
- **本机环境**：Windows（无本地 iOS SDK / Theos），代码修改后通过 GitHub Actions 完成真机 `.deb` 编译与 C 回归测试（`tools/geometry_ring_test.c`、`tools/shm_ring_test.c`）。

## 代码模块总览
- **相机服务侧（`mediaserverd` / `cameracaptured`）**：
  - `Tweak.x`：`BWNodeOutput` 回调 Hook、输出节点名与调用方 App ID 关联缓存、异步对焦锁定（`sFocusLockQueue`）。
  - `image_utils.h/.m`：5 路几何缓冲环、`VCamIsCopyablePixelFormat` 硬件压缩过滤、14 ms 有界变色微等待、Core Image 渲染合成、Vision ~10 Hz 人脸追踪、6 色实拍标定屏幕补光着色器、手动 5 项调色及跨进程清零遥测。
- **SpringBoard 菜单与解码发布侧**：
  - `Menu.x`：SpringBoard 启动挂载悬浮窗与帧发布器。
  - `menu_ui.m`、`vcam_menu.h`：悬浮启动药丸、主菜单、二级面板（`画面调整`、`补光参数`、`照片/视频 6 槽储存库`）、`CADisplayLink` 实时取色环与退色状态机、6 槽视频位置比例记忆以及独立磨砂玻璃悬浮日志窗。
  - `frame_publisher.h/.m`：本地视频（最高 60 fps 零拷贝）与推流帧发布到共享内存。
  - `webrtc_whep_decoder.h/.m`：MediaMTX WebRTC（WHEP）解码、`libdatachannel` + RFC 6184 H.264 RTP 解包、4 MB 缓冲上限与丢包 PLI 恢复。
  - `h264_tcp_decoder.h/.m`：裸 Annex-B H.264 TCP (`:9000`) 硬解。
- **跨进程共享层**：
  - `vcam_shared.h/.m`：持久化配置（`/var/mobile/Media/VCam/settings.plist`）+ Darwin Notify 跨进程同步 + 运行时状态、人脸补光 64 位快通道与日志跨进程清零通道（`telemetry.reset`）。
  - `vcam_shm.h/.m`：无锁双缓冲 `mmap` 共享内存（`/tmp/VCamMedia/live-frame.shm`，`acq_rel` 屏障，BGRA 原始帧，自动兼容 JPEG 回退）。
- **构建与版本**：`Makefile`、`control`、`vcam.plist`、`vcam_menu.plist`、`.github/workflows/build.yml`。

## 必须遵守的工程红线
1. **SpringBoard 防注销（Jetsam / Watchdog）**：
   - 屏幕抓屏（`_UICreateScreenUIImage` / `UIGetScreenImage`）只能在主线程执行；`_UICreateScreenUIImage` 返回 `+1` 对象，必须通过 `__bridge_transfer` 交由 ARC 及时释放，避免全屏 IOSurface 泄漏。
   - 保持自适应采样节拍与前台 App 切换保护，不得在高频回调里同步写 plist。
2. **相机回调线程零阻塞**：
   - `image_utils.m` 的相机帧回调及持有 `sLock` 期间禁止磁盘 I/O 与同步 `AVPlayer` 调用；有界变色微等待不得超过 `14 ms` 且禁止持 `sLock` 等待；`> 5.2 MP` 超高像素缓冲保持 1 Hz 限频。
3. **CIKL 着色器安全**：
   - 所有 `smoothstep(edge0, edge1, x)` 必须严格满足 `edge0 < edge1`。
4. **跨进程配置与 RootHide 兼容**：
   - 新增配置优先走 `VCamSetSetting` / `VCamCopySetting`；数值或布尔键必须同步注册到 `vcam_shared.m` 的 `VCamSerializeSettingValue` 与 `VCamDeserializeSettingValue`。
5. **编码、换行与版本号同步**：
   - 所有编辑后的源码、配置与文档文件必须保持 **UTF-8（无 BOM）+ LF（`\n`）换行**（尤其 `control` 严禁出现 `\r\n`）。
   - 每次发版前必须同步递增 `control` 的 `Version:` 与 `vcam_shared.m` 的 `VCamRuntimeVersion` 保持一致。

## 协作习惯
- 使用简洁中文沟通。
- 改动前先分析原因并给出方案，经用户拍板后再开工；涉及 UI 改动优先提供交互效果图。
- 未经用户确认不擅自推送或删除远程分支/Release。

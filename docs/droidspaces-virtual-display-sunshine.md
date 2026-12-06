# 虚拟屏（不开 anland App）+ Sunshine 远程串流：设计与可行性

> 状态：**调研 + 设计稿，未实现、未上机**。写作 2026-12-06。
> 事实部分已按源码核对，依据见 [`droidspaces-gpu-and-anland.md`](droidspaces-gpu-and-anland.md)；
> 标 **推断** 的条目是阅读代码得出、尚未在设备上验证。
>
> **一句话结论**：你要的东西可行，而且比旧稿判断的简单——
> ① 「虚拟屏」不用自己造，`kwin_wayland --anland` 本身就是无 DRM/KMS 的 headless 后端，
> 只缺一个提供缓冲的 consumer；
> ② Sunshine 的采集**可以零代码接入**（它自带 KDE 直连 screencast 后端 `kwingrab`）；
> ③ 真正的工作量只有一个：**Sunshine 在 Adreno 上没有硬件编码器**，
> 而 Droidspaces 恰好已经把 Venus 的 V4L2 M2M 编码节点镜像进容器——这是本设计的关键一跳。

---

## 1. 目标拆解

| 需求 | 结论 |
|---|---|
| 画面在虚拟屏上产生，不必真机打开 anland | ✅ `kwin_wayland --anland` 无 KMS，分辨率/刷新率由 consumer 指定 |
| 不亮屏、App 不在前台也不影响 | ✅ 帧从不进 BufferQueue / SurfaceFlinger |
| Sunshine 抓取 | ✅ KWin 的 `zkde_screencast` → PipeWire → Sunshine `kwingrab`（零代码）；失败则退回自建 PipeWire 或自写采集后端 |
| 带 GPU 加速 | 渲染/合成 ✅ 确认；采集 ✅ 零拷贝可达；**编码 ⚠️ 默认是 x264 软件编码**，要硬件编码需接 Venus V4L2 |
| 手机侧无 App 参与 | ✅ 整个链路都在容器内（Sunshine 也跑容器里） |

---

## 2. 为什么「虚拟屏」已经存在

关键事实（源码依据见内部机理文档 §4）：

- KWin 有一个**独立平台后端**插件 `anland`（`producers/kde/anland_backend/src/backends/anland/`，
  通过 `src/backends/CMakeLists.txt` 的 `add_subdirectory(anland)` 挂进去），用
  `eglGetPlatformDisplayEXT(EGL_PLATFORM_SURFACELESS_MESA, ...)`——**surfaceless EGL，没有任何
  DRM card / KMS / ANativeWindow**。
- 启动就是 `kwin_wayland --anland`（socket 走 `--anland` 参数或 `$ANLAND_SOCKET`，
  容器里通常 bind-mount 成 `/run/display.sock`）。
- 它的输出尺寸/格式来自 consumer 的 `set_screen_info(w,h,format,refresh)`。

所以「虚拟显示」不是我们要造的东西，**它是 anland 后端的工作方式**。缺的只是另一半：
**谁当 consumer**。而 consumer 的契约是纯 POSIX（`push_dmabufs` / `select_dmabuf` /
`wait_render_done` / `refresh_done`），且**缓冲由 consumer 自己分配**（这一点在
`display_consumer.c:348` 的 `DATA_MSG_BUFS_READY` 里定死了），与 Surface 完全无关。

> 因此旧稿里「必须换 wlroots 合成器」「必须 vkms 虚拟 DRM 连接器」两条都可以划掉。

---

## 3. 推荐架构（A）

```
┌─ 容器（Droidspaces，Ubuntu/Debian aarch64，glibc）──────────────────────────┐
│                                                                             │
│  kwin_wayland --anland  ──渲染进 consumer 的 dma-buf（EGL/KGSL，全 GPU）     │
│        │  ▲                                                                 │
│        │  └── /run/display.sock ── anland broker（Droidspaces 内嵌，零改动） │
│        │                                    ▲                               │
│        │  Wayland 客户端                     │ 5 个 fd + BUFS_READY          │
│        ▼                                    │                               │
│  plasmashell / 应用              anland-sink（新写，~600 行 C）              │
│                                        │  import dma-buf → 交下游            │
│                                        ▼                                    │
│                                  Sunshine（容器内原生 aarch64）              │
│                                   采集：kwingrab（KWin→zkde_screencast→PipeWire）│
│                                   编码：x264（先跑通）/ Venus V4L2（后接）    │
└─────────────────────────────────────────────────────────────────────────────┘
                                    ▲ TCP 47989/47984/48010
                            Moonlight 客户端（任意平台）
```

为什么 Sunshine 要放**容器里**、而不是 Android 侧：Sunshine 是 glibc + Boost + OpenSSL +
ffmpeg + PipeWire 的常规 Linux 程序，**官方发行 aarch64 RPM**（`Sunshine-*-1.fc4x.aarch64.rpm`、
`*.suse.*.aarch64.rpm`），所以「容器内原生跑」是有官方构建支撑的目标；搬去 bionic 则是纯移植工程。
旧的「Sunshine 跑 Android、用 MediaCodec 编码」思路可以彻底放弃。

---

## 4. 三段链路的真实成本

### 4.1 渲染 / 合成 —— 全 GPU ✅

容器内 Mesa（freedreno + turnip，`MESA_LOADER_DRIVER_OVERRIDE=kgsl`、`FD_FORCE_KGSL=1`）直接
驱动 `/dev/kgsl-3d0`；KWin 用 surfaceless EGL 渲染进 consumer 提供的 dma-buf。
CPU 不碰像素。

**关键未知（P1 第一个要撞的墙）**：consumer 分配的 dma-buf 能不能被 KGSL 当**渲染目标**。
App 路径只证明了反方向（Android 分配 → 容器导入）。容器内可选分配器：
1. `/dev/dma_heap/*` + `DMA_HEAP_IOCTL_ALLOC`（Droidspaces `--gpu` 已镜像 `dma_heap`）——
   最可能成功，但 buffer 是 linear、无 UBWC，渲染性能可能掉；
2. `gbm` on `/dev/dri/renderD128`（msm 驱动）——能否 `DRM_IOCTL_MODE_CREATE_DUMB` 待验；
   `--gpu` 下没有 `card0`，`--hw-access` 才有。
> 兜底顺序：dma_heap system → dma_heap 其它 heap（`qcom`/`system-uncached`）→ `--hw-access` + gbm。

### 4.2 采集 —— 可以零代码 ✅（这是本次最大的简化）

Sunshine 自带 **`src/platform/linux/kwingrab.cpp`**，文件头写得很直白：

> KWin direct ScreenCast capture via `zkde_screencast_unstable_v1` Wayland protocol.
> Bypasses xdg-desktop-portal entirely. Sunshine connects directly to KWin's Wayland protocol
> to obtain a PipeWire node_id, then streams frames via PipeWire.
> Chain: KWin → Wayland kde_screencast → PipeWire → Sunshine

它只需要两件事：`WAYLAND_DISPLAY` 指到 KWin；在
`~/.local/share/applications/` 放一个 `X-KDE-Wayland-Interfaces=zkde_screencast_unstable_v1`
的 `.desktop`（`kwingrab.cpp:48`、`:135` 会自动生成/提示）。两者在容器里都自然满足。

而 patched KWin 保留了 screencast 插件（anland 后端的 CMake 里 `PkgConfig::PipeWire` 就是
给 top-level screencast 插件用的）。**推断**：anland 后端的输出能否被 KWin 的 screencast 源
正常抓取——理论上它就是个普通 `Output` + `ItemRendererOpenGL`，应该可以；这是 P2 的验证点。

采集三条备选（按代价排序）：

| 方案 | 工作量 | 说明 |
|---|---|---|
| **kwingrab**（推荐先试） | **0** | KWin 自己把输出渲染进 PipeWire dma-buf；Sunshine 现成 |
| sink 自己发 PipeWire 流 | 中（~300 行，spa/pipewire） | sink 拿到的是 consumer 的原始 dma-buf，完全可控；Sunshine 的 `pipewire.cpp` 直接消费 |
| 自写 `src/platform/linux/anlandgrab.cpp` | 中大 | 实现 `platf::display_t::capture(push,pull)`，图像生命周期与 `select_dmabuf`/`refresh_done` 天然对齐；好处是最短路径、最可控 |

### 4.3 编码 —— 唯一的硬骨头 ⚠️

Sunshine 的 Linux 编码器只有：VAAPI、Vulkan Video、NVENC/CUDA、Software(x264)。逐一对
Adreno/容器判定：

| 编码器 | 判定 |
|---|---|
| VAAPI | ✗ 无 VA driver（Adreno 没有；`libva-v4l2-request` 是 stateless 硬解，不是硬编） |
| NVENC/CUDA | ✗ 无 NVIDIA |
| Vulkan Video | ✗ **推断**：Turnip 目前只覆盖 `VK_KHR_video_decode_*`，没有 `video_encode`。P0 用 `vulkaninfo` 一票否决即可 |
| Software x264 | ✓ 能跑，但是 **CPU 编码 + 每帧从 GPU 回读**。`pipewire.cpp:352` 只有在 `mem_type == vaapi/vulkan/cuda` 时才请求 `SPA_DATA_DmaBuf`，`system` 内存类型直接拿 `MemPtr`——即 1080p 下每帧一次全帧下载。1080p30 勉强，60 不行 |
| **Venus V4L2 M2M** | **✓ 最有希望，且被 Droidspaces 显式支持** |

#### Venus V4L2 M2M 这条路为什么可信

Droidspaces 的 `src/hw/gpu.c` 在 `--gpu` 下**专门为容器里的 ffmpeg `v4l2m2m` 探测并镜像
`/dev/video*` 编解码节点**（`is_v4l2_codec()` 只放 M2M 节点；还专门跳过 Exynos secure 节点
以免崩机），注释里直接点名 Jellyfin 和 ffmpeg 的 v4l2m2m。高通机器上那就是 **venus 编码器
（典型 `/dev/video33`）**。也就是说「容器内用厂商硬件编解码器」是他们已经调过的路径，
我们不是开荒。

落地方式（按侵入性递增）：

1. **先验证**：容器里 `ffmpeg -f lavfi -i testsrc -c:v h264_v4l2m2m -b:v 8M out.mp4`
   （或 `gst-launch-1.0 ... v4l2h264enc`）。跑通就说明硬件编码器可用。
2. **给 Sunshine 加编码器插件** `src/video/enc_v4l2m2m.cpp`（预留位）：Sunshine 的编码器
   接口是 `platf::encode_t::encode(frame_index, ...)` + `avcodec_encode_device_t::convert()`。
   最小实现 = 在 `convert()` 里把输入 `img_t` 转成 NV12 喂 V4L2 M2M，`encode()` 里
   `VIDIOC_QBUF/DQBUF` 取 H.264 AU 塞进现有分包器。
   - 简单版：`avcodec_send_frame` 到一个 `h264_v4l2m2m` ffmpeg 编码器（Sunshine 已链 ffmpeg，
     `-c:v h264_v4l2m2m` 就是 ffmpeg 的 v4l2_m2m 封装），RGB→NV12 用 `sws_scale`（CPU 一次缩放，
     但比特流编码在硬件）。
   - 零拷贝版：`sws_scale` 换成 EGL/FBO（把 luma、chroma 分别渲进同一个 dma-buf 的两个 plane 的
     EGLImage），再用 `V4L2_MEMORY_DMABUF` 直接把 fd 交给 venus。工作量明显更大，收益是省掉
     每帧一次 CPU 缩放。
3. **不要**走 MediaCodec：那是 bionic 的 `libmediandk`，glibc 容器进程链不上，只能靠跨 ABI
   helper 进程（除非选下面路线 D）。

---

## 5. 路线对比：还有一条更省事的路

| 路线 | 渲染 | 采集 | 编码 | App 参与 | 增量工作量 |
|---|---|---|---|---|---|
| **A. 容器内 KWin + Sunshine（x264）** | GPU | KWin→PipeWire | **CPU** | 无 | sink + Sunshine 打包 |
| **B. A + Venus V4L2 编码器** | GPU | 零拷贝 | **硬件** | 无 | A + Sunshine 新编码器 |
| **C. 容器内 KWin + 自写采集后端** | GPU | 零拷贝 | 同 A/B | 无 | sink + `anlandgrab.cpp` |
| **D. Android 侧 headless sink + MediaCodec + 现有 WebRTC** | GPU | 零拷贝 | **硬件**（MediaCodec） | 无（无窗口、不亮屏） | sink（Android 侧）+ 把 tap 的目标从 SurfaceTexture 换成 MediaCodec 的 input Surface |

**路线 D 值得认真考虑**：它等于把本项目已有的东西去掉「App 界面」这一层——
`MediaCodec.createInputSurface()` 让编码器自己持有一个 Surface，我们用 EGL 把 dma-buf 画进去
（全 GPU），编码器出 H.264 给 libwebrtc。相比现在的 `SurfaceTexture` 路径，**省掉一次 GPU→CPU
回读**（现在 `DisplayCapturer` 是拿 CPU 帧喂 libwebrtc），是性能上最大的一笔，而且完全复用已
验证的 libwebrtc + 网页观看端 + DataChannel 输入。

选择建议：
- 要 **Moonlight 生态**（多客户端、成熟码率控制、手柄映射）→ A/B；
- 只要 **浏览器看 + 低延迟 + 硬件编码**，且不想动 Sunshine → D（增量最小、风险最低）；
- 想 **完全掌握管线**、以后还要接别的编码器 → C。

---

## 6. Droidspaces 侧配置（照抄即可）

```ini
# 容器配置
enable_anland=1          # Anland Display = 开
enable_x11=0             # Termux:X11 = 关（一个容器只能一条显示通路，开着它 anland 会灰掉）
enable_virgl=0           # 高通走 turnip/kgsl，不需要 virgl
enable_pulseaudio=0      # 用容器内 PipeWire/Pulse 自己管（否则清掉 PULSE_SERVER）
gpu=1                    # --gpu：render 节点 + dma_heap + video* 编解码节点
# 若要让 Sunshine 注入输入（uinput），必须 hw-access=1：
#   /dev/uinput 不在 gpu.c 的镜像表里，--gpu 模式下容器内不存在
```

```sh
# 容器内环境（sunshine 与 kwin 都要看到）
export ANLAND_SOCKET=/run/display.sock
export ANLAND_DRM_DEVICE=/dev/dri/renderD128
export MESA_LOADER_DRIVER_OVERRIDE=kgsl GALLIUM_DRIVER=kgsl FD_FORCE_KGSL=1
export ANLAND_SKIP_IMPLICIT_SYNC_WAIT=1
export XDG_RUNTIME_DIR=/run/user/$(id -u)
```

非 root 用户跑桌面/串流时：`usermod -aG droidspaces-gpu <user>`。

内核侧是 Droidspaces 的老要求（`Documentation/Kernel-Configuration.md`）：多数 stock 内核缺
所需的 namespace/cgroup 选项，需要社区内核或自编译——这点跟本设计无关，但会先拦住一切。

---

## 7. 分阶段计划与验收

**P0 探测（不改代码，先定路线，半天）**
在真机容器里跑 `tools/probe-device.sh`（本仓库已有）+ 三条命令：

```sh
vulkaninfo --summary 2>/dev/null | grep -i video        # 有没有 video_encode 队列
ls -l /dev/video* ; ffmpeg -hide_banner -encoders | grep v4l2m2m
ls /dev/dma_heap/ ; ls -l /dev/dri/
```
验收：明确「Vulkan Video 有无 / Venus 编码器号 / dma_heap 可用性」→ 定 A/B/C/D。

**P1 容器内 headless 桌面（核心，独立价值最大）**
装 patched KWin（`producers/kde/ubuntu2604_v5/` 对应你的发行版的目录，跑 `build.sh`）+ 写 sink：
先只做「提供缓冲 + 收帧 + 丢弃 + 统计」，验证 buffer 轮转与 fence 语义。
验收：不开 anland App、屏幕熄灭，`kwin_wayland --anland` 起得来，Plasma 起得来，
sink 侧 `frames` 稳定增长、`fence_timeout == 0`、无花屏；把 `set_screen_info` 改成 1920×1080@60
后物理屏不受影响。

**P2 Sunshine 采集打通（零代码那版）**
容器内装 Sunshine（aarch64 rpm 或源码编），`WAYLAND_DISPLAY` 指到 KWin，看它是否落到
`kwingrab`。
验收：Moonlight 连上看到桌面；`sunshine.log` 里出现 kwingrab/PipeWire 节点，没有 portal 调用。
**若失败**（anland 后端输出不可被 screencast 抓）→ 走 C：sink 自己发 PipeWire 流。

**P3 编码**
先 x264 跑通闭环（`-encoder software`），记录 CPU/延迟基线；再按 §4.3 接 Venus V4L2。
验收：`top` 里 x264 线程消失、`/sys/kernel/debug/…` 或 `v4l2-ctl` 能看到 venus 会话在跑；
1080p60 端到端延迟 < 40ms。

**P4 输入与体验**
Sunshine 注入输入需要 `/dev/uinput`（→ `--hw-access`）。验收：Moonlight 里鼠标键盘能操作
Plasma；关掉 Moonlight 后桌面继续跑。

---

## 8. 风险清单（按会卡住的概率排序）

1. **KGSL 能否把容器分配的 dma-buf 当渲染目标**（§4.1）。这是 P1 的生死点。反方向已被 App
   路径证明，正向未验。若 linear dma_heap 不行 → gbm/`--hw-access` → 最后才考虑「让 Android
   侧分配、经 socket 递给容器」（即把 sink 放 Android 侧，路线 D 顺带解决）。
2. **Venus 编码器对 buffer 的要求**：venus 通常要求 NV12 + 特定 stride/height 对齐，且可能只
   接受它自己 `VIDIOC_CREATE_BUFS` 出来的缓冲。`V4L2_MEMORY_DMABUF` 零拷贝能否被接受要实测；
   不行就用 ffmpeg 的 `h264_v4l2m2m`（内部自己管缓冲，代价是一次 CPU 上传）。
3. **KWin screencast 在 anland 后端上是否可用**（P2）。不可用不影响主链路，只影响「采集零代码」
   这条捷径。
4. **broker 的 `uid == 0` 检查**：容器内 sink 要当 consumer 必须宿主 uid 为 0。特权容器默认不
   做 userns 映射，**推断**成立；若被拒 → sink 放 Android 侧（路线 D）或改 broker（不建议，
   会破坏 Droidspaces 的安全模型）。
5. **握手 fd 数**：内嵌 broker 要求恰好 5 个（上游接受 ≥4）。sink 要按实际 daemon 对齐。
6. **单 consumer 单 producer**：想让 WebRTC 与 Sunshine 并存，必须在 sink 内部 tee，不能开两个
   消费端。
7. **Sunshine 的 `display_t` 语义**：它习惯从 KMS 枚举显示器。走 kwingrab 时它枚举的是 KWin 的
   输出，anland 后端的输出必须如实上报尺寸/刷新率，否则 Moonlight 端分辨率与触控映射会错。
8. **音频**：Sunshine 有自己的音频采集；容器内要有可用的 PulseAudio/PipeWire（Droidspaces 的
   PulseAudio 桥是给 Termux 的，anland 路径下建议容器内自建）。
9. **HDR/10bit**：现有 WebRTC 路径跳过 10bit；Sunshine 侧要把 `buf_info.format` 映射到 DRM fourcc。
10. **全部未上机**。以上为源码阅读 + 官方文档，不含任何实测数据。

---

## 9. 明确不要做的

- **vkms**：Android 内核不带，要自编译内核；`kmsgrab` 还要真 CRTC/plane。anland 后端已经解决了
  同一问题，没有理由走这条。
- **把 Sunshine 移植到 bionic**：依赖链（boost/openssl/ffmpeg/pipewire）过长，且官方没有 Android 构建。
- **改 anland 的 wire 协议**：`common/protocol.h` 与 `libdisplay_producer/anland_device.h` 一个字节
  都不需要动，sink 只是又一个 consumer。
- **在 `--gpu` 模式下指望 `/dev/uinput`**：它不在镜像表里。

---

## 10. 参考

- 内部机理与源码定位：[`droidspaces-gpu-and-anland.md`](droidspaces-gpu-and-anland.md)
- `ravindu644/Droidspaces-OSS`：`src/hw/gpu.c`、`src/android/anland/{anland,display_daemon}.c`、
  `Documentation/{Anland,Graphics-and-Audio}.md`
- `SuperTurtleDev/anland`：`libdisplay_consumer/display_consumer.{c,h}`、
  `producers/kde/anland_backend/src/backends/anland/*`、`producers/kde/ubuntu2604_v5/startup.sh`
- `LizardByte/Sunshine`：`src/platform/linux/{kwingrab,pipewire,wlgrab,vaapi,vulkan_encode}.cpp`、
  `src/platform/common.h`（`mem_type_e` / `display_t`）
- `lfdevs/mesa-for-android-container`（容器内 Mesa）、`Goldzxcbug/Droidspaces-rootfs-Desktop-builder`
  （现成 anland+Plasma 的 rootfs）

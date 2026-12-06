# Droidspaces 的 GPU 通路与 anland 集成：源码级核对

> 核对对象：`ravindu644/Droidspaces-OSS` v7.3.0，commit `7bf4efab`
> （`git clone --depth 1`，2026-12-06）。文中 `path:line` 均指向该提交。
> 每条断言的来源都写出来了，便于复核；带 **推断** 的条目未上机验证。
>
> 本文只讲「容器怎么拿到 GPU」和「anland 的 producer/consumer 到底怎么对接」。
> 基于这些结论的虚拟屏 + Sunshine 设计见
> [`droidspaces-virtual-display-sunshine.md`](droidspaces-virtual-display-sunshine.md)。

---

## 1. GPU 设备节点：镜像什么、不镜像什么

核心文件 `src/hw/gpu.c`。两种模式，语义完全不同：

| 模式 | `/dev` 是什么 | 内容 |
|---|---|---|
| `--gpu`（GPU Access） | 容器私有 tmpfs，`mknod` 逐个建 | 只镜像**固定表**里的节点；`/dev/video*` 只保留硬件编解码节点 |
| `--hw-access`（Hardware Access） | 宿主 devtmpfs 原样 | 全量设备（含 `card*`、`uinput`、摄像头……），表只用来补 devtmpfs 缺的节点 |

扫描目录表（`gpu.c:38` `gpu_scan_dirs`）原文：

```
/dev/dri      → renderD*        /dev/nvidia*    /dev/video*
/dev/nvidia-caps   /dev/mali*   /dev/kgsl*      /dev/dma_heap
```

静态节点表（`gpu.c:47` `gpu_static_devices`）要点：`binder/vndbinder/hwbinder`、`ion`、`ashmem`、
`mali`、`genlock`、`kfd`、PowerVR、一长串 Tegra、`dxg`、`sw_sync`。

**为什么 `--gpu` 只要 render 节点**（`gpu.c:7` 文件头注释原文）：

> That table only carries render nodes (/dev/dri/renderD\*), because render nodes let several
> processes share the GPU while card nodes need DRM master.

对我们的直接含义：容器里**没有 `/dev/dri/card0`**（`--gpu` 模式下）。所以任何需要 KMS/主控的
东西（Sunshine 的 `kmsgrab`、DRM master、vkms 幻想）在 `--gpu` 下都不成立。反过来，只要
EGL/GL 能挂到 `renderD128`，合成器就能跑——这正是 anland 后端的前提（见 §3）。

节点创建方式（`mirror_gpu_node`，`gpu.c:97`）：`stat()` 宿主节点 → 必须是字符设备 →
`mknod` 复制 `st_rdev` → `chown root:DS_GPU_UNIFIED_GID` + `chmod 0660`。两个特例：
- `/dev/binder` 在 Android 12+ 是 binderfs 符号链接，`mknod` 出来的设备号会 `ENXIO` →
  改为 `bind_mount` 宿主的真实节点（`gpu.c:112`）。
- `--hw-access` 时 `/dev` 是 devtmpfs 单例，节点先建在 staging tmpfs 再 bind 覆盖，从不写单例。

**权限结论**：容器里的非 root 用户要开 GPU，必须加入 `droidspaces-gpu` 组
（文档 `Documentation/Graphics-and-Audio.md` 明写 `usermod -aG droidspaces-gpu <user>`）。

### 1.1 `/dev/video*` 的探测逻辑（对我们很关键）

`--gpu` 在 Android 上**不是无脑镜像** `/dev/video*`：`do_mirror_gpu_dir()`（`gpu.c:214`）会对每个
节点 `VIDIOC_QUERYCAP`，只保留 V4L2 **M2M**（memory-to-memory）编解码节点（`is_v4l2_codec()`，
`gpu.c:172`）。注释给的理由是 ffmpeg 的 `v4l2m2m` 和 Jellyfin 会枚举**每一个** `/dev/video*`，
三星 S10 那 60 个摄像头 ISP 节点会把枚举卡死。还会跳过 `/sys/class/video4linux/*/name` 含
`secure` 的节点（Exynos 安全 MFC，喂普通内存会 SysMMU fault 直接把机器搞崩）。

> **这条是我们最重要的可利用面**：Droidspaces 已经在**为容器里的 ffmpeg v4l2m2m 铺路**——
> 说明「容器内用厂商硬件编解码器」是他们明确支持并调过的场景。
> 那 `/dev/video33`（Qualcomm venus 编码器）在 `--gpu` 下就是可用的硬件 H.264/H.265 编码器，
> 不需要 MediaCodec、不需要 bionic。细节与用法见设计稿 §4.2。

---

## 2. Mesa 与「GPU 调用」的真相

容器里的 GL 不经过 DRM：靠 `lfdevs/mesa-for-android-container` 的 Mesa 构建（freedreno +
turnip），环境变量由 anland 的 `startup.sh` 直接给出（`producers/kde/ubuntu2604_v5/startup.sh`）：

```sh
export ANLAND_DRM_DEVICE=/dev/dri/renderD128
export MESA_LOADER_DRIVER_OVERRIDE=kgsl GALLIUM_DRIVER=kgsl FD_FORCE_KGSL=1
export ANLAND_SKIP_IMPLICIT_SYNC_WAIT=1
```

即 **freedreno Gallium 直接和 `/dev/kgsl-3d0` 说话**，Vulkan 走 turnip（同样 KGSL 后端）。
没有模拟、没有 virgl 中转（virgl 是另一条路，`src/android/virgl.c`，给非高通 GPU 用）。
所以「GPU 调用」= 宿主真 GPU，帧在 GPU 显存里从合成器一路到消费者，CPU 不参与像素。

---

## 3. anland 的三角色：daemon / producer / consumer

### 3.1 Droidspaces 内嵌 broker（`src/android/anland/`）

`anland.c` 做四件事（文件头注释 + 代码）：

1. 每容器一个宿主侧 socket：`<workspace>/Net/anland-<uuid>.sock`（`anland.c:139`）；
2. `ds_spawn_daemon` fork 常驻进程跑 `libdisplay_daemon` 的 epoll 循环；
3. pid/路径记到 Pids 目录，扩展名刻意用 `.apid`/`.asock`（**不能用 `.pid`**：所有 Pids 扫描器
   会把 `<x>.pid` 当成名为 x 的容器，`anland.c:31` 注释写了这个坑）；
4. post-pivot 把 socket bind-mount 到容器的 **`/run/display.sock`**（`anland.c:190`
   `ds_setup_anland_socket`），宿主侧 `chmod 0666`。

daemon 本身只做转发（`display_daemon.c`）：单线程 epoll，`ctx->consumer` / `ctx->producer`
各一个实例。

### 3.2 鉴权（决定了「能不能不用 App」）

`display_daemon.c:96` / `:106` 两条，都是 `SO_PEERCRED`：

| 角色 | 条件 | 原文理由 |
|---|---|---|
| consumer（发 `CTRL_MSG_CONSUMER_HELLO`） | `cred.uid == 0` | App 通过 su helper 递完 fd 就退出，只能校验 uid，查不了 pid |
| producer（发 `CTRL_MSG_PRODUCER_HELLO`） | `/proc/<pid>/ns/pid` 与 daemon 的**不同** | 必须来自容器内部 |

**推断**：所以一个跑在容器里、以 root 身份连 `/run/display.sock` 的进程**可以**当 consumer
（特权容器不做 userns 映射，容器 root 的宿主 uid 就是 0）。这条路若成立，就完全不需要
anland App。**未上机验证**，验证方法是看 daemon 日志里有没有 `consumer connected`。

### 3.3 握手与 fd 语义

`protocol.h`（36 行，被 cut 到只剩控制通道）：

```
CTRL 1 CONSUMER_HELLO   2 PRODUCER_HELLO   7 SCREEN_INFO   8 REJECT
CTRL 9 PICKUP_FDS      10 FDS_READY
DATA 100 BUF_READY     101 REFRESH_DONE   102 INPUT_EVENT  103 OUTPUT_EVENT
DATA 104 INPUT_EXTEND_FDS              200 BUFS_READY
```

consumer 的 hello **必须恰好带 5 个 fd**（`MAX_FDS 5`，`display_daemon.c:31`，顺序
`{buf_ready, fence, data, shm, audio}`），少一个就 `deposit()` 丢包（`:281`）。
producer 连上后等 `SCREEN_INFO`，再发 `PICKUP_FDS`，daemon 用 `ds_send_fds` 把 5 个 fd 转过去；
之后 producer/consumer **直接在 `data` 那个 socketpair 上互发**，daemon 不再碰。

> 上游与内嵌版的差异已在旧稿记录过：上游接受 `nfds >= MAX_FDS-1`(=4)，Droidspaces 要求
> `==5`。**要按实际连的那个 daemon 对齐**。

### 3.4 谁分配缓冲区 —— 这次定死了：**consumer**

旧稿这里写反了（当时只有协议没有实现）。源码依据：

- consumer 侧 `libdisplay_consumer/display_consumer.c:348` `send_buffers()`：把
  `ctx->stored_fds` 用 `DATA_MSG_BUFS_READY` + SCM_RIGHTS 发给 producer，再跟一段
  `struct buf_info` 数组。`push_dmabufs(ctx, fds, infos, count)` 就是「我提供这些帧缓冲」。
- producer 侧 `libdisplay_producer/anland_de_backend.h`：
  `anland_de_backend_get_target()` 返回「the buffer the DE should render into next, as published
  by the presentation backend」，`buffer_fd(index)` 是「dup'ed dmabuf fd for buffer slot」。
- 而且注释明确：`the mapping from a slot to a real buffer handle (PRIME fd, GBM buffer,
  drmModeGetFB2) is the presentation backend's business`。

**所以**：consumer 自己 `alloc` dma-buf（App 用 `AHardwareBuffer`；容器里可用
`/dev/dma_heap/*` 或 gbm）→ 交给 producer → 合成器**直接渲染进消费者的缓冲**（全 GPU）→
`select_dmabuf(idx)`（把 idx 写进共享 memfd，`memfd_create("buf_select")`，`:101`）→
`wait_render_done()` 拿回 render fence → `refresh_done()` 归还。

这一条把「缓冲区长什么样」的**全部决定权交给了消费端**：格式、modifier、数量、分辨率、刷新率
（`set_screen_info`）都是消费端说了算。这就是虚拟屏的地基。

---

## 4. KWin 的 `anland` 平台后端 —— 虚拟屏其实已经存在

这是本次最重要的发现，旧稿漏了：anland 不是「打补丁让 KWin 输出到某处」，而是**给 KWin 加了
一个独立的 platform backend**。

- `producers/kde/ubuntu2604_v5/kwin.patch` 只有 185 行，第一个改动就是
  `src/backends/CMakeLists.txt`：`+add_subdirectory(anland)`。
- 完整后端源码在 `producers/kde/anland_backend/src/backends/anland/`：
  `anland_backend.cpp/h`、`anland_egl_backend.cpp/h`、`anland_output.cpp/h`、`anland_color.cpp`、
  `anland_input.cpp`、`anland_text_input.cpp`、`anland_hdr_gain.h`。
- EGL 用的是 **surfaceless**（`anland_egl_backend.cpp:551`）：
  `eglGetPlatformDisplayEXT(EGL_PLATFORM_SURFACELESS_MESA, EGL_DEFAULT_DISPLAY, nullptr)`。
- 启动方式（`startup.sh`）：`kwin_wayland --anland`，socket 从 `--anland` 参数或 `$ANLAND_SOCKET`
  取，缺省探测 `/run/display.sock`（`anland_backend.cpp:60` `resolveSocketPath`）。

**结论**：`kwin_wayland --anland` 这句话里没有任何 DRM/KMS/Surface —— 它借 `anland_device`
这个「DRM-like 虚拟设备层」造输出，渲染目标就是 consumer 给的 dma-buf。**这本身就是一个
headless 虚拟显示**：不需要 vkms，不需要真机亮屏，不需要 anland App 上屏。
缺的只有一个 consumer 来提供缓冲并收帧。

（顺带否掉旧稿方案 C：vkms 完全不必碰。也否掉「必须换 wlroots 合成器才有 headless」的假设。）

---

## 5. 与本项目（anland-webrtc）的关系

现有 App 路径 = `native_consumer.c` 里 `ANativeWindow_fromSurface` → `dequeueBuffer` →
渲染 → `queueBuffer`，buffer 来自 SurfaceFlinger 的 BufferQueue；我们的 `webrtc_tap.c` 在
`queueBuffer` **之前**把同一块 dma-buf 抓走编码。也就是说：

- 本项目已经证明了「consumer 侧的 dma-buf 可以被任意下游消费（EGL 导入 → 编码）」；
- 差的那一步只是「consumer 不必是带 Surface 的 Android App」；
- 换成容器内 consumer 后，**App/屏幕/前台状态全部退出链路**，且合成器变成 Linux 原生
  （KWin/Plasma），编码侧换成 Sunshine 或继续用容器外的东西——见设计稿的路线对比。

---

## 6. 复核用命令

```bash
git clone --depth 1 https://github.com/ravindu644/Droidspaces-OSS.git && cd Droidspaces-OSS
sed -n '30,60p;97,140p;214,240p' src/hw/gpu.c           # 节点表 / mknod / video 探测
cat src/android/anland/protocol.h                        # 控制通道消息号
sed -n '90,120p;270,300p' src/android/anland/display_daemon.c   # 两条鉴权 / deposit
sed -n '180,201p' src/android/anland/anland.c            # /run/display.sock bind mount
sed -n '330,370p' libdisplay_consumer/display_consumer.c # BUFS_READY（谁给缓冲）
cat producers/kde/ubuntu2604_v5/startup.sh               # --anland 与 kgsl 环境
sed -n '540,560p' producers/kde/anland_backend/src/backends/anland/anland_egl_backend.cpp
```

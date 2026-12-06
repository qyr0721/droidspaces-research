# droidspaces-research

Droidspaces 的 GPU / anland 显示机理，以及"虚拟屏 + Sunshine 硬件编码串流"的方案调研。

这是**独立于 `anland-webrtc` 的另一个方向**：那边改的是 Android 上的 anland 消费端
（App 内 WebRTC 推流），这里研究的是**容器内的 Linux 桌面自己出画面、由 Sunshine
抓取**。两者都绕不开同一套 anland producer/consumer 契约，但产物不重叠，所以分仓。

## 目录

| 文件 | 内容 |
|---|---|
| [`docs/droidspaces-gpu-and-anland.md`](docs/droidspaces-gpu-and-anland.md) | Droidspaces v7.3.0 源码级核对：GPU 节点如何进容器、freedreno/kgsl 怎么直达、anland broker 的鉴权与缓冲区归属。每条结论带 `path:line` 与复核命令 |
| [`docs/droidspaces-virtual-display-sunshine.md`](docs/droidspaces-virtual-display-sunshine.md) | 虚拟屏 + Sunshine 方案：A/B/C/D 四条路线对比、Droidspaces 配置处方、P0–P4 验收、10 条风险 |
| [`tools/probe-device.sh`](tools/probe-device.sh) | 设备能力探测（GPU 节点、MediaCodec 编码器、`VK_KHR_video_encode_*`、anland socket），决定走哪条编码路线 |

## 三句话结论

1. **虚拟屏不用自己造**：`kwin_wayland --anland` 是 KWin 的一个独立平台后端插件
   （`producers/kde/anland_backend/`，surfaceless EGL，无 DRM/KMS），天生 headless。
2. **缓冲区由 consumer 分配**：`push_dmabufs` 把 dma-buf 交给 producer 渲染，所以
   "虚拟屏长什么样"完全由消费端决定 —— 缺的只是一个 consumer。
3. **瓶颈在编码**：VAAPI 在 Adreno 不存在，Vulkan Video 推断只有解码；正路是
   Droidspaces `gpu.c` 在 `--gpu` 下镜像的 `/dev/video*`（高通即 Venus V4L2 M2M）。

## 关联

- anland 消费端 WebRTC 推流（已真机跑通）：<https://github.com/qyr0721/anland-webrtc>
- Droidspaces 上游：<https://github.com/ravindu644/Droidspaces-OSS>

## 状态

文中所有"能行"的判断**来自源码阅读，没有一条上机实测**。唯一被实测证伪/证实过的
相关事实在 `anland-webrtc` 仓库的 `docs/verification.md`：跨进程 dma-buf 的
`eglCreateImageKHR` 导入在 Adreno 830 上可行。

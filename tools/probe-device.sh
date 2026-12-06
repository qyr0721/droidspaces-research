#!/bin/sh
# 设备能力探测：决定「虚拟屏 + Sunshine」走哪条路（见
# docs/droidspaces-virtual-display-sunshine.md §6 P0）。
#
# 用法:
#   sh tools/probe-device.sh                 # 用默认 adb 设备
#   sh tools/probe-device.sh <serial>        # 指定设备
#   sh tools/probe-device.sh --container     # 额外在容器里探测（需先 adb shell 进容器）
#
# 只读，不改设备任何状态。
set -u
SERIAL=""
CONTAINER=0
for a in "$@"; do
    case "$a" in
        --container) CONTAINER=1 ;;
        *) SERIAL="-s $a" ;;
    esac
done

sh_() { adb $SERIAL shell "$@" 2>/dev/null; }

echo "===== 1. 设备与 GPU ====="
sh_ "getprop ro.product.model; getprop ro.board.platform; getprop ro.hardware; getprop ro.build.version.release"
sh_ "cat /sys/class/kgsl/kgsl-3d0/gpu_model 2>/dev/null || cat /sys/class/kgsl/kgsl-3d0/devfreq/cur_freq 2>/dev/null"

echo
echo "===== 2. 设备节点（Droidspaces --gpu 模式需要的都在表里） ====="
sh_ "ls -l /dev/kgsl-3d0 /dev/dri/ /dev/dma_heap/ 2>&1 | head -20"
echo "--- /dev/video* (硬件编解码) ---"
sh_ "ls /dev/video* 2>&1 | head"

echo
echo "===== 3. MediaCodec 编码器（Android 上唯一保证存在的硬编路径） ====="
sh_ "dumpsys media.codec 2>/dev/null | grep -E 'c2\.[a-z.]+\.(avc|hevc|h264|h265).*encoder|OMX.*(avc|hevc).*enc' | head -12"
echo "--- 若为空，退回 <codec-list> ---"
sh_ "dumpsys media.codec 2>/dev/null | grep -iE 'encoder' | head -8"

echo
echo "===== 4. Droidspaces / anland 现场 ====="
sh_ "ls -l /data/local/tmp/display_daemon.sock 2>&1"
sh_ "ps -A 2>/dev/null | grep -iE 'droidspaces|display_daemon|anland' | head -8"
echo "--- 容器 workspace / socket ---"
sh_ "ls -l /data/local/tmp/droidspaces/Net/*.asock 2>/dev/null | head -5"

echo
echo "===== 5. Vulkan Video encode（决定能不能零拷贝走 Sunshine 现成编码器） ====="
echo "在容器里跑（需 droidspaces 容器 + vulkan-tools）:"
cat <<'TIP'
  vulkaninfo --summary | grep -iE "GPU|driver"
  vulkaninfo 2>/dev/null | grep -oiE "VK_KHR_video_encode_[a-z0-9]+|VK_KHR_video_queue|VK_EXT_image_drm_format_modifier" | sort -u
  # 或更直接：
  vulkaninfo --json 2>/dev/null | grep -o "VK_KHR_video_encode[a-z0-9_]*" | sort -u
TIP

if [ "$CONTAINER" -eq 1 ]; then
    echo "--- 当前 shell 内的 Vulkan 探测 ---"
    if command -v vulkaninfo >/dev/null 2>&1; then
        vulkaninfo --summary 2>/dev/null | grep -iE "deviceName|driverName|apiVersion" | head -6
        echo "--- video encode 扩展 ---"
        vulkaninfo 2>/dev/null | grep -oiE "VK_KHR_video_encode_[a-z0-9]+" | sort -u
    else
        echo "vulkaninfo 未安装（apt/dnf/pacman 装 vulkan-tools）"
    fi
    echo "--- Mesa / GL 实际驱动 ---"
    command -v glxinfo >/dev/null 2>&1 && glxinfo -B 2>/dev/null | grep -iE "renderer|OpenGL version|Accelerated" | head -5
    echo "--- dma_heap 可写性 ---"
    ls -l /dev/dma_heap/ 2>&1 | head -6
fi

echo
echo "===== 6. 结论怎么读 ====="
cat <<'TIP'
- §5 出现 VK_KHR_video_encode_h264/hevc  → 走 P3a：写 anlandgrab 采集后端，
  Sunshine 现成 vulkan_encode 零拷贝，不用碰编码器。
- §5 没有                              → 走 P3b：需 Android 侧 MediaCodec helper
  （bionic 编，surface 输入）+ Sunshine 外部编码器后端，工作量最大。
- §3 里能看到 c2.*.avc.encoder          → 硬件 H.264 存在（P2 的 WebRTC 路径已用它）。
- §2 缺 /dev/dma_heap 或 /dev/kgsl-3d0  → 容器的 GPU/分配器有问题，先修 Droidspaces
  的 --gpu/--hw-access 与 SELinux，再谈串流。
TIP

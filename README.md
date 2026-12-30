# FFmpegPlayer

用 Swift 和 UIKit 演示 iOS 上的三种 FFmpeg 播放方案。从逐帧显示图片，到用系统图层渲染视频，再到用 VideoToolbox 解码并同步音视频，三种实现可以在同一个首页用同一条 URL 对比。

想直接复用播放器，可以从 [FFmpegVTPlayer](FFmpegDemo/VTPlayer/FFmpegVTPlayer.swift) 和[接入示例](#在自己的页面中播放)开始。想了解 FFmpeg 的读包与解码流程，可以先读方案一。

## 三种方案怎么选

| 方案 | 视频路径 | 音频与控制 | 适合了解 |
| --- | --- | --- | --- |
| [一 · UIImageView](FFmpegDemo/FFmpegPlayerViewController.swift) | 软解 → RGBA → CGImage → UIImage | 无音频，无帧率控制 | 如何从压缩包得到一张图片 |
| [二 · AVSampleBufferDisplayLayer](FFmpegDemo/FFmpegSampleBufferPlayerViewController.swift) | 软解 → NV12 → CVPixelBuffer → CMSampleBuffer | 无音频 | 如何把视频帧和时间戳交给系统图层 |
| [三 · VTPlayer](FFmpegDemo/FFmpegVTPlayerViewController.swift) | H.264 / HEVC 优先用 VideoToolbox，另有软解路径 | 音视频同步、暂停、拖动预览、重播、重试 | 如何在独立内核中协调解码、缓冲与播放 |

## 快速运行

1. 用 Xcode 打开 [FFmpegDemo.xcodeproj](FFmpegDemo.xcodeproj)，选择 `FFmpegDemo` scheme。
2. 选择 **iOS 18.6 或更高版本的 arm64 真机**。在 Signing & Capabilities 中选择自己的开发团队，必要时更换 Bundle Identifier。
3. 运行后，在[首页](FFmpegDemo/ViewController.swift)保留默认的 HLS 测试地址，或输入可访问的视频 URL。点击第三个橙色按钮体验音视频同步播放。
4. 用已知时长的点播视频测试拖动。暂停后拖动进度条，松手查看目标位置的预览帧，点击播放继续。

项目自带 FFmpeg 静态库，目标平台为 iOS 真机。即使 Mac 也是 arm64，运行模拟器仍需另行提供 iOS Simulator 版本的库。

### 命令行编译

在仓库根目录执行以下命令可验证编译和链接，无需真机签名。将 `Debug` 换成 `Release` 可验证发布配置。

```sh
xcodebuild -project FFmpegDemo.xcodeproj \
  -scheme FFmpegDemo \
  -configuration Debug \
  -destination 'generic/platform=iOS' \
  CODE_SIGNING_ALLOWED=NO build
```

此项目使用 Swift 5 语言模式，已用 Xcode 27.3 验证 Debug 和 Release 构建。

## 在自己的页面中播放

如果只需要现成的控件，按[首页的调用方式](FFmpegDemo/ViewController.swift)创建 `FFmpegVTPlayerViewController`，设置 `urlString` 后展示页面即可。

如果需要自定义 UI，在同一应用目标中持有一个 `FFmpegVTPlayer`。把它的显示层挂到页面上，在布局变化时更新尺寸。以下示例在页面出现时打开视频，离开时停止播放。

```swift
import UIKit
import AVFoundation

final class VideoPage: UIViewController {
    private let player = FFmpegVTPlayer()

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black
        player.displayLayer.videoGravity = .resizeAspect
        view.layer.addSublayer(player.displayLayer)

        player.onStateChanged = { state in
            print("播放状态", state)
        }
        player.onProgress = { position, duration in
            print("当前秒数", position, "总秒数", duration)
        }
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        player.displayLayer.frame = view.bounds
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        player.open("https://test-streams.mux.dev/x36xhzz/x36xhzz.m3u8")
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        player.stop()
    }
}
```

### 播放控制与状态

`FFmpegVTPlayer` 使用 `@MainActor`。在主线程调用接口，状态和进度回调也在主线程执行。回调中需要访问页面时，使用 `[weak self]` 避免循环引用。

| 接口 | 行为 |
| --- | --- |
| `open(_:)` | 接受 URL 字符串，停止旧任务，打开新来源并自动播放 |
| `pause()` / `play()` | 暂停或继续。已播放结束的点播视频调用 `play()` 会从头重播 |
| `seek(to:)` | 以秒为单位跳转，范围限制在 0 到总时长。总时长未知时忽略请求 |
| `retry()` | 打开失败时重新打开原地址，读包失败时请求重连 |
| `stop()` | 清空画面、停止进度回调并通知后台任务退出。再次播放需调用 `open(_:)` |
| `state` / `isPaused` | 分别表示当前播放阶段和用户的暂停意图。暂停拖动时可同时处于 `.seeking` 和 `isPaused == true` |
| `onStateChanged` | 状态变化时回调，可用于切换按钮和加载提示 |
| `onProgress` | 返回当前位置和总时长，单位为秒。常规刷新间隔为 0.25 秒，总时长为 0 表示未知 |

界面可以按以下状态显示操作：

- `.idle`、`.opening`、`.buffering` 分别表示空闲、打开输入和等待缓冲。
- `.playing`、`.paused`、`.seeking` 分别表示播放、暂停和跳转。拖动过程中可先更新本地时间标签，松手后再提交一次跳转。
- `.ended` 显示重播。`.openFailed` 或 `.readFailed` 显示重试，手动重连进入 `.retrying` 时禁用重复点击。

## 播放内核架构

方案三的 [ViewController](FFmpegDemo/FFmpegVTPlayerViewController.swift) 负责布局、手势和控件显示。播放内核位于 [FFmpegDemo/VTPlayer/](FFmpegDemo/VTPlayer/)，使用独立的读包、视频解码、音频解码和音频输出队列。

```mermaid
flowchart TD
    UI[FFmpegVTPlayerViewController] --> Player[FFmpegVTPlayer]
    Player --> Demux[FFmpegDemuxer]
    Input[FFmpegInput] -->|压缩包| Demux
    Demux --> VQ[视频 PacketRing]
    Demux --> AQ[音频 PacketRing]
    VQ --> VD[FFmpegVideoDecoder]
    AQ --> AD[FFmpegAudioDecoder]
    AD --> PCM[PCMBuffer] --> Out[AudioOutput] --> Audio[AudioQueue]
    Audio -. 设备采样时间 .-> Out
    Out -. 音频播放位置 .-> Clock[VideoClock]
    VD -->|视频帧| Render[VideoRenderer] --> Layer[AVSampleBufferDisplayLayer]
    Clock -. 等待或丢帧 .-> VD
```

| 模块 | 职责 |
| --- | --- |
| [FFmpegVTPlayer](FFmpegDemo/VTPlayer/FFmpegVTPlayer.swift) | 暴露控制接口、管理音频会话、向页面发布状态和进度 |
| [FFmpegInput](FFmpegDemo/VTPlayer/FFmpegInput.swift) · [FFmpegDemuxer](FFmpegDemo/VTPlayer/FFmpegDemuxer.swift) | 打开输入、选流、分发压缩包、处理跳转和重连 |
| [Playback](FFmpegDemo/VTPlayer/Playback.swift) · [PlaybackBuffers](FFmpegDemo/VTPlayer/PlaybackBuffers.swift) | 管理单次播放时间线、线程等待与唤醒、压缩包和 PCM 环形缓冲区 |
| [FrameDecoder](FFmpegDemo/VTPlayer/FrameDecoder.swift) | 封装 FFmpeg 收发包、遇到 EAGAIN 后重送、到达末尾时排出延迟帧 |
| [FFmpegVideoDecoder](FFmpegDemo/VTPlayer/FFmpegVideoDecoder.swift) · [VideoRenderer](FFmpegDemo/VTPlayer/VideoRenderer.swift) | 获取硬解像素缓冲区，或将软解帧转为 NV12，再组装样本并送显 |
| [FFmpegAudioDecoder](FFmpegDemo/VTPlayer/FFmpegAudioDecoder.swift) · [AudioOutput](FFmpegDemo/VTPlayer/AudioOutput.swift) | 重采样为 44.1 kHz 双声道 S16 PCM，提交到 AudioQueue 并读取实际播放位置 |
| [VideoClock](FFmpegDemo/VTPlayer/VideoClock.swift) | 比较视频时间戳和音频时钟，决定等待、送显或丢帧 |

## 关键实现

### 视频解码与渲染

H.264 和 HEVC 解码优先请求 VideoToolbox。硬解帧直接提供 `CVPixelBuffer`，软解帧则通过 `sws_scale` 转成 NV12。硬解是否可用取决于设备、编码参数和 FFmpeg 构建。软解路径会复用像素缓冲池，按各平面的实际行跨度写入数据。

### 音视频同步

音频输出记录每段 PCM 的媒体时间戳和对应的设备采样位置，再用 `AudioQueueGetCurrentTime` 计算播放进度。这样，已提交但尚未播放的缓冲数据不会提前推进主时钟。

视频超前时分段等待，落后时根据帧时长决定是否丢帧。没有音轨、音轨已结束或音频时钟停滞时，视频改用单调时钟控制节奏。

### 跳转与重播

读包队列串行执行 `av_read_frame` 和 `av_seek_frame`。拖动时可通过 `AVIOInterruptCB` 请求中断阻塞的读包。跳转成功后，播放器取消旧时间线，从目标之前的关键帧开始解码，跳过目标时间之前的视频帧并裁剪音频。

暂停时，预览帧提交给渲染器后仍保持暂停。读到文件末尾时，解码器排出剩余帧，读包任务保留输入并等待新的跳转或停止请求。因此即使已预读到末尾，仍能向前拖动。

### 缓冲与内存

| 场景 | 当前目标缓冲时长 |
| --- | ---: |
| 首次播放 | 0.5 秒 |
| 跳转后 | 0.3 秒 |
| 播放中再次缓冲 | 1.5 秒 |

时长按包的持续时间估算，缺失时使用帧率或默认值。任一队列达到目标或容量阈值即可放行，暂停预览和文件末尾也可提前放行。这些数值是缓冲目标，不代表实际起播耗时。

音视频各有一个环形队列。单个队列达到 300 个包、32 MiB 或约 10 秒中的任一阈值时，读包端等待解码端腾出空间。PCM 使用独立的 256 KiB 环形缓冲区，按时间戳连续性分段。

### HLS 与网络恢复

- 普通 HLS 主播放列表优先选择标称带宽最低的子列表。检测到独立音轨时，保留主列表交给 FFmpeg 处理，避免丢失音轨关联。当前未实现播放中的自适应码率切换。
- 非正常读包错误会触发退避重试，连续失败从第 3 次起尝试重新打开输入。对已知时长的点播源，重连时尝试恢复原位置。持续失败后可手动重试。

## 依赖与后续方向

[FFmpeg-iOS](FFmpegDemo/FFmpeg-iOS/) 包含头文件和静态库，[版本头文件](FFmpegDemo/FFmpeg-iOS/include/libavutil/ffversion.h) 标记为 `n5.1.8`。Swift 通过[桥接头文件](FFmpegDemo/FFmpegDemo-Bridging-Header.h)使用 `libavformat`、`libavcodec`、`libavutil`、`libswscale` 和 `libswresample`。

后续可补充音频中断与耳机切换处理、HLS 自适应码率，以及覆盖连续跳转、弱网重连和长时间播放的真机回归测试。

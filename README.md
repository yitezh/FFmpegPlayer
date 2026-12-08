# FFmpegPlayer

演示 FFmpeg 在 iOS 项目中的集成与使用，包含三种不同的视频播放方案。

## 项目结构

```
FFmpegDemo/
├── ViewController.swift                          # 主界面，输入 URL 选择播放方式
├── FFmpegPlayerViewController.swift              # 方案一：FFmpeg + UIImageView
├── FFmpegSampleBufferPlayerViewController.swift  # 方案二：FFmpeg + AVSampleBufferDisplayLayer
├── FFmpegVTPlayerViewController.swift            # 方案三：FFmpeg + VideoToolbox 硬解 + 音频播放
├── FFmpegDemo-Bridging-Header.h                  # Bridging Header
└── FFmpeg-iOS/                                   # FFmpeg 静态库及头文件
    ├── include/                                  # libavcodec, libavformat, libavutil, libswscale, libswresample
    └── lib/                                      # .a 静态库
```

## 三种播放方案

### 方案一：FFmpeg + UIImageView

`FFmpegPlayerViewController`

- FFmpeg 软解码 → `sws_scale` 转 RGBA → `CGImage` → `UIImage` → `UIImageView` 显示
- 实现最简单，适合学习 FFmpeg 基本流程
- 缺点：性能差，视频大时容易 OOM，无帧率控制，无音频

### 方案二：FFmpeg + AVSampleBufferDisplayLayer

`FFmpegSampleBufferPlayerViewController`

- FFmpeg 软解码 → `sws_scale` 转 NV12 → `CVPixelBuffer` → `CMSampleBuffer` → `AVSampleBufferDisplayLayer` 渲染
- 利用系统渲染管线，性能优于方案一
- 缺点：仍为软解码，无音频

### 方案三：FFmpeg + VideoToolbox + 音视频同步

`FFmpegVTPlayerViewController`

- VideoToolbox 硬件解码（H.264/H.265），不支持时自动回退软解
- `libswresample` 音频重采样 → `AudioQueue` 播放
- 音频主时钟同步，视频帧根据音频播放进度控制显示时机
- 三线程架构：demux 线程 / 视频解码线程 / 音频解码线程
- HLS 自动解析 master playlist，选最低码率 variant（避免 FFmpeg 同时下载所有码率）
- 预缓冲 + 缓冲状态机，网络不稳定时自动暂停等待数据（音画同停同播）

#### 播放控制

- 播放 / 暂停按钮
- 进度条可拖动 seek：拖动时只更新时间，松手后跳到对应位置继续播放
  - seek 请求由 demux 线程执行（`av_seek_frame` + `AVSEEK_FLAG_BACKWARD`），避免与阻塞中的 `av_read_frame` 并发操作同一个 `AVFormatContext`
  - 跳转时逐级清理旧时间线：packet 队列 → PCM 缓冲 → 解码器 `avcodec_flush_buffers` → `AVSampleBufferDisplayLayer`
  - 暂停状态下 seek 会先解出一帧预览画面，再回到暂停
- demux 读包失败自动退避重连，重新打开输入并跳回原播放位置；重连时校验 `codecpar`，参数变化则重建解码器，连续失败超过 5 次结束播放

#### 关键实现

- **队列策略**：`PacketQueue` 容量上限 300，出队用 head 索引递进 + 批量压缩（均摊 O(1)）；视频队列满时阻塞背压（视频包不能丢，否则 H.264 参考帧缺失、只能解出关键帧），音频队列满时丢弃最旧包（音频解码会被 PCM 背压卡住，阻塞生产者会形成循环等待死锁）
- **同步与追帧**：视频超前音频时按 50ms 分片等待并实时重读时钟；落后超过 50ms 丢帧追赶；时钟基准异常（落后超过 1s）时重建音频时钟
- **音频时钟**：AudioQueue 回调按实际消费的采样数推进 `audioPTSSec`，并用墙钟插值；时钟建立时扣除 PCM 缓冲区中尚未播完的时长，避免暂停/缓冲后时钟超前
- **可中断 I/O**：为 `AVFormatContext` 安装 `AVIOInterruptCB`，停止播放或重连时能立即打断阻塞的网络读包
- **诊断日志**：统一格式 `[VT #序号 +毫秒][tag] message`，覆盖 seek、flush 标记、逐帧去向、音频时钟、渲染层状态、缓冲切换和 2 秒心跳状态

## 依赖

- FFmpeg 静态库（已包含在 `FFmpeg-iOS/` 目录）
  - libavformat
  - libavcodec
  - libavutil
  - libswscale
  - libswresample

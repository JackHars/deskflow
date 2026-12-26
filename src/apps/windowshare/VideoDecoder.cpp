/*
 * SPDX-FileCopyrightText: (C) 2026 Deskflow Contributors
 * SPDX-License-Identifier: GPL-2.0-only WITH LicenseRef-OpenSSL-Exception
 */
#include "VideoDecoder.h"
#include "CaptureSettings.h"
#include "Core.h"

#include <QFileInfo>
#include <algorithm>
#include <array>
#include <cstring>
#include <limits>
#include <mutex>
#include <utility>

extern "C"
{
#include <libavcodec/avcodec.h>
#include <libavutil/error.h>
#include <libavutil/hwcontext.h>
#include <libavutil/pixdesc.h>
#include <libswscale/swscale.h>
}

namespace deskflow::windowshare {
namespace {
constexpr std::int64_t maxDecodedPixels = 64 * 1024 * 1024;

// One UHD image fits in the cache. Counting the currently displayed frame
// against that allowance would force another 32 MiB allocation every other
// frame. Return storage only after the last QImage reference goes away, on
// whichever thread releases it. A new geometry or reset retires the pool.
class ConversionPool final : public std::enable_shared_from_this<ConversionPool>
{
public:
  explicit ConversionPool(QSize size) : size(size)
  {
    const auto bytes = std::int64_t(size.width()) * size.height() * 4;
    m_capacity = std::min(m_idle.size(), std::size_t(convertedImageBudget / bytes));
  }
  const QSize size;

  QImage acquire(bool &reused)
  {
    reused = false;
    if (!m_capacity)
      return QImage(size, QImage::Format_RGB32);
    std::unique_ptr<Buffer> buffer;
    {
      std::lock_guard lock(m_mutex);
      if (m_count)
        buffer = std::move(m_idle[--m_count]);
    }
    if (buffer) {
      reused = true;
    } else {
      buffer = std::make_unique<Buffer>();
      buffer->pool = weak_from_this();
      buffer->storage = QImage(size, QImage::Format_RGB32);
      if (buffer->storage.isNull())
        return {};
    }
    auto &pixels = buffer->storage;
    QImage image(
        pixels.bits(), size.width(), size.height(), pixels.bytesPerLine(), pixels.format(), release, buffer.get()
    );
    if (!image.isNull())
      buffer.release(); // Owned by the QImage cleanup callback.
    return image;
  }

private:
  struct Buffer
  {
    std::weak_ptr<ConversionPool> pool;
    QImage storage;
  };
  static void release(void *data) noexcept
  {
    std::unique_ptr<Buffer> buffer(static_cast<Buffer *>(data));
    if (auto pool = buffer->pool.lock()) {
      std::lock_guard lock(pool->m_mutex);
      if (pool->m_count < pool->m_capacity)
        pool->m_idle[pool->m_count++] = std::move(buffer);
    }
  }
  std::mutex m_mutex;
  std::array<std::unique_ptr<Buffer>, 3> m_idle;
  std::size_t m_capacity = 0, m_count = 0;
};

QString ffmpegError(int error)
{
  std::array<char, AV_ERROR_MAX_STRING_SIZE> text{};
  av_strerror(error, text.data(), text.size());
  return QString::fromUtf8(text.data());
}

bool startsWithAnnexB(const QByteArray &data)
{
  const auto *bytes = reinterpret_cast<const unsigned char *>(data.constData());
  const qsizetype size = data.size();
  qsizetype header = 0;
  if (size >= 4 && bytes[0] == 0 && bytes[1] == 0 && bytes[2] == 1)
    header = 3;
  else if (size >= 5 && bytes[0] == 0 && bytes[1] == 0 && bytes[2] == 0 && bytes[3] == 1)
    header = 4;
  else
    return false;
  const unsigned type = bytes[header] & 31;
  return (bytes[header] & 128) == 0 && type >= 1 && type <= 12;
}
} // namespace

struct VideoDecoder::Impl
{
  bool preferHardware = true;
  AVCodecContext *context = nullptr;
  AVFrame *frame = nullptr;
  AVFrame *transferred = nullptr;
  AVBufferRef *transferredFrom = nullptr;
  AVPacket *packet = nullptr;
  SwsContext *scaler = nullptr;
  AVPixelFormat hardwareFormat = AV_PIX_FMT_NONE;
  QString name = QStringLiteral("software");
  std::shared_ptr<ConversionPool> convertedImages;

  ~Impl()
  {
    clear();
  }

  void clear()
  {
    convertedImages.reset();
    sws_freeContext(scaler);
    scaler = nullptr;
    av_packet_free(&packet);
    av_frame_free(&transferred);
    av_buffer_unref(&transferredFrom);
    av_frame_free(&frame);
    avcodec_free_context(&context);
    hardwareFormat = AV_PIX_FMT_NONE;
    name = QStringLiteral("software");
  }

  static AVPixelFormat selectFormat(AVCodecContext *codec, const AVPixelFormat *formats)
  {
    const auto *self = static_cast<Impl *>(codec->opaque);
    for (const AVPixelFormat *format = formats; *format != AV_PIX_FMT_NONE; ++format)
      if (*format == self->hardwareFormat)
        return *format;
    // FFmpeg can still negotiate a software format when a stream's profile is
    // unsupported by the installed GPU driver.
    for (const AVPixelFormat *format = formats; *format != AV_PIX_FMT_NONE; ++format) {
      const AVPixFmtDescriptor *descriptor = av_pix_fmt_desc_get(*format);
      if (descriptor && !(descriptor->flags & AV_PIX_FMT_FLAG_HWACCEL))
        return *format;
    }
    return AV_PIX_FMT_NONE;
  }

  void tryHardware(const AVCodec *codec, AVHWDeviceType type)
  {
    if (hardwareFormat != AV_PIX_FMT_NONE)
      return;
    for (int i = 0; const AVCodecHWConfig *config = avcodec_get_hw_config(codec, i); ++i) {
      if (config->device_type != type || !(config->methods & AV_CODEC_HW_CONFIG_METHOD_HW_DEVICE_CTX))
        continue;
      AVBufferRef *device = nullptr;
      if (av_hwdevice_ctx_create(&device, type, nullptr, nullptr, 0) < 0)
        continue;
      context->hw_device_ctx = device;
      hardwareFormat = config->pix_fmt;
      context->opaque = this;
      context->get_format = selectFormat;
      name = QString::fromUtf8(av_hwdevice_get_type_name(type));
      return;
    }
  }

  QString initialize()
  {
    const AVCodec *codec = avcodec_find_decoder(AV_CODEC_ID_H264);
    if (!codec)
      return QStringLiteral("This FFmpeg build has no H.264 decoder");
    context = avcodec_alloc_context3(codec);
    frame = av_frame_alloc();
    transferred = av_frame_alloc();
    packet = av_packet_alloc();
    if (!context || !frame || !transferred || !packet) {
      clear();
      return QStringLiteral("Could not allocate video decoder");
    }
    context->thread_count = 2;
    context->thread_type = FF_THREAD_SLICE;
    context->flags |= AV_CODEC_FLAG_LOW_DELAY;
    context->err_recognition = AV_EF_CAREFUL;
    context->max_pixels = maxDecodedPixels;
    if (preferHardware) {
#if defined(Q_OS_LINUX)
      // Avoid probing absent devices and producing misleading driver errors.
      if (QFileInfo::exists(QStringLiteral("/dev/nvidia0")))
        tryHardware(codec, AV_HWDEVICE_TYPE_CUDA);
      if (QFileInfo::exists(QStringLiteral("/dev/dri/renderD128")))
        tryHardware(codec, AV_HWDEVICE_TYPE_VAAPI);
#elif defined(Q_OS_MACOS)
      tryHardware(codec, AV_HWDEVICE_TYPE_VIDEOTOOLBOX);
#endif
    }
    const int result = avcodec_open2(context, codec, nullptr);
    if (result < 0) {
      const bool usedHardware = hardwareFormat != AV_PIX_FMT_NONE;
      clear();
      if (usedHardware) {
        preferHardware = false;
        return initialize();
      }
      return QStringLiteral("Could not open H.264 decoder: ") + ffmpegError(result);
    }
    return {};
  }

  VideoDecoder::Result drain()
  {
    VideoDecoder::Result output;
    while (true) {
      const int received = avcodec_receive_frame(context, frame);
      if (received == AVERROR(EAGAIN) || received == AVERROR_EOF)
        return output;
      if (received < 0) {
        output.error = QStringLiteral("H.264 decode failed: ") + ffmpegError(received);
        return output;
      }
      AVFrame *pixels = frame;
      const AVPixFmtDescriptor *descriptor = av_pix_fmt_desc_get(static_cast<AVPixelFormat>(frame->format));
      if (descriptor && (descriptor->flags & AV_PIX_FMT_FLAG_HWACCEL)) {
        // The transfer API accepts an already allocated destination. Retain
        // exactly one private CPU buffer for the same hardware frames context
        // and display dimensions. Holding the context reference also prevents
        // a freed context's address from falsely matching a later allocation.
        const bool reuse = transferredFrom && frame->hw_frames_ctx &&
                           transferredFrom->data == frame->hw_frames_ctx->data && transferred->width == frame->width &&
                           transferred->height == frame->height && av_frame_is_writable(transferred);
        if (!reuse) {
          av_frame_unref(transferred);
          av_buffer_unref(&transferredFrom);
        }
        const int copied = av_hwframe_transfer_data(transferred, frame, 0);
        if (copied < 0) {
          output.error = QStringLiteral("Could not retrieve GPU video frame: ") + ffmpegError(copied);
          av_frame_unref(frame);
          // A subsequent keyframe can resume in software after GPU loss.
          preferHardware = false;
          clear();
          return output;
        }
        if (!reuse && frame->hw_frames_ctx) {
          transferredFrom = av_buffer_ref(frame->hw_frames_ctx);
          if (!transferredFrom) {
            output.error = QStringLiteral("Could not retain the hardware transfer context");
            av_frame_unref(frame);
            return output;
          }
        }
        output.hardwareFrame = true;
        output.reusedTransferBuffer = reuse;
        pixels = transferred;
      } else {
        name = QStringLiteral("software");
        output.hardwareFrame = false;
        output.reusedTransferBuffer = false;
      }
      if (pixels->width < 1 || pixels->height < 1 || pixels->width > 16384 || pixels->height > 16384 ||
          static_cast<std::int64_t>(pixels->width) * pixels->height > maxDecodedPixels) {
        output.error = QStringLiteral("Decoded frame dimensions exceed the window limit");
        av_frame_unref(frame);
        return output;
      }
      scaler = sws_getCachedContext(
          scaler, pixels->width, pixels->height, static_cast<AVPixelFormat>(pixels->format), pixels->width,
          pixels->height, AV_PIX_FMT_RGB32, SWS_BILINEAR, nullptr, nullptr, nullptr
      );
      const QSize size(pixels->width, pixels->height);
      if (!convertedImages || convertedImages->size != size)
        convertedImages = std::make_shared<ConversionPool>(size);
      // H.264 is opaque. Both RGB32 formats use native-endian 0xffRRGGBB;
      // Qt can paint it directly without another RGBA-to-premultiplied pass.
      auto image = convertedImages->acquire(output.reusedConversion);
      if (!scaler || image.isNull()) {
        output.error = QStringLiteral("Could not allocate the decoded window image");
        av_frame_unref(frame);
        return output;
      }
      // ScreenCaptureKit/VideoToolbox mark range and matrix; respect them rather
      // than treating every desktop frame as limited-range BT.601.
      // Read current source metadata directly. Copying all frame properties
      // into the reused buffer would retain/duplicate irrelevant side data.
      const int matrix = frame->colorspace == AVCOL_SPC_BT709 ? SWS_CS_ITU709 : SWS_CS_DEFAULT;
      const int *coefficients = sws_getCoefficients(matrix);
      sws_setColorspaceDetails(
          scaler, coefficients, frame->color_range == AVCOL_RANGE_JPEG, coefficients, 1, 0, 1 << 16, 1 << 16
      );
      std::array<unsigned char *, 4> outputPlanes{image.bits(), nullptr, nullptr, nullptr};
      std::array<int, 4> outputStrides{static_cast<int>(image.bytesPerLine()), 0, 0, 0};
      const int rows = sws_scale(
          scaler, pixels->data, pixels->linesize, 0, pixels->height, outputPlanes.data(), outputStrides.data()
      );
      av_frame_unref(frame);
      if (rows != image.height()) {
        output.error = QStringLiteral("Video conversion produced an incomplete image");
        return output;
      }
      output.image = std::move(image);
    }
  }
};

VideoDecoder::VideoDecoder(bool preferHardware) : m_impl(std::make_unique<Impl>())
{
  m_impl->preferHardware = preferHardware;
}
VideoDecoder::~VideoDecoder() = default;

VideoDecoder::Result VideoDecoder::decode(const QByteArray &accessUnit)
{
  if (accessUnit.size() > maxPayload || !startsWithAnnexB(accessUnit))
    return {{}, QStringLiteral("Expected a bounded H.264 Annex B access unit")};
  if (!m_impl->context) {
    const QString error = m_impl->initialize();
    if (!error.isEmpty())
      return {{}, error};
  }
  av_packet_unref(m_impl->packet);
  const int allocation = av_new_packet(m_impl->packet, static_cast<int>(accessUnit.size()));
  if (allocation < 0)
    return {{}, QStringLiteral("Could not allocate video packet: ") + ffmpegError(allocation)};
  // av_new_packet provides FFmpeg's required trailing zero padding.
  std::memcpy(m_impl->packet->data, accessUnit.constData(), static_cast<std::size_t>(accessUnit.size()));
  const int sent = avcodec_send_packet(m_impl->context, m_impl->packet);
  av_packet_unref(m_impl->packet);
  if (sent < 0)
    return {{}, QStringLiteral("H.264 packet rejected: ") + ffmpegError(sent)};
  return m_impl->drain();
}

void VideoDecoder::reset()
{
  m_impl->clear();
}
QString VideoDecoder::backend() const
{
  return m_impl->name;
}

} // namespace deskflow::windowshare

#include "decoder.h"

#include <algorithm>
#include <thread>

extern "C" {
#include <libavutil/hwcontext.h>
#include <libavutil/pixdesc.h>
}

namespace podcam {

#if defined(__APPLE__)
static const AVHWDeviceType kHwType = AV_HWDEVICE_TYPE_VIDEOTOOLBOX;
static const AVPixelFormat kHwFormat = AV_PIX_FMT_VIDEOTOOLBOX;
#elif defined(_WIN32)
static const AVHWDeviceType kHwType = AV_HWDEVICE_TYPE_D3D11VA;
static const AVPixelFormat kHwFormat = AV_PIX_FMT_D3D11;
#else
static const AVHWDeviceType kHwType = AV_HWDEVICE_TYPE_NONE;
static const AVPixelFormat kHwFormat = AV_PIX_FMT_NONE;
#endif

static AVPixelFormat pickFormat(AVCodecContext *, const AVPixelFormat *formats)
{
	for (const AVPixelFormat *f = formats; *f != AV_PIX_FMT_NONE; f++)
		if (*f == kHwFormat)
			return *f;
	return formats[0]; // sin soporte: software
}

VideoDecoder::VideoDecoder(bool hardware)
{
	pkt_ = av_packet_alloc();
	frame_ = av_frame_alloc();
	sw_ = av_frame_alloc();
	if (!open(hardware) && hardware)
		open(false);
}

VideoDecoder::~VideoDecoder()
{
	close();
	av_packet_free(&pkt_);
	av_frame_free(&frame_);
	av_frame_free(&sw_);
}

bool VideoDecoder::open(bool hardware)
{
	close();
	const AVCodec *codec = avcodec_find_decoder(AV_CODEC_ID_H264);
	if (!codec)
		return false;
	ctx_ = avcodec_alloc_context3(codec);
	if (!ctx_)
		return false;
	ctx_->flags |= AV_CODEC_FLAG_LOW_DELAY;
	if (hardware && kHwType != AV_HWDEVICE_TYPE_NONE &&
	    av_hwdevice_ctx_create(&hwDevice_, kHwType, nullptr, nullptr, 0) == 0) {
		ctx_->hw_device_ctx = av_buffer_ref(hwDevice_);
		ctx_->get_format = pickFormat;
	} else {
		if (hardware)
			return false; // que el llamador reintente por software
		const unsigned cores = std::max(1u, std::thread::hardware_concurrency());
		ctx_->thread_count = static_cast<int>(std::min(cores, 4u));
		ctx_->thread_type = FF_THREAD_FRAME | FF_THREAD_SLICE;
	}
	if (avcodec_open2(ctx_, codec, nullptr) < 0) {
		close();
		return false;
	}
	return true;
}

void VideoDecoder::close()
{
	if (ctx_)
		avcodec_free_context(&ctx_);
	if (hwDevice_)
		av_buffer_unref(&hwDevice_);
}

void VideoDecoder::decode(const uint8_t *annexb, size_t size, int64_t pts)
{
	if (!ctx_ || size == 0 || av_new_packet(pkt_, static_cast<int>(size)) < 0)
		return;
	std::copy(annexb, annexb + size, pkt_->data);
	pkt_->pts = pts >= 0 ? pts : AV_NOPTS_VALUE;
	pkt_->dts = AV_NOPTS_VALUE;
	const int sent = avcodec_send_packet(ctx_, pkt_);
	av_packet_unref(pkt_);
	if (sent < 0 && sent != AVERROR(EAGAIN) && sent != AVERROR_INVALIDDATA) {
		// El decodificador por hardware no pudo con este flujo: seguir por software.
		if (hwDevice_ && ++hwFailures_ >= 3)
			open(false);
		return;
	}
	drain();
}

void VideoDecoder::drain()
{
	while (ctx_ && avcodec_receive_frame(ctx_, frame_) == 0) {
		const AVFrame *out = frame_;
		if (frame_->format == kHwFormat && kHwFormat != AV_PIX_FMT_NONE) {
			av_frame_unref(sw_);
			if (av_hwframe_transfer_data(sw_, frame_, 0) < 0) {
				av_frame_unref(frame_);
				if (++hwFailures_ >= 3) {
					open(false);
					return;
				}
				continue;
			}
			sw_->pts = frame_->pts;
			sw_->best_effort_timestamp = frame_->best_effort_timestamp;
			sw_->colorspace = frame_->colorspace;
			sw_->color_range = frame_->color_range;
			out = sw_;
		}
		hwFailures_ = 0;
		if (onFrame)
			onFrame(out);
		av_frame_unref(frame_);
		av_frame_unref(sw_);
	}
}

AudioDecoder::AudioDecoder()
{
	pkt_ = av_packet_alloc();
	frame_ = av_frame_alloc();
	const AVCodec *codec = avcodec_find_decoder(AV_CODEC_ID_AAC);
	if (!codec)
		return;
	ctx_ = avcodec_alloc_context3(codec);
	if (ctx_ && avcodec_open2(ctx_, codec, nullptr) < 0)
		avcodec_free_context(&ctx_);
}

AudioDecoder::~AudioDecoder()
{
	if (ctx_)
		avcodec_free_context(&ctx_);
	av_packet_free(&pkt_);
	av_frame_free(&frame_);
}

void AudioDecoder::decode(const uint8_t *adts, size_t size, int64_t pts)
{
	if (!ctx_)
		return;
	size_t pos = 0;
	while (pos + 7 <= size) {
		const uint8_t *h = adts + pos;
		if (h[0] != 0xFF || (h[1] & 0xF0) != 0xF0)
			break; // no es ADTS
		const size_t len = (static_cast<size_t>(h[3] & 3) << 11) | (static_cast<size_t>(h[4]) << 3) |
				   (static_cast<size_t>(h[5]) >> 5);
		if (len < 7 || pos + len > size)
			break;
		if (av_new_packet(pkt_, static_cast<int>(len)) < 0)
			return;
		std::copy(h, h + len, pkt_->data);
		pkt_->pts = pts >= 0 ? pts : AV_NOPTS_VALUE;
		const int sent = avcodec_send_packet(ctx_, pkt_);
		av_packet_unref(pkt_);
		if (sent == 0) {
			while (avcodec_receive_frame(ctx_, frame_) == 0) {
				if (onFrame && frame_->format == AV_SAMPLE_FMT_FLTP && frame_->sample_rate > 0) {
					onFrame(frame_, pts);
					// los frames siguientes del mismo PES avanzan en el tiempo
					if (pts >= 0)
						pts += static_cast<int64_t>(frame_->nb_samples) * 90000 /
						       frame_->sample_rate;
				}
				av_frame_unref(frame_);
			}
		}
		pos += len;
	}
}

} // namespace podcam

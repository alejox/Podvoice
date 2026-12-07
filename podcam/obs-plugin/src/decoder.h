// Decodificadores H.264 y AAC con FFmpeg (el mismo que trae OBS).
#pragma once
#include <cstddef>
#include <cstdint>
#include <functional>

extern "C" {
#include <libavcodec/avcodec.h>
#include <libavutil/frame.h>
}

namespace podcam {

class VideoDecoder {
public:
	explicit VideoDecoder(bool hardware);
	~VideoDecoder();
	VideoDecoder(const VideoDecoder &) = delete;
	VideoDecoder &operator=(const VideoDecoder &) = delete;

	// El frame entregado es de software (YUV 4:2:0 planar o NV12); pts en 90 kHz.
	std::function<void(const AVFrame *frame)> onFrame;
	void decode(const uint8_t *annexb, size_t size, int64_t pts);
	bool usingHardware() const { return hwDevice_ != nullptr; }

private:
	bool open(bool hardware);
	void close();
	void drain();

	AVCodecContext *ctx_ = nullptr;
	AVBufferRef *hwDevice_ = nullptr;
	AVPacket *pkt_ = nullptr;
	AVFrame *frame_ = nullptr;
	AVFrame *sw_ = nullptr;
	int hwFailures_ = 0;
};

class AudioDecoder {
public:
	AudioDecoder();
	~AudioDecoder();
	AudioDecoder(const AudioDecoder &) = delete;
	AudioDecoder &operator=(const AudioDecoder &) = delete;

	// Frames en float planar; pts en 90 kHz (-1 si se desconoce).
	std::function<void(const AVFrame *frame, int64_t pts)> onFrame;
	// `adts` puede traer uno o varios frames ADTS seguidos.
	void decode(const uint8_t *adts, size_t size, int64_t pts);

private:
	AVCodecContext *ctx_ = nullptr;
	AVPacket *pkt_ = nullptr;
	AVFrame *frame_ = nullptr;
};

} // namespace podcam

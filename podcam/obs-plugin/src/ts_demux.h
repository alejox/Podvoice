// Demultiplexor MPEG-TS minimo para el flujo de Podcam (sin dependencias).
// PIDs fijos: video H.264 0x100, audio AAC ADTS 0x101, estado del celular 0x120.
#pragma once
#include <cstddef>
#include <cstdint>
#include <functional>
#include <string>
#include <vector>

namespace podcam {

class TsDemuxer {
public:
	static constexpr int kVideoPid = 0x100;
	static constexpr int kAudioPid = 0x101;
	static constexpr int kStatePid = 0x120;
	static constexpr size_t kMaxState = 4096;

	// pts en unidades de 90 kHz (o -1 si el PES no lo trae)
	std::function<void(const uint8_t *data, size_t size, int64_t pts)> onVideo;
	std::function<void(const uint8_t *data, size_t size, int64_t pts)> onAudio;
	std::function<void(const std::string &json)> onState;

	void feed(const uint8_t *data, size_t size);
	void reset();

private:
	struct Pes {
		std::vector<uint8_t> data;
		int64_t pts = -1;
		size_t expected = 0; // 0 = sin longitud declarada
		bool open = false;
	};

	void packet(const uint8_t *p);
	void pesPayload(Pes &pes, bool video, bool pusi, const uint8_t *payload, size_t n);
	void emit(Pes &pes, bool video);
	void statePayload(bool pusi, const uint8_t *payload, size_t n);

	std::vector<uint8_t> buffer_;
	Pes video_, audio_;
	std::string state_;
	size_t stateExpected_ = 0;
	bool stateOpen_ = false;
};

} // namespace podcam

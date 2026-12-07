#include "ts_demux.h"

#include <cstring>

namespace podcam {

static constexpr size_t kPacket = 188;

void TsDemuxer::reset()
{
	buffer_.clear();
	video_ = Pes();
	audio_ = Pes();
	state_.clear();
	stateExpected_ = 0;
	stateOpen_ = false;
}

void TsDemuxer::feed(const uint8_t *data, size_t size)
{
	buffer_.insert(buffer_.end(), data, data + size);
	size_t pos = 0;
	while (buffer_.size() - pos >= kPacket) {
		if (buffer_[pos] != 0x47) { // resincroniza
			pos++;
			continue;
		}
		// Con datos de sobra, exige que el siguiente paquete tambien empiece en 0x47.
		if (buffer_.size() - pos >= 2 * kPacket && buffer_[pos + kPacket] != 0x47) {
			pos++;
			continue;
		}
		packet(buffer_.data() + pos);
		pos += kPacket;
	}
	buffer_.erase(buffer_.begin(), buffer_.begin() + static_cast<std::ptrdiff_t>(pos));
}

void TsDemuxer::packet(const uint8_t *p)
{
	if (p[1] & 0x80)
		return; // error de transporte
	const bool pusi = (p[1] & 0x40) != 0;
	const int pid = ((p[1] & 0x1F) << 8) | p[2];
	const int afc = (p[3] >> 4) & 3;
	if (pid != kVideoPid && pid != kAudioPid && pid != kStatePid)
		return;
	size_t off = 4;
	if (afc & 2) {
		off += 1 + static_cast<size_t>(p[4]);
		if (off > kPacket)
			return;
	}
	if (!(afc & 1) || off >= kPacket)
		return;
	const uint8_t *payload = p + off;
	const size_t n = kPacket - off;
	if (pid == kStatePid)
		statePayload(pusi, payload, n);
	else if (pid == kVideoPid)
		pesPayload(video_, true, pusi, payload, n);
	else
		pesPayload(audio_, false, pusi, payload, n);
}

void TsDemuxer::emit(Pes &pes, bool video)
{
	if (pes.open && !pes.data.empty()) {
		auto &cb = video ? onVideo : onAudio;
		if (cb)
			cb(pes.data.data(), pes.data.size(), pes.pts);
	}
	pes.data.clear();
	pes.open = false;
	pes.expected = 0;
	pes.pts = -1;
}

void TsDemuxer::pesPayload(Pes &pes, bool video, bool pusi, const uint8_t *payload, size_t n)
{
	if (pusi) {
		emit(pes, video); // el PES anterior termina donde empieza el siguiente
		if (n < 9 || payload[0] != 0 || payload[1] != 0 || payload[2] != 1)
			return;
		const size_t pesLen = (static_cast<size_t>(payload[4]) << 8) | payload[5];
		const size_t hdr = 9 + static_cast<size_t>(payload[8]);
		if (hdr > n)
			return;
		pes.pts = -1;
		if ((payload[7] & 0x80) && payload[8] >= 5) {
			const uint8_t *t = payload + 9;
			pes.pts = (static_cast<int64_t>(t[0] & 0x0E) << 29) | (static_cast<int64_t>(t[1]) << 22) |
				  (static_cast<int64_t>(t[2] & 0xFE) << 14) | (static_cast<int64_t>(t[3]) << 7) |
				  (static_cast<int64_t>(t[4]) >> 1);
		}
		pes.open = true;
		// pesLen cuenta desde el byte 6: cabecera opcional (3 + payload[8]) + datos
		pes.expected = pesLen >= 3 + static_cast<size_t>(payload[8]) ? pesLen - 3 - payload[8] : 0;
		pes.data.assign(payload + hdr, payload + n);
	} else if (pes.open) {
		pes.data.insert(pes.data.end(), payload, payload + n);
	}
	// Con longitud declarada se entrega en cuanto esta completo (sin esperar al siguiente).
	if (pes.open && pes.expected > 0 && pes.data.size() >= pes.expected) {
		pes.data.resize(pes.expected);
		emit(pes, video);
	}
}

void TsDemuxer::statePayload(bool pusi, const uint8_t *payload, size_t n)
{
	if (pusi) {
		stateOpen_ = false;
		state_.clear();
		if (n < 6 || memcmp(payload, "PCS1", 4) != 0)
			return;
		stateExpected_ = (static_cast<size_t>(payload[4]) << 8) | payload[5];
		if (stateExpected_ == 0 || stateExpected_ > kMaxState)
			return;
		stateOpen_ = true;
		payload += 6;
		n -= 6;
	}
	if (!stateOpen_)
		return;
	const size_t need = stateExpected_ - state_.size();
	state_.append(reinterpret_cast<const char *>(payload), n < need ? n : need);
	if (state_.size() >= stateExpected_) {
		stateOpen_ = false;
		if (onState)
			onState(state_);
		state_.clear();
	}
}

} // namespace podcam

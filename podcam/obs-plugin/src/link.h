// Conexion con la app Podcam (o directo con el celular): recibe el MPEG-TS, lo separa y
// envia comandos por el mismo socket. Un hilo propio por conexion, con reconexion automatica.
#pragma once
#include <atomic>
#include <cstdint>
#include <functional>
#include <mutex>
#include <string>
#include <thread>

#include "connect.h"
#include "ts_demux.h"

namespace podcam {

class Link {
public:
	Link();
	~Link();
	Link(const Link &) = delete;
	Link &operator=(const Link &) = delete;

	// Se llaman desde el hilo de la conexion.
	std::function<void(const uint8_t *, size_t, int64_t)> onVideo;
	std::function<void(const uint8_t *, size_t, int64_t)> onAudio;
	std::function<void(bool connected)> onConnection;

	void start(Connector connector);
	void stop();

	bool connected() const { return connected_.load(); }
	// Por donde llega el video ahora mismo: "USB", "WiFi", "app Podcam" (vacio sin conexion).
	std::string via() const;
	// Ultimo estado recibido del celular (JSON) y un contador que cambia con cada estado nuevo.
	std::string state(uint64_t *generation = nullptr) const;
	// Envia un comando ya formado, p. ej. {"cmd":"zoom","value":2}
	bool send(const std::string &jsonLine);

private:
	void run(Connector connector);

	std::thread thread_;
	std::atomic<bool> stop_{false};
	std::atomic<bool> connected_{false};
	mutable std::mutex mutex_; // protege socket_, state_, via_ y generation_
	intptr_t socket_ = -1;
	std::string state_;
	std::string via_;
	uint64_t generation_ = 0;
	TsDemuxer demux_;
};

} // namespace podcam

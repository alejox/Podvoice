#include "link.h"

#include <cerrno>
#include <chrono>
#include <vector>

#ifdef _WIN32
#include <winsock2.h>
#else
#include <sys/socket.h>
#endif

namespace podcam {

Link::Link()
{
	demux_.onVideo = [this](const uint8_t *d, size_t n, int64_t pts) {
		if (onVideo)
			onVideo(d, n, pts);
	};
	demux_.onAudio = [this](const uint8_t *d, size_t n, int64_t pts) {
		if (onAudio)
			onAudio(d, n, pts);
	};
	demux_.onState = [this](const std::string &json) {
		std::lock_guard<std::mutex> lock(mutex_);
		if (json != state_) {
			state_ = json;
			generation_++;
		}
	};
}

Link::~Link()
{
	stop();
}

void Link::start(Connector connector)
{
	stop();
	stop_ = false;
	thread_ = std::thread(&Link::run, this, std::move(connector));
}

void Link::stop()
{
	stop_ = true;
	if (thread_.joinable())
		thread_.join();
}

std::string Link::state(uint64_t *generation) const
{
	std::lock_guard<std::mutex> lock(mutex_);
	if (generation)
		*generation = generation_;
	return state_;
}

std::string Link::via() const
{
	std::lock_guard<std::mutex> lock(mutex_);
	return connected_.load() ? via_ : std::string();
}

bool Link::send(const std::string &jsonLine)
{
	std::string line = jsonLine;
	if (line.empty() || line.back() != '\n')
		line.push_back('\n');
	std::lock_guard<std::mutex> lock(mutex_);
	return socket_ >= 0 && sendAll(socket_, line.data(), line.size(), 300);
}

void Link::run(Connector connector)
{
	std::vector<uint8_t> buf(256 * 1024);
	int failures = 0;
	while (!stop_.load()) {
		std::string via;
		const intptr_t s = connector ? connector(stop_, via) : -1;
		if (s < 0) {
			// Sin celular: los primeros intentos cada segundo; despues cada 3 s para no gastar de mas.
			if (failures < 1000)
				failures++;
			const int waits = failures > 15 ? 30 : 10;
			for (int i = 0; i < waits && !stop_.load(); i++)
				std::this_thread::sleep_for(std::chrono::milliseconds(100));
			continue;
		}
		failures = 0;
		demux_.reset();
		{
			std::lock_guard<std::mutex> lock(mutex_);
			socket_ = s;
			via_ = via;
		}
		bool announced = false;
		int idleMs = 0;
		while (!stop_.load()) {
			const int ready = waitSocket(s, false, 200);
			if (ready < 0)
				break;
			if (ready == 0) {
				idleMs += 200;
				if (idleMs >= 5000)
					break; // sin datos: reconectar
				// La app acepta la conexion aunque no haya celular: sin datos no hay "conectado".
				if (announced && idleMs >= 1500) {
					announced = false;
					connected_ = false;
					if (onConnection)
						onConnection(false);
				}
				continue;
			}
#ifdef _WIN32
			const int n = recv(static_cast<SOCKET>(s), reinterpret_cast<char *>(buf.data()),
					   static_cast<int>(buf.size()), 0);
			if (n < 0 && WSAGetLastError() == WSAEWOULDBLOCK)
				continue;
#else
			const auto n = recv(static_cast<int>(s), buf.data(), buf.size(), 0);
			if (n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR))
				continue;
#endif
			if (n <= 0)
				break;
			idleMs = 0;
			if (!announced) {
				announced = true;
				connected_ = true;
				if (onConnection)
					onConnection(true);
			}
			demux_.feed(buf.data(), static_cast<size_t>(n));
		}
		{
			std::lock_guard<std::mutex> lock(mutex_);
			socket_ = -1;
			state_.clear();
			generation_++;
		}
		closeSocket(s);
		if (announced) {
			connected_ = false;
			if (onConnection)
				onConnection(false);
		}
		for (int i = 0; i < 5 && !stop_.load(); i++)
			std::this_thread::sleep_for(std::chrono::milliseconds(100));
	}
}

} // namespace podcam

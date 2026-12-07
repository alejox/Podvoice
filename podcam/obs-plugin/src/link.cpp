#include "link.h"

#include <cerrno>
#include <chrono>
#include <cstring>
#include <vector>

#ifdef _WIN32
#include <winsock2.h>
#include <ws2tcpip.h>
typedef SOCKET sock_t;
#define CLOSESOCK closesocket
static const sock_t kBadSock = INVALID_SOCKET;
#else
#include <arpa/inet.h>
#include <fcntl.h>
#include <netdb.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <sys/select.h>
#include <sys/socket.h>
#include <unistd.h>
typedef int sock_t;
#define CLOSESOCK ::close
static const sock_t kBadSock = -1;
#endif

namespace podcam {

static void setBlocking(sock_t s, bool blocking)
{
#ifdef _WIN32
	u_long mode = blocking ? 0 : 1;
	ioctlsocket(s, FIONBIO, &mode);
#else
	const int flags = fcntl(s, F_GETFL, 0);
	fcntl(s, F_SETFL, blocking ? (flags & ~O_NONBLOCK) : (flags | O_NONBLOCK));
#endif
}

// Espera a que el socket se pueda leer (o escribir). Devuelve >0 listo, 0 tiempo agotado, <0 error.
static int waitSocket(sock_t s, bool forWrite, int ms)
{
	fd_set set;
	FD_ZERO(&set);
	FD_SET(s, &set);
	timeval tv;
	tv.tv_sec = ms / 1000;
	tv.tv_usec = (ms % 1000) * 1000;
	return select(static_cast<int>(s) + 1, forWrite ? nullptr : &set, forWrite ? &set : nullptr, nullptr, &tv);
}

static sock_t connectTo(const std::string &host, int port, const std::atomic<bool> &stop)
{
	addrinfo hints;
	memset(&hints, 0, sizeof(hints));
	hints.ai_family = AF_UNSPEC;
	hints.ai_socktype = SOCK_STREAM;
	addrinfo *list = nullptr;
	if (getaddrinfo(host.c_str(), std::to_string(port).c_str(), &hints, &list) != 0 || !list)
		return kBadSock;
	sock_t result = kBadSock;
	for (addrinfo *a = list; a && result == kBadSock && !stop.load(); a = a->ai_next) {
		sock_t s = socket(a->ai_family, a->ai_socktype, a->ai_protocol);
		if (s == kBadSock)
			continue;
		setBlocking(s, false);
		connect(s, a->ai_addr, static_cast<socklen_t>(a->ai_addrlen));
		bool ok = false;
		for (int i = 0; i < 15 && !stop.load(); i++) { // hasta 3 s
			if (waitSocket(s, true, 200) > 0) {
				int err = 0;
				socklen_t len = sizeof(err);
				getsockopt(s, SOL_SOCKET, SO_ERROR, reinterpret_cast<char *>(&err), &len);
				ok = err == 0;
				break;
			}
		}
		if (!ok) {
			CLOSESOCK(s);
			continue;
		}
		int one = 1;
		setsockopt(s, IPPROTO_TCP, TCP_NODELAY, reinterpret_cast<const char *>(&one), sizeof(one));
#ifdef SO_NOSIGPIPE
		setsockopt(s, SOL_SOCKET, SO_NOSIGPIPE, reinterpret_cast<const char *>(&one), sizeof(one));
#endif
		int buf = 4 * 1024 * 1024;
		setsockopt(s, SOL_SOCKET, SO_RCVBUF, reinterpret_cast<const char *>(&buf), sizeof(buf));
		result = s;
	}
	freeaddrinfo(list);
	return result;
}

Link::Link()
{
#ifdef _WIN32
	WSADATA wsa;
	WSAStartup(MAKEWORD(2, 2), &wsa);
#endif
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
#ifdef _WIN32
	WSACleanup();
#endif
}

void Link::start(const std::string &host, int port)
{
	stop();
	stop_ = false;
	thread_ = std::thread(&Link::run, this, host, port);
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

bool Link::send(const std::string &jsonLine)
{
	std::string line = jsonLine;
	if (line.empty() || line.back() != '\n')
		line.push_back('\n');
	std::lock_guard<std::mutex> lock(mutex_);
	if (socket_ < 0)
		return false;
	const sock_t s = static_cast<sock_t>(socket_);
	size_t sent = 0;
	while (sent < line.size()) {
		if (waitSocket(s, true, 300) <= 0)
			return false;
#ifdef MSG_NOSIGNAL
		const int flags = MSG_NOSIGNAL;
#else
		const int flags = 0;
#endif
		const auto n = ::send(s, line.data() + sent, static_cast<int>(line.size() - sent), flags);
		if (n <= 0)
			return false;
		sent += static_cast<size_t>(n);
	}
	return true;
}

void Link::run(std::string host, int port)
{
	std::vector<uint8_t> buf(256 * 1024);
	while (!stop_.load()) {
		const sock_t s = connectTo(host, port, stop_);
		if (s == kBadSock) {
			for (int i = 0; i < 10 && !stop_.load(); i++)
				std::this_thread::sleep_for(std::chrono::milliseconds(100));
			continue;
		}
		demux_.reset();
		{
			std::lock_guard<std::mutex> lock(mutex_);
			socket_ = static_cast<intptr_t>(s);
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
			const auto n = recv(s, reinterpret_cast<char *>(buf.data()), static_cast<int>(buf.size()), 0);
			if (n == 0)
				break;
			if (n < 0) {
#ifdef _WIN32
				if (WSAGetLastError() == WSAEWOULDBLOCK)
					continue;
#else
				if (errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR)
					continue;
#endif
				break;
			}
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
		CLOSESOCK(s);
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

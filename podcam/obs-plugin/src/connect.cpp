#include "connect.h"

#include <cerrno>
#include <chrono>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <thread>
#include <vector>

#ifdef _WIN32
#include <winsock2.h>
#include <ws2tcpip.h>
typedef SOCKET sock_t;
static const sock_t kBadSock = INVALID_SOCKET;
#else
#include <arpa/inet.h>
#include <fcntl.h>
#include <netdb.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <poll.h>
#include <sys/socket.h>
#include <sys/un.h>
#include <unistd.h>
typedef int sock_t;
static const sock_t kBadSock = -1;
#endif

#ifdef __APPLE__
#include <dns_sd.h>
#endif

namespace podcam {

#ifdef _WIN32
namespace {
struct WinsockInit {
	WinsockInit()
	{
		WSADATA wsa;
		WSAStartup(MAKEWORD(2, 2), &wsa);
	}
};
static WinsockInit g_winsock;
} // namespace
#endif

void closeSocket(intptr_t s)
{
	if (s < 0)
		return;
#ifdef _WIN32
	closesocket(static_cast<sock_t>(s));
#else
	::close(static_cast<sock_t>(s));
#endif
}

int waitSocket(intptr_t s, bool forWrite, int ms)
{
#ifdef _WIN32
	fd_set set;
	FD_ZERO(&set);
	FD_SET(static_cast<sock_t>(s), &set);
	timeval tv;
	tv.tv_sec = ms / 1000;
	tv.tv_usec = (ms % 1000) * 1000;
	return select(0, forWrite ? nullptr : &set, forWrite ? &set : nullptr, nullptr, &tv);
#else
	// poll y no select: OBS puede tener mas de 1024 descriptores abiertos.
	pollfd p;
	p.fd = static_cast<sock_t>(s);
	p.events = forWrite ? POLLOUT : POLLIN;
	p.revents = 0;
	int r;
	do {
		r = poll(&p, 1, ms);
	} while (r < 0 && errno == EINTR);
	return r;
#endif
}

bool sendAll(intptr_t s, const void *data, size_t size, int timeoutMs)
{
	const char *p = static_cast<const char *>(data);
	size_t sent = 0;
	while (sent < size) {
		if (waitSocket(s, true, timeoutMs) <= 0)
			return false;
#ifdef MSG_NOSIGNAL
		const int flags = MSG_NOSIGNAL;
#else
		const int flags = 0;
#endif
		const auto n = ::send(static_cast<sock_t>(s), p + sent, static_cast<int>(size - sent), flags);
		if (n <= 0)
			return false;
		sent += static_cast<size_t>(n);
	}
	return true;
}

bool recvAll(intptr_t s, void *data, size_t size, int timeoutMs)
{
	char *p = static_cast<char *>(data);
	size_t got = 0;
	while (got < size) {
		if (waitSocket(s, false, timeoutMs) <= 0)
			return false;
		const auto n = ::recv(static_cast<sock_t>(s), p + got, static_cast<int>(size - got), 0);
		if (n <= 0)
			return false;
		got += static_cast<size_t>(n);
	}
	return true;
}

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

static void tuneSocket(sock_t s)
{
	int one = 1;
	setsockopt(s, IPPROTO_TCP, TCP_NODELAY, reinterpret_cast<const char *>(&one), sizeof(one));
#ifdef SO_NOSIGPIPE
	setsockopt(s, SOL_SOCKET, SO_NOSIGPIPE, reinterpret_cast<const char *>(&one), sizeof(one));
#endif
	int buf = 4 * 1024 * 1024;
	setsockopt(s, SOL_SOCKET, SO_RCVBUF, reinterpret_cast<const char *>(&buf), sizeof(buf));
}

// connect() sin bloquear, comprobando `stop`; hasta `timeoutMs`.
static bool connectWithTimeout(sock_t s, const sockaddr *addr, socklen_t len, const std::atomic<bool> &stop,
			       int timeoutMs)
{
	setBlocking(s, false);
	if (connect(s, addr, len) == 0)
		return true;
#ifdef _WIN32
	if (WSAGetLastError() != WSAEWOULDBLOCK)
		return false;
#else
	if (errno != EINPROGRESS)
		return false;
#endif
	for (int waited = 0; waited < timeoutMs && !stop.load(); waited += 100) {
		if (waitSocket(static_cast<intptr_t>(s), true, 100) > 0) {
			int err = 0;
			socklen_t errLen = sizeof(err);
			getsockopt(s, SOL_SOCKET, SO_ERROR, reinterpret_cast<char *>(&err), &errLen);
			return err == 0;
		}
	}
	return false;
}

intptr_t connectTcp(const std::string &host, int port, const std::atomic<bool> &stop)
{
	addrinfo hints;
	memset(&hints, 0, sizeof(hints));
	hints.ai_family = AF_UNSPEC;
	hints.ai_socktype = SOCK_STREAM;
	addrinfo *list = nullptr;
	if (getaddrinfo(host.c_str(), std::to_string(port).c_str(), &hints, &list) != 0 || !list)
		return -1;
	sock_t result = kBadSock;
	for (addrinfo *a = list; a && result == kBadSock && !stop.load(); a = a->ai_next) {
		const sock_t s = socket(a->ai_family, a->ai_socktype, a->ai_protocol);
		if (s == kBadSock)
			continue;
		if (!connectWithTimeout(s, a->ai_addr, static_cast<socklen_t>(a->ai_addrlen), stop, 3000)) {
			closeSocket(static_cast<intptr_t>(s));
			continue;
		}
		tuneSocket(s);
		result = s;
	}
	freeaddrinfo(list);
	return result == kBadSock ? -1 : static_cast<intptr_t>(result);
}

// ---------------------------------------------------------------- usbmuxd (iPhone por cable)

static intptr_t openUsbmux(const std::string &endpoint, const std::atomic<bool> &stop)
{
	std::string where = endpoint;
	if (where.empty()) {
		if (const char *env = getenv("PODCAM_USBMUXD"))
			where = env;
	}
#ifdef _WIN32
	// En Windows lo sirve "Apple Mobile Device Service" (viene con iTunes / Dispositivos Apple).
	int port = 27015;
	if (!where.empty())
		port = atoi(where.c_str());
	return connectTcp("127.0.0.1", port, stop);
#else
	if (where.empty())
		where = "/var/run/usbmuxd";
	if (where.find('/') == std::string::npos) // un numero: puerto TCP local
		return connectTcp("127.0.0.1", atoi(where.c_str()), stop);
	const sock_t s = socket(AF_UNIX, SOCK_STREAM, 0);
	if (s == kBadSock)
		return -1;
	sockaddr_un addr;
	memset(&addr, 0, sizeof(addr));
	addr.sun_family = AF_UNIX;
	strncpy(addr.sun_path, where.c_str(), sizeof(addr.sun_path) - 1);
	if (!connectWithTimeout(s, reinterpret_cast<const sockaddr *>(&addr), sizeof(addr), stop, 1000)) {
		closeSocket(s);
		return -1;
	}
#ifdef SO_NOSIGPIPE
	int one = 1;
	setsockopt(s, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof(one));
#endif
	return s;
#endif
}

static void putLE32(uint8_t *p, uint32_t v)
{
	p[0] = static_cast<uint8_t>(v);
	p[1] = static_cast<uint8_t>(v >> 8);
	p[2] = static_cast<uint8_t>(v >> 16);
	p[3] = static_cast<uint8_t>(v >> 24);
}

static bool muxSend(intptr_t s, const std::string &dictBody, uint32_t tag)
{
	const std::string body = "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n"
				 "<!DOCTYPE plist PUBLIC \"-//Apple//DTD PLIST 1.0//EN\" "
				 "\"http://www.apple.com/DTDs/PropertyList-1.0.dtd\">\n"
				 "<plist version=\"1.0\"><dict>"
				 "<key>ClientVersionString</key><string>podcam</string>"
				 "<key>ProgName</key><string>Podcam</string>" +
				 dictBody + "</dict></plist>\n";
	uint8_t header[16];
	putLE32(header, static_cast<uint32_t>(16 + body.size()));
	putLE32(header + 4, 1); // version
	putLE32(header + 8, 8); // tipo: plist
	putLE32(header + 12, tag);
	return sendAll(s, header, sizeof(header), 2000) && sendAll(s, body.data(), body.size(), 2000);
}

static bool muxReceive(intptr_t s, std::string &body)
{
	uint8_t header[16];
	if (!recvAll(s, header, sizeof(header), 3000))
		return false;
	const uint32_t len = static_cast<uint32_t>(header[0]) | (static_cast<uint32_t>(header[1]) << 8) |
			     (static_cast<uint32_t>(header[2]) << 16) | (static_cast<uint32_t>(header[3]) << 24);
	if (len < 16 || len > (1u << 20))
		return false;
	body.assign(len - 16, '\0');
	return len == 16 || recvAll(s, &body[0], body.size(), 3000);
}

// Valor entero que sigue a <key>name</key> dentro de `xml` a partir de `from` (o -1).
static long plistInteger(const std::string &xml, const std::string &name, size_t from, size_t until)
{
	const std::string key = "<key>" + name + "</key>";
	const size_t k = xml.find(key, from);
	if (k == std::string::npos || k >= until)
		return -1;
	const size_t open = xml.find("<integer>", k);
	if (open == std::string::npos || open >= until)
		return -1;
	return strtol(xml.c_str() + open + 9, nullptr, 10);
}

// Identificadores de los iPhone conectados por cable (no los emparejados por WiFi).
static std::vector<long> muxDevices(const std::string &xml)
{
	std::vector<long> ids;
	size_t pos = 0;
	while ((pos = xml.find("<key>Properties</key>", pos)) != std::string::npos) {
		size_t end = xml.find("</dict>", pos);
		if (end == std::string::npos)
			end = xml.size();
		const size_t type = xml.find("<key>ConnectionType</key>", pos);
		bool usb = true;
		if (type != std::string::npos && type < end) {
			const size_t open = xml.find("<string>", type);
			usb = open != std::string::npos && open < end && xml.compare(open + 8, 3, "USB") == 0;
		}
		const long id = plistInteger(xml, "DeviceID", pos, end);
		if (usb && id >= 0)
			ids.push_back(id);
		pos = end;
	}
	return ids;
}

intptr_t connectUsbmux(int port, const std::atomic<bool> &stop, const std::string &endpoint)
{
	std::vector<long> ids;
	{
		const intptr_t s = openUsbmux(endpoint, stop);
		if (s < 0)
			return -1;
		std::string reply;
		if (muxSend(s, "<key>MessageType</key><string>ListDevices</string>", 1) && muxReceive(s, reply))
			ids = muxDevices(reply);
		closeSocket(s);
	}
	for (long id : ids) {
		if (stop.load())
			break;
		const intptr_t s = openUsbmux(endpoint, stop);
		if (s < 0)
			return -1;
		// usbmuxd espera el puerto en orden de red dentro de un entero normal.
		const int swapped = ((port & 0xFF) << 8) | ((port >> 8) & 0xFF);
		const std::string body = "<key>MessageType</key><string>Connect</string><key>DeviceID</key><integer>" +
					 std::to_string(id) + "</integer><key>PortNumber</key><integer>" +
					 std::to_string(swapped) + "</integer>";
		std::string reply;
		if (muxSend(s, body, 2) && muxReceive(s, reply) &&
		    plistInteger(reply, "Number", 0, reply.size()) == 0) {
			setBlocking(static_cast<sock_t>(s), false);
			return s; // a partir de aqui el socket es el tunel hasta el iPhone
		}
		closeSocket(s);
	}
	return -1;
}

// ---------------------------------------------------------------- adb (Android por cable)

static bool adbRequest(intptr_t s, const std::string &payload)
{
	char len[5];
	snprintf(len, sizeof(len), "%04x", static_cast<unsigned>(payload.size()));
	char status[4];
	return sendAll(s, len, 4, 2000) && sendAll(s, payload.data(), payload.size(), 2000) &&
	       recvAll(s, status, 4, 3000) && memcmp(status, "OKAY", 4) == 0;
}

intptr_t connectAdb(int port, const std::atomic<bool> &stop, int adbPort)
{
	if (const char *env = getenv("PODCAM_ADB_PORT"))
		adbPort = atoi(env);
	std::vector<std::string> serials;
	{
		const intptr_t s = connectTcp("127.0.0.1", adbPort, stop);
		if (s < 0)
			return -1; // no hay servidor adb en marcha
		char hex[5] = {0};
		if (adbRequest(s, "host:devices") && recvAll(s, hex, 4, 2000)) {
			const size_t len = strtoul(hex, nullptr, 16);
			std::string list(len, '\0');
			if (len == 0 || (len < 65536 && recvAll(s, &list[0], len, 2000))) {
				size_t pos = 0;
				while (pos < list.size()) {
					size_t end = list.find('\n', pos);
					if (end == std::string::npos)
						end = list.size();
					const std::string line = list.substr(pos, end - pos);
					const size_t tab = line.find('\t');
					if (tab != std::string::npos && line.compare(tab + 1, 6, "device") == 0)
						serials.push_back(line.substr(0, tab));
					pos = end + 1;
				}
			}
		}
		closeSocket(s);
	}
	for (const std::string &serial : serials) {
		if (stop.load())
			break;
		const intptr_t s = connectTcp("127.0.0.1", adbPort, stop);
		if (s < 0)
			return -1;
		if (adbRequest(s, "host:transport:" + serial) && adbRequest(s, "tcp:" + std::to_string(port)))
			return s; // tunel hasta el puerto del celular
		closeSocket(s);
	}
	return -1;
}

// ---------------------------------------------------------------- Bonjour (WiFi)

#ifdef __APPLE__
namespace {
struct BonjourResult {
	std::string name, type, domain, host;
	uint32_t interface = 0;
	int port = 0;
	bool browsed = false, resolved = false;
};

void DNSSD_API browseReply(DNSServiceRef, DNSServiceFlags flags, uint32_t interface, DNSServiceErrorType error,
			   const char *name, const char *type, const char *domain, void *context)
{
	auto *r = static_cast<BonjourResult *>(context);
	if (error != kDNSServiceErr_NoError || !(flags & kDNSServiceFlagsAdd) || r->browsed)
		return;
	r->name = name;
	r->type = type;
	r->domain = domain;
	r->interface = interface;
	r->browsed = true;
}

void DNSSD_API resolveReply(DNSServiceRef, DNSServiceFlags, uint32_t, DNSServiceErrorType error, const char *,
			    const char *host, uint16_t port, uint16_t, const unsigned char *, void *context)
{
	auto *r = static_cast<BonjourResult *>(context);
	if (error != kDNSServiceErr_NoError)
		return;
	r->host = host;
	r->port = ntohs(port);
	r->resolved = true;
}

// Atiende la peticion hasta que `done` sea cierto o pasen `ms`.
void pump(DNSServiceRef ref, const bool &done, int ms, const std::atomic<bool> &stop)
{
	const int fd = DNSServiceRefSockFD(ref);
	for (int waited = 0; waited < ms && !done && !stop.load(); waited += 100) {
		if (waitSocket(fd, false, 100) > 0 && DNSServiceProcessResult(ref) != kDNSServiceErr_NoError)
			return;
	}
}
} // namespace

bool findBonjour(std::string &host, int &port, const std::atomic<bool> &stop)
{
	BonjourResult result;
	DNSServiceRef browse = nullptr;
	if (DNSServiceBrowse(&browse, 0, 0, "_podcam._tcp", nullptr, browseReply, &result) != kDNSServiceErr_NoError)
		return false;
	pump(browse, result.browsed, 1200, stop);
	DNSServiceRefDeallocate(browse);
	if (!result.browsed)
		return false;
	DNSServiceRef resolve = nullptr;
	if (DNSServiceResolve(&resolve, 0, result.interface, result.name.c_str(), result.type.c_str(),
			      result.domain.c_str(), resolveReply, &result) != kDNSServiceErr_NoError)
		return false;
	pump(resolve, result.resolved, 2000, stop);
	DNSServiceRefDeallocate(resolve);
	if (!result.resolved || result.host.empty())
		return false;
	host = result.host;
	port = result.port > 0 ? result.port : kPhonePort;
	return true;
}
#else
bool findBonjour(std::string &, int &, const std::atomic<bool> &)
{
	return false;
}
#endif

// ---------------------------------------------------------------- Conectores

Connector autoConnector()
{
	return [](const std::atomic<bool> &stop, std::string &via) -> intptr_t {
		intptr_t s = connectUsbmux(kPhonePort, stop);
		if (s >= 0) {
			via = "USB";
			return s;
		}
		if (stop.load())
			return -1;
		s = connectAdb(kPhonePort, stop);
		if (s >= 0) {
			via = "USB";
			return s;
		}
		std::string host;
		int port = kPhonePort;
		if (!stop.load() && findBonjour(host, port, stop)) {
			s = connectTcp(host, port, stop);
			if (s >= 0) {
				via = "WiFi";
				return s;
			}
		}
		if (stop.load())
			return -1;
		s = connectTcp("127.0.0.1", kAppPort, stop);
		if (s >= 0)
			via = "app Podcam";
		return s;
	};
}

Connector hostConnector(const std::string &host, int port)
{
	return [host, port](const std::atomic<bool> &stop, std::string &via) -> intptr_t {
		via = "WiFi";
		return host.empty() ? -1 : connectTcp(host, port, stop);
	};
}

} // namespace podcam

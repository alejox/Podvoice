// Prueba sin OBS: demux + decodificacion de una muestra real, estado en varios paquetes,
// y conexion por socket con envio de comandos.
#include <atomic>
#include <chrono>
#include <cstdio>
#include <cstring>
#include <fstream>
#include <functional>
#include <iterator>
#include <string>
#include <thread>
#include <vector>

#include <arpa/inet.h>
#include <netinet/in.h>
#include <sys/socket.h>
#include <unistd.h>

#include "connect.h"
#include "decoder.h"
#include "link.h"
#include "registry.h"
#include "ts_demux.h"

static int failures = 0;
#define CHECK(cond, ...)                                  \
	do {                                              \
		if (!(cond)) {                            \
			failures++;                       \
			printf("FALLO %s: ", #cond);      \
			printf(__VA_ARGS__);              \
			printf("\n");                     \
		}                                         \
	} while (0)

static std::vector<uint8_t> statePackets(const std::string &json, uint8_t &cc)
{
	std::vector<uint8_t> msg = {'P', 'C', 'S', '1', static_cast<uint8_t>(json.size() >> 8),
				    static_cast<uint8_t>(json.size() & 0xFF)};
	msg.insert(msg.end(), json.begin(), json.end());
	std::vector<uint8_t> out;
	for (size_t pos = 0; pos < msg.size(); pos += 184) {
		uint8_t p[188];
		memset(p, 0xFF, sizeof(p));
		p[0] = 0x47;
		p[1] = static_cast<uint8_t>((pos == 0 ? 0x40 : 0) | 0x01);
		p[2] = 0x20;
		p[3] = static_cast<uint8_t>(0x10 | (cc++ & 0x0F));
		const size_t n = std::min<size_t>(184, msg.size() - pos);
		memcpy(p + 4, msg.data() + pos, n);
		out.insert(out.end(), p, p + 188);
	}
	return out;
}


// Servidor local de un solo uso por conexion: `handler(conexion, indice)`.
struct FakeServer {
	int fd = -1, port = 0;
	std::thread thread;
	FakeServer(int connections, std::function<void(int, int)> handler)
	{
		fd = socket(AF_INET, SOCK_STREAM, 0);
		int one = 1;
		setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, sizeof(one));
		sockaddr_in addr = {};
		addr.sin_family = AF_INET;
		addr.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
		bind(fd, reinterpret_cast<sockaddr *>(&addr), sizeof(addr));
		socklen_t len = sizeof(addr);
		getsockname(fd, reinterpret_cast<sockaddr *>(&addr), &len);
		listen(fd, 4);
		port = ntohs(addr.sin_port);
		thread = std::thread([this, connections, handler] {
			for (int i = 0; i < connections; i++) {
				const int c = accept(fd, nullptr, nullptr);
				if (c < 0)
					return;
				timeval tv = {3, 0};
				setsockopt(c, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));
				handler(c, i);
				close(c);
			}
		});
	}
	~FakeServer()
	{
		thread.join();
		close(fd);
	}
};

static std::string readN(int c, size_t n)
{
	std::string out(n, '\0');
	size_t got = 0;
	while (got < n) {
		const ssize_t r = recv(c, &out[got], n - got, 0);
		if (r <= 0)
			break;
		got += static_cast<size_t>(r);
	}
	out.resize(got);
	return out;
}

static std::string readMux(int c)
{
	const std::string h = readN(c, 16);
	if (h.size() < 16)
		return "";
	const uint32_t len = static_cast<uint8_t>(h[0]) | (static_cast<uint8_t>(h[1]) << 8);
	return readN(c, len - 16);
}

static void sendMux(int c, const std::string &dict)
{
	const std::string body = "<?xml version=\"1.0\"?><plist version=\"1.0\"><dict>" + dict + "</dict></plist>";
	const uint32_t len = static_cast<uint32_t>(16 + body.size());
	uint8_t h[16] = {static_cast<uint8_t>(len), static_cast<uint8_t>(len >> 8), 0, 0, 1, 0, 0, 0, 8, 0, 0, 0, 1, 0, 0, 0};
	send(c, h, 16, MSG_NOSIGNAL);
	send(c, body.data(), body.size(), MSG_NOSIGNAL);
}

static void testConnectors()
{
	std::atomic<bool> stop{false};
	// usbmuxd: un dispositivo por red (se ignora) y uno por cable (id 7).
	{
		std::string listRequest, connectRequest;
		FakeServer mux(2, [&](int c, int i) {
			if (i == 0) {
				listRequest = readMux(c);
				sendMux(c, "<key>DeviceList</key><array>"
					   "<dict><key>DeviceID</key><integer>4</integer><key>Properties</key><dict>"
					   "<key>ConnectionType</key><string>Network</string><key>DeviceID</key><integer>4</integer></dict></dict>"
					   "<dict><key>DeviceID</key><integer>7</integer><key>Properties</key><dict>"
					   "<key>ConnectionSpeed</key><integer>480000000</integer>"
					   "<key>ConnectionType</key><string>USB</string><key>DeviceID</key><integer>7</integer>"
					   "<key>SerialNumber</key><string>abc</string></dict></dict></array>");
			} else {
				connectRequest = readMux(c);
				sendMux(c, "<key>MessageType</key><string>Result</string><key>Number</key><integer>0</integer>");
				send(c, "hola", 4, MSG_NOSIGNAL);
			}
		});
		const intptr_t s = podcam::connectUsbmux(4747, stop, std::to_string(mux.port));
		CHECK(s >= 0, "usbmux conecta");
		char buf[4] = {0};
		CHECK(s >= 0 && podcam::recvAll(s, buf, 4, 2000) && memcmp(buf, "hola", 4) == 0, "tunel usbmux");
		podcam::closeSocket(s);
		CHECK(listRequest.find("ListDevices") != std::string::npos, "peticion de lista");
		CHECK(connectRequest.find("<key>DeviceID</key><integer>7</integer>") != std::string::npos, "usa el de cable");
		CHECK(connectRequest.find("<key>PortNumber</key><integer>35602</integer>") != std::string::npos,
		      "puerto en orden de red: %s", connectRequest.c_str());
	}
	// usbmuxd que rechaza (la app del iPhone no esta transmitiendo).
	{
		FakeServer mux(2, [&](int c, int i) {
			readMux(c);
			if (i == 0)
				sendMux(c, "<key>DeviceList</key><array><dict><key>Properties</key><dict>"
					   "<key>ConnectionType</key><string>USB</string><key>DeviceID</key><integer>1</integer></dict></dict></array>");
			else
				sendMux(c, "<key>Number</key><integer>3</integer>");
		});
		CHECK(podcam::connectUsbmux(4747, stop, std::to_string(mux.port)) < 0, "usbmux rechazado");
	}
	// adb: un dispositivo listo y otro desconectado.
	{
		std::string transport, forward;
		FakeServer adb(2, [&](int c, int i) {
			if (i == 0) {
				readN(c, 4 + 12);
				const std::string list = "xyz\toffline\nabc\tdevice\n";
				char len[5];
				snprintf(len, sizeof(len), "%04x", static_cast<unsigned>(list.size()));
				send(c, "OKAY", 4, MSG_NOSIGNAL);
				send(c, len, 4, MSG_NOSIGNAL);
				send(c, list.data(), list.size(), MSG_NOSIGNAL);
			} else {
				transport = readN(c, 4 + 18);
				send(c, "OKAY", 4, MSG_NOSIGNAL);
				forward = readN(c, 4 + 8);
				send(c, "OKAY", 4, MSG_NOSIGNAL);
				send(c, "hola", 4, MSG_NOSIGNAL);
			}
		});
		const intptr_t s = podcam::connectAdb(4747, stop, adb.port);
		CHECK(s >= 0, "adb conecta");
		char buf[4] = {0};
		CHECK(s >= 0 && podcam::recvAll(s, buf, 4, 2000) && memcmp(buf, "hola", 4) == 0, "tunel adb");
		podcam::closeSocket(s);
		CHECK(transport == "0012host:transport:abc", "transport '%s'", transport.c_str());
		CHECK(forward == "0008tcp:4747", "forward '%s'", forward.c_str());
	}
	// Sin servidores: falla rapido y sin colgarse.
	CHECK(podcam::connectAdb(4747, stop, 1) < 0, "adb ausente");
	CHECK(podcam::connectUsbmux(4747, stop, "1") < 0, "usbmux ausente");
}

int main(int argc, char **argv)
{
	if (argc < 2) {
		printf("uso: %s muestra.ts\n", argv[0]);
		return 2;
	}
	std::ifstream in(argv[1], std::ios::binary);
	std::vector<uint8_t> ts((std::istreambuf_iterator<char>(in)), std::istreambuf_iterator<char>());
	CHECK(ts.size() > 10000, "muestra de %zu bytes", ts.size());

	// 1. Demux + decodificacion, alimentando en trozos irregulares.
	{
		podcam::TsDemuxer demux;
		podcam::VideoDecoder vdec(false);
		podcam::AudioDecoder adec;
		int frames = 0, width = 0, height = 0, audioFrames = 0, rate = 0;
		int64_t lastPts = -1;
		bool ptsOk = true;
		vdec.onFrame = [&](const AVFrame *f) {
			frames++;
			width = f->width;
			height = f->height;
			if (f->pts == AV_NOPTS_VALUE || f->pts <= lastPts)
				ptsOk = false;
			lastPts = f->pts;
			CHECK(f->format == AV_PIX_FMT_YUV420P || f->format == AV_PIX_FMT_YUVJ420P ||
				      f->format == AV_PIX_FMT_NV12,
			      "formato %d", f->format);
		};
		adec.onFrame = [&](const AVFrame *f, int64_t) {
			audioFrames++;
			rate = f->sample_rate;
		};
		int videoPes = 0, audioPes = 0;
		demux.onVideo = [&](const uint8_t *d, size_t n, int64_t pts) {
			videoPes++;
			vdec.decode(d, n, pts);
		};
		demux.onAudio = [&](const uint8_t *d, size_t n, int64_t pts) {
			audioPes++;
			adec.decode(d, n, pts);
		};
		size_t pos = 0, step = 1;
		while (pos < ts.size()) {
			const size_t n = std::min(step, ts.size() - pos);
			demux.feed(ts.data() + pos, n);
			pos += n;
			step = step * 7 % 4099 + 1;
		}
		printf("video: %d PES, %d frames %dx%d; audio: %d PES, %d frames a %d Hz\n", videoPes, frames, width,
		       height, audioPes, audioFrames, rate);
		CHECK(videoPes >= 25, "video PES %d", videoPes);
		CHECK(frames >= videoPes - 6, "frames %d de %d", frames, videoPes);
		CHECK(width > 0 && height > 0, "tamano");
		CHECK(ptsOk, "pts crecientes");
		CHECK(audioFrames >= 20 && rate >= 44100, "audio %d a %d", audioFrames, rate);
	}

	// 2. Estado: un paquete, varios paquetes, basura intercalada.
	{
		podcam::TsDemuxer demux;
		std::vector<std::string> got;
		demux.onState = [&](const std::string &s) { got.push_back(s); };
		uint8_t cc = 0;
		const std::string small = "{\"v\":1,\"name\":\"A\"}";
		std::string big = "{\"v\":1,\"name\":\"";
		big.append(600, 'x');
		big += "\"}";
		auto a = statePackets(small, cc), b = statePackets(big, cc);
		demux.feed(a.data(), a.size());
		const uint8_t junk[5] = {1, 2, 3, 4, 5};
		demux.feed(junk, sizeof(junk)); // obliga a resincronizar
		demux.feed(b.data(), 100);
		demux.feed(b.data() + 100, b.size() - 100);
		demux.feed(a.data(), a.size());
		CHECK(got.size() == 3, "estados %zu", got.size());
		if (got.size() == 3) {
			CHECK(got[0] == small && got[2] == small, "estado corto");
			CHECK(got[1] == big, "estado largo (%zu)", got[1].size());
		}
		// firma incorrecta: se ignora
		auto bad = statePackets(small, cc);
		bad[4] = 'X';
		demux.feed(bad.data(), bad.size());
		CHECK(got.size() == 3, "estado con firma mala aceptado");
	}

	// 3. Link: servidor local que envia la muestra con estado y recibe un comando.
	{
		const int server = socket(AF_INET, SOCK_STREAM, 0);
		int one = 1;
		setsockopt(server, SOL_SOCKET, SO_REUSEADDR, &one, sizeof(one));
		sockaddr_in addr = {};
		addr.sin_family = AF_INET;
		addr.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
		addr.sin_port = 0;
		CHECK(bind(server, reinterpret_cast<sockaddr *>(&addr), sizeof(addr)) == 0, "bind");
		socklen_t len = sizeof(addr);
		getsockname(server, reinterpret_cast<sockaddr *>(&addr), &len);
		listen(server, 1);
		const int port = ntohs(addr.sin_port);
		std::string received;
		std::thread srv([&] {
			const int c = accept(server, nullptr, nullptr);
			uint8_t cc = 0;
			const auto st = statePackets("{\"v\":1,\"name\":\"Prueba\",\"zoom\":1}", cc);
			send(c, st.data(), st.size(), MSG_NOSIGNAL);
			send(c, ts.data(), ts.size(), MSG_NOSIGNAL);
			char buf[256];
			timeval tv = {3, 0};
			setsockopt(c, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));
			while (received.find('\n') == std::string::npos) {
				const ssize_t n = recv(c, buf, sizeof(buf), 0);
				if (n <= 0)
					break;
				received.append(buf, static_cast<size_t>(n));
			}
			close(c);
		});
		podcam::Link link;
		std::atomic<int> video{0}, connects{0}, disconnects{0};
		link.onVideo = [&](const uint8_t *, size_t, int64_t) { video++; };
		link.onConnection = [&](bool on) { (on ? connects : disconnects)++; };
		podcam::registerLink(&link);
		link.start(podcam::hostConnector("127.0.0.1", port));
		podcam::Snapshot snap;
		for (int i = 0; i < 100; i++) {
			snap = podcam::snapshot();
			if (snap.connected && !snap.state.empty() && video.load() >= 25)
				break;
			std::this_thread::sleep_for(std::chrono::milliseconds(20));
		}
		CHECK(snap.hasSource && snap.connected, "link conectado");
		CHECK(snap.state.find("Prueba") != std::string::npos, "estado '%s'", snap.state.c_str());
		CHECK(video.load() >= 25, "video por link %d", video.load());
		CHECK(podcam::sendCommand("{\"cmd\":\"zoom\",\"value\":2.00}"), "enviar comando");
		srv.join();
		CHECK(received == "{\"cmd\":\"zoom\",\"value\":2.00}\n", "comando recibido '%s'", received.c_str());
		for (int i = 0; i < 100 && disconnects.load() == 0; i++)
			std::this_thread::sleep_for(std::chrono::milliseconds(20));
		CHECK(connects.load() == 1 && disconnects.load() == 1, "conexiones %d/%d", connects.load(),
		      disconnects.load());
		podcam::unregisterLink(&link);
		link.stop();
		close(server);
		CHECK(!podcam::snapshot().hasSource, "registro vacio");
	}

	testConnectors();

	printf(failures ? "FALLARON %d comprobaciones\n" : "OK\n", failures);
	return failures ? 1 : 0;
}

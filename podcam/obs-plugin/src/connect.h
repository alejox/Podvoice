// Formas de llegar al celular sin depender de la app Podcam del computador:
// iPhone por cable (usbmuxd), Android por cable (servidor adb), WiFi (Bonjour o IP) y,
// si esta abierta, la app Podcam de este computador.
#pragma once
#include <atomic>
#include <cstdint>
#include <functional>
#include <string>

namespace podcam {

constexpr int kPhonePort = 4747; // puerto del celular
constexpr int kAppPort = 4748;   // reenvio de la app Podcam del computador

// Devuelve un socket conectado (o -1) y, en `via`, por donde se llego ("USB", "WiFi"...).
using Connector = std::function<intptr_t(const std::atomic<bool> &stop, std::string &via)>;

void closeSocket(intptr_t s);
// Espera a que el socket se pueda leer o escribir. >0 listo, 0 tiempo agotado, <0 error.
int waitSocket(intptr_t s, bool forWrite, int ms);
bool sendAll(intptr_t s, const void *data, size_t size, int timeoutMs);
bool recvAll(intptr_t s, void *data, size_t size, int timeoutMs);

intptr_t connectTcp(const std::string &host, int port, const std::atomic<bool> &stop);
// iPhone por cable. `endpoint` vacio = el usbmuxd del sistema.
intptr_t connectUsbmux(int port, const std::atomic<bool> &stop, const std::string &endpoint = "");
// Android por cable con depuracion USB, a traves del servidor adb si esta en marcha.
intptr_t connectAdb(int port, const std::atomic<bool> &stop, int adbPort = 5037);
// Celular anunciado en la red local (_podcam._tcp). Solo macOS por ahora.
bool findBonjour(std::string &host, int &port, const std::atomic<bool> &stop);

// Prueba, en orden: iPhone por cable, Android por cable, WiFi (Bonjour) y la app Podcam de este computador.
Connector autoConnector();
Connector hostConnector(const std::string &host, int port);

} // namespace podcam

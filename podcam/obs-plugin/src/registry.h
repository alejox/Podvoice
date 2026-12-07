// Fuentes Podcam activas: el dock las usa para leer el estado del celular y enviar comandos.
#pragma once
#include <cstdint>
#include <string>

namespace podcam {

class Link;

void registerLink(Link *link);
void unregisterLink(Link *link);

struct Snapshot {
	bool hasSource = false;  // hay al menos una fuente Podcam
	bool connected = false;  // esta recibiendo video
	std::string state;       // JSON del celular (vacio si no hay)
	std::string via;         // "USB", "WiFi" o "app Podcam"
	uint64_t generation = 0; // cambia cuando cambia `state`
};

// Estado de la primera fuente conectada (o de la primera, si ninguna lo esta).
Snapshot snapshot();
bool sendCommand(const std::string &jsonLine);

} // namespace podcam

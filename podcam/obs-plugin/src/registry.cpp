#include "registry.h"

#include <algorithm>
#include <mutex>
#include <vector>

#include "link.h"

namespace podcam {

static std::mutex g_mutex;
static std::vector<Link *> g_links;

void registerLink(Link *link)
{
	std::lock_guard<std::mutex> lock(g_mutex);
	g_links.push_back(link);
}

void unregisterLink(Link *link)
{
	std::lock_guard<std::mutex> lock(g_mutex);
	g_links.erase(std::remove(g_links.begin(), g_links.end(), link), g_links.end());
}

static Link *pick()
{
	for (Link *l : g_links)
		if (l->connected())
			return l;
	return g_links.empty() ? nullptr : g_links.front();
}

Snapshot snapshot()
{
	std::lock_guard<std::mutex> lock(g_mutex);
	Snapshot s;
	if (Link *l = pick()) {
		s.hasSource = true;
		s.connected = l->connected();
		s.state = l->state(&s.generation);
		s.via = l->via();
	}
	return s;
}

bool sendCommand(const std::string &jsonLine)
{
	std::lock_guard<std::mutex> lock(g_mutex);
	Link *l = pick();
	return l && l->send(jsonLine);
}

} // namespace podcam

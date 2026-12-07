#include "registry.h"

#include <algorithm>
#include <mutex>
#include <vector>

#include "link.h"

namespace podcam {

static std::mutex g_mutex;
static std::vector<Link *> g_links;
static std::vector<void *> g_sources; // en paralelo con g_links

void registerLink(Link *link, void *source)
{
	std::lock_guard<std::mutex> lock(g_mutex);
	g_links.push_back(link);
	g_sources.push_back(source);
}

void unregisterLink(Link *link)
{
	std::lock_guard<std::mutex> lock(g_mutex);
	for (size_t i = 0; i < g_links.size(); i++) {
		if (g_links[i] == link) {
			g_links.erase(g_links.begin() + static_cast<std::ptrdiff_t>(i));
			g_sources.erase(g_sources.begin() + static_cast<std::ptrdiff_t>(i));
			break;
		}
	}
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

void withSource(const std::function<void(void *)> &fn)
{
	std::lock_guard<std::mutex> lock(g_mutex);
	Link *l = pick();
	if (!l)
		return;
	for (size_t i = 0; i < g_links.size(); i++)
		if (g_links[i] == l && g_sources[i])
			fn(g_sources[i]);
}

} // namespace podcam

// Plugin de OBS: fuente "Podcam" (video y audio del celular) y dock de control de la camara.
#include <obs-module.h>
#include <util/platform.h>

#include <memory>
#include <mutex>
#include <string>
#include <vector>

#include "adjust.h"
#include "decoder.h"
#include "link.h"
#include "registry.h"

OBS_DECLARE_MODULE()
OBS_MODULE_AUTHOR("Podvoice")

MODULE_EXPORT const char *obs_module_name(void)
{
	return "Podcam";
}

MODULE_EXPORT const char *obs_module_description(void)
{
	return "Usa la camara y el microfono del celular (app Podcam) como fuente de OBS.";
}

extern "C" void podcam_dock_register(void); // dock.cpp

namespace {

struct PodcamSource {
	obs_source_t *source = nullptr;
	podcam::Link link;
	std::mutex decoderMutex; // los decodificadores se recrean al reconectar o cambiar ajustes
	std::unique_ptr<podcam::VideoDecoder> video;
	std::unique_ptr<podcam::AudioDecoder> audio;
	bool hardware = true;
	bool manual = false;     // IP escrita a mano en vez de busqueda automatica
	bool keepAlive = false;  // seguir conectado aunque la fuente no se este mostrando
	bool showing = false;
	bool running = false;
	std::string host;

	// Ajustes de imagen (los cambia la interfaz; los aplica el hilo que decodifica).
	std::mutex adjustMutex;
	podcam::Adjust adjust;
	podcam::AdjustTables tables;
	std::vector<uint8_t> uvScratch; // U y V intercalados cuando el frame llega en I420
	std::vector<uint8_t> adjusted;  // frame NV12 ya ajustado

	bool applyAdjust(const AVFrame *f, struct obs_source_frame &frame);
	void startLink();
	void stopLink();

	void makeDecoders();
	void outputVideo(const AVFrame *f);
	void outputAudio(const AVFrame *f, int64_t pts);
};

uint64_t toNs(int64_t pts90k)
{
	return static_cast<uint64_t>(pts90k) * 100000ULL / 9ULL;
}

void PodcamSource::makeDecoders()
{
	std::lock_guard<std::mutex> lock(decoderMutex);
	video = std::make_unique<podcam::VideoDecoder>(hardware);
	audio = std::make_unique<podcam::AudioDecoder>();
	video->onFrame = [this](const AVFrame *f) { outputVideo(f); };
	audio->onFrame = [this](const AVFrame *f, int64_t pts) { outputAudio(f, pts); };
}

// Aplica los ajustes de imagen. Devuelve true si `frame` quedo apuntando al frame ajustado (NV12).
bool PodcamSource::applyAdjust(const AVFrame *f, struct obs_source_frame &frame)
{
	podcam::Adjust a;
	{
		std::lock_guard<std::mutex> lock(adjustMutex);
		a = adjust;
	}
	if (f->width <= 0 || f->height <= 0)
		return false;
	const uint32_t w = static_cast<uint32_t>(f->width), h = static_cast<uint32_t>(f->height);
	if (!tables.Prepare(a, w, h))
		return false; // todo en neutro: el frame pasa tal cual, sin copias
	const uint8_t *uv = f->data[1];
	size_t uvPitch = static_cast<size_t>(f->linesize[1]);
	if (f->format != AV_PIX_FMT_NV12) {
		const size_t cw = w / 2, ch = h / 2;
		uvScratch.resize(static_cast<size_t>(w) * ch);
		for (size_t y = 0; y < ch; y++) {
			const uint8_t *su = f->data[1] + y * static_cast<size_t>(f->linesize[1]);
			const uint8_t *sv = f->data[2] + y * static_cast<size_t>(f->linesize[2]);
			uint8_t *d = uvScratch.data() + y * w;
			for (size_t x = 0; x < cw; x++) {
				d[2 * x] = su[x];
				d[2 * x + 1] = sv[x];
			}
		}
		uv = uvScratch.data();
		uvPitch = w;
	}
	adjusted.resize(static_cast<size_t>(w) * h * 3 / 2);
	uint8_t *dy = adjusted.data();
	uint8_t *duv = dy + static_cast<size_t>(w) * h;
	tables.Apply(f->data[0], static_cast<size_t>(f->linesize[0]), uv, uvPitch, dy, duv);
	frame.data[0] = dy;
	frame.data[1] = duv;
	frame.data[2] = nullptr;
	frame.linesize[0] = w;
	frame.linesize[1] = w;
	frame.linesize[2] = 0;
	frame.format = VIDEO_FORMAT_NV12;
	return true;
}

void PodcamSource::outputVideo(const AVFrame *f)
{
	enum video_format format;
	switch (f->format) {
	case AV_PIX_FMT_YUV420P:
	case AV_PIX_FMT_YUVJ420P:
		format = VIDEO_FORMAT_I420;
		break;
	case AV_PIX_FMT_NV12:
		format = VIDEO_FORMAT_NV12;
		break;
	default:
		return;
	}
	struct obs_source_frame frame = {};
	const int planes = format == VIDEO_FORMAT_I420 ? 3 : 2;
	for (int i = 0; i < planes; i++) {
		if (!f->data[i] || f->linesize[i] <= 0)
			return;
		frame.data[i] = f->data[i];
		frame.linesize[i] = static_cast<uint32_t>(f->linesize[i]);
	}
	frame.width = static_cast<uint32_t>(f->width);
	frame.height = static_cast<uint32_t>(f->height);
	frame.format = format;
	if (applyAdjust(f, frame))
		format = VIDEO_FORMAT_NV12;
	const int64_t pts = f->pts != AV_NOPTS_VALUE ? f->pts : f->best_effort_timestamp;
	frame.timestamp = pts != AV_NOPTS_VALUE ? toNs(pts) : os_gettime_ns();
	const bool full = f->color_range == AVCOL_RANGE_JPEG || f->format == AV_PIX_FMT_YUVJ420P;
	frame.full_range = full;
	// Los celulares graban en BT.709 salvo en resoluciones bajas sin marcar.
	const bool bt601 = f->colorspace == AVCOL_SPC_BT470BG || f->colorspace == AVCOL_SPC_SMPTE170M ||
			   (f->colorspace == AVCOL_SPC_UNSPECIFIED && f->height < 720);
	video_format_get_parameters_for_format(bt601 ? VIDEO_CS_601 : VIDEO_CS_709,
					       full ? VIDEO_RANGE_FULL : VIDEO_RANGE_PARTIAL, format,
					       frame.color_matrix, frame.color_range_min, frame.color_range_max);
	obs_source_output_video(source, &frame);
}

void PodcamSource::outputAudio(const AVFrame *f, int64_t pts)
{
#if LIBAVUTIL_VERSION_MAJOR >= 58 || (LIBAVUTIL_VERSION_MAJOR == 57 && LIBAVUTIL_VERSION_MINOR >= 28)
	const int channels = f->ch_layout.nb_channels;
#else
	const int channels = f->channels;
#endif
	if (channels < 1 || channels > 2 || f->nb_samples <= 0)
		return;
	struct obs_source_audio audio_out = {};
	for (int c = 0; c < channels; c++)
		audio_out.data[c] = f->data[c];
	audio_out.frames = static_cast<uint32_t>(f->nb_samples);
	audio_out.speakers = channels == 1 ? SPEAKERS_MONO : SPEAKERS_STEREO;
	audio_out.format = AUDIO_FORMAT_FLOAT_PLANAR;
	audio_out.samples_per_sec = static_cast<uint32_t>(f->sample_rate);
	audio_out.timestamp = pts >= 0 ? toNs(pts) : os_gettime_ns();
	obs_source_output_audio(source, &audio_out);
}

const char *sourceName(void *)
{
	return "Podcam";
}

void PodcamSource::startLink()
{
	if (running)
		return;
	if (manual && host.empty())
		return;
	makeDecoders();
	link.start(manual ? podcam::hostConnector(host, podcam::kPhonePort) : podcam::autoConnector());
	running = true;
}

void PodcamSource::stopLink()
{
	if (!running)
		return;
	link.stop();
	running = false;
	{
		// Suelta los decodificadores (y su memoria) mientras la fuente no se usa.
		std::lock_guard<std::mutex> lock(decoderMutex);
		video.reset();
		audio.reset();
	}
	obs_source_output_video(source, nullptr);
}

void sourceUpdate(void *data, obs_data_t *settings)
{
	auto *s = static_cast<PodcamSource *>(data);
	const bool manual = obs_data_get_int(settings, "mode") == 1;
	std::string host = manual ? obs_data_get_string(settings, "host") : "";
	while (!host.empty() && (host.back() == ' ' || host.back() == '\n'))
		host.pop_back();
	while (!host.empty() && host.front() == ' ')
		host.erase(host.begin());
	const bool hardware = obs_data_get_bool(settings, "hardware");
	const bool keepAlive = obs_data_get_bool(settings, "keep_alive");
	obs_source_set_async_unbuffered(s->source, obs_data_get_bool(settings, "low_latency"));
	{
		podcam::Adjust a;
		a.exp = static_cast<int32_t>(obs_data_get_int(settings, "adj_exp"));
		a.con = static_cast<int32_t>(obs_data_get_int(settings, "adj_con"));
		a.sat = static_cast<int32_t>(obs_data_get_int(settings, "adj_sat"));
		a.temp = static_cast<int32_t>(obs_data_get_int(settings, "adj_temp"));
		a.tint = static_cast<int32_t>(obs_data_get_int(settings, "adj_tint"));
		a.vignette = static_cast<int32_t>(obs_data_get_int(settings, "adj_vignette"));
		a.zoomPermille = static_cast<int32_t>(obs_data_get_int(settings, "adj_zoom"));
		a.mirror = obs_data_get_bool(settings, "adj_mirror") ? 1 : 0;
		a.rotate = static_cast<int32_t>(obs_data_get_int(settings, "adj_rotate"));
		a = podcam::SanitizeAdjust(a);
		std::lock_guard<std::mutex> lock(s->adjustMutex);
		s->adjust = a;
	}

	const bool changed = manual != s->manual || host != s->host || hardware != s->hardware;
	s->manual = manual;
	s->host = host;
	s->hardware = hardware;
	s->keepAlive = keepAlive;
	if (changed)
		s->stopLink();
	if (s->showing || s->keepAlive)
		s->startLink();
	else
		s->stopLink();
}

void sourceShow(void *data)
{
	auto *s = static_cast<PodcamSource *>(data);
	s->showing = true;
	s->startLink();
}

void sourceHide(void *data)
{
	auto *s = static_cast<PodcamSource *>(data);
	s->showing = false;
	if (!s->keepAlive)
		s->stopLink();
}

void *sourceCreate(obs_data_t *settings, obs_source_t *source)
{
	auto *s = new PodcamSource();
	s->source = source;
	s->link.onVideo = [s](const uint8_t *d, size_t n, int64_t pts) {
		std::lock_guard<std::mutex> lock(s->decoderMutex);
		if (s->video)
			s->video->decode(d, n, pts);
	};
	s->link.onAudio = [s](const uint8_t *d, size_t n, int64_t pts) {
		std::lock_guard<std::mutex> lock(s->decoderMutex);
		if (s->audio)
			s->audio->decode(d, n, pts);
	};
	s->link.onConnection = [s](bool connected) {
		if (connected) {
			// flujo nuevo: decodificadores limpios (el hilo de la conexion es el unico que decodifica)
			s->makeDecoders();
		} else {
			obs_source_output_video(s->source, nullptr); // quita la ultima imagen
		}
	};
	podcam::registerLink(&s->link, source);
	s->showing = obs_source_showing(source);
	sourceUpdate(s, settings);
	return s;
}

void sourceDestroy(void *data)
{
	auto *s = static_cast<PodcamSource *>(data);
	podcam::unregisterLink(&s->link);
	s->stopLink();
	delete s;
}

void sourceDefaults(obs_data_t *settings)
{
	obs_data_set_default_int(settings, "mode", 0);
	obs_data_set_default_string(settings, "host", "");
	obs_data_set_default_bool(settings, "hardware", true);
	obs_data_set_default_bool(settings, "low_latency", true);
	obs_data_set_default_bool(settings, "keep_alive", false);
	for (const char *key : {"adj_exp", "adj_con", "adj_sat", "adj_temp", "adj_tint", "adj_vignette", "adj_rotate"})
		obs_data_set_default_int(settings, key, 0);
	obs_data_set_default_int(settings, "adj_zoom", 1000);
	obs_data_set_default_bool(settings, "adj_mirror", false);
}

bool modeChanged(obs_properties_t *props, obs_property_t *, obs_data_t *settings)
{
	const bool direct = obs_data_get_int(settings, "mode") == 1;
	obs_property_set_visible(obs_properties_get(props, "host"), direct);
	obs_property_set_visible(obs_properties_get(props, "help_app"), !direct);
	obs_property_set_visible(obs_properties_get(props, "help_direct"), direct);
	return true;
}

obs_properties_t *sourceProperties(void *)
{
	obs_properties_t *props = obs_properties_create();
	obs_property_t *mode = obs_properties_add_list(props, "mode", "Conexion", OBS_COMBO_TYPE_LIST,
						       OBS_COMBO_FORMAT_INT);
	obs_property_list_add_int(mode, "Automatica (cable USB o WiFi)", 0);
	obs_property_list_add_int(mode, "WiFi, escribiendo la IP del celular", 1);
	obs_property_set_modified_callback(mode, modeChanged);
	obs_properties_add_text(props, "host", "IP del celular", OBS_TEXT_DEFAULT);
	obs_properties_add_text(props, "help_app",
				"Abre Podcam en el celular y pulsa Iniciar. Se conecta solo, por cable o por WiFi; "
				"no hace falta abrir Podcam en el computador.",
				OBS_TEXT_INFO);
	obs_properties_add_text(props, "help_direct",
				"Escribe la IP que muestra la app del celular.",
				OBS_TEXT_INFO);
	obs_properties_add_bool(props, "hardware", "Decodificar con la tarjeta grafica");
	obs_properties_add_bool(props, "low_latency", "Baja latencia (sin bufer)");
	obs_properties_add_bool(props, "keep_alive", "Seguir conectado cuando la fuente no se ve");

	// Los mismos ajustes del dock "Podcam" (se guardan con la fuente).
	obs_properties_t *image = obs_properties_create();
	obs_properties_add_int_slider(image, "adj_exp", "Exposicion", -100, 100, 1);
	obs_properties_add_int_slider(image, "adj_con", "Contraste", -100, 100, 1);
	obs_properties_add_int_slider(image, "adj_sat", "Saturacion", -100, 100, 1);
	obs_properties_add_int_slider(image, "adj_temp", "Temperatura", -100, 100, 1);
	obs_properties_add_int_slider(image, "adj_tint", "Tinte", -100, 100, 1);
	obs_properties_add_int_slider(image, "adj_vignette", "Vineta", 0, 100, 1);
	obs_properties_add_int_slider(image, "adj_zoom", "Zoom digital (1000 = 1x)", 1000, 4000, 50);
	obs_properties_add_bool(image, "adj_mirror", "Espejo");
	obs_property_t *rot = obs_properties_add_list(image, "adj_rotate", "Giro", OBS_COMBO_TYPE_LIST, OBS_COMBO_FORMAT_INT);
	obs_property_list_add_int(rot, "Sin giro", 0);
	obs_property_list_add_int(rot, "90 grados", 90);
	obs_property_list_add_int(rot, "180 grados", 180);
	obs_property_list_add_int(rot, "270 grados", 270);
	obs_properties_add_group(props, "image", "Imagen", OBS_GROUP_NORMAL, image);
	obs_properties_add_text(props, "help_dock",
				"La camara, la resolucion y estos ajustes tambien estan en el panel Podcam (menu Paneles).",
				OBS_TEXT_INFO);
	return props;
}

} // namespace

bool obs_module_load(void)
{
	struct obs_source_info info = {};
	info.id = "podcam_source";
	info.type = OBS_SOURCE_TYPE_INPUT;
	info.output_flags = OBS_SOURCE_ASYNC_VIDEO | OBS_SOURCE_AUDIO | OBS_SOURCE_DO_NOT_DUPLICATE;
	info.icon_type = OBS_ICON_TYPE_CAMERA;
	info.get_name = sourceName;
	info.create = sourceCreate;
	info.destroy = sourceDestroy;
	info.update = sourceUpdate;
	info.show = sourceShow;
	info.hide = sourceHide;
	info.get_defaults = sourceDefaults;
	info.get_properties = sourceProperties;
	obs_register_source(&info);
	podcam_dock_register();
	blog(LOG_INFO, "[podcam] plugin cargado (version %s)", PODCAM_PLUGIN_VERSION);
	return true;
}

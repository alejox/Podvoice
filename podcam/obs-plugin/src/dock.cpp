#include "dock.h"

#include <QCheckBox>
#include <QComboBox>
#include <QDesktopServices>
#include <QFrame>
#include <QMessageBox>
#include <QScrollArea>
#include <QSettings>
#include <QUrl>
#include <QHBoxLayout>
#include <QJsonArray>
#include <QJsonDocument>
#include <QJsonObject>
#include <QLabel>
#include <QLocale>
#include <QPushButton>
#include <QSignalBlocker>
#include <QSlider>
#include <QTimer>
#include <QVBoxLayout>
#include <QAbstractItemView>

#include <cmath>

#include <obs-frontend-api.h>
#include <obs-module.h>

#include "registry.h"
#include "updater.h"

static QString zoomLabel(double z)
{
	// 0,5x  1x  2x  (sin decimales cuando es entero)
	const bool whole = std::fabs(z - std::round(z)) < 0.05;
	return QLocale(QLocale::Spanish).toString(z, 'f', whole ? 0 : 1) + QStringLiteral("×");
}

PodcamDock::PodcamDock(QWidget *parent) : QWidget(parent)
{
	auto *root = new QVBoxLayout(this);
	root->setContentsMargins(10, 10, 10, 10);
	root->setSpacing(8);

	status_ = new QLabel(this);
	status_->setStyleSheet(QStringLiteral("font-weight: 600;"));
	detail_ = new QLabel(this);
	detail_->setWordWrap(true);
	root->addWidget(status_);
	root->addWidget(detail_);
	buildUpdateBanner(root);

	controls_ = new QWidget(this);
	auto *box = new QVBoxLayout(controls_);
	box->setContentsMargins(0, 4, 0, 0);
	box->setSpacing(8);

	camera_ = new QPushButton(QStringLiteral("Trasera"), controls_);
	camera_->setToolTip(QStringLiteral("Cambiar entre la cámara trasera y la frontal"));
	connect(camera_, &QPushButton::clicked, this, [this] { sendText("camera", backCamera_ ? "front" : "back"); });
	box->addWidget(camera_);

	zoomRow_ = new QWidget(controls_);
	zoomLayout_ = new QHBoxLayout(zoomRow_);
	zoomLayout_->setContentsMargins(0, 0, 0, 0);
	zoomLayout_->setSpacing(4);
	box->addWidget(zoomRow_);

	auto *sliderRow = new QHBoxLayout();
	sliderRow->addWidget(new QLabel(QStringLiteral("Zoom"), controls_));
	zoomSlider_ = new QSlider(Qt::Horizontal, controls_);
	zoomSlider_->setRange(50, 800); // centesimas
	zoomSlider_->setTracking(true);
	zoomValue_ = new QLabel(QStringLiteral("1×"), controls_);
	zoomValue_->setMinimumWidth(40);
	zoomValue_->setAlignment(Qt::AlignRight | Qt::AlignVCenter);
	sliderRow->addWidget(zoomSlider_, 1);
	sliderRow->addWidget(zoomValue_);
	box->addLayout(sliderRow);
	connect(zoomSlider_, &QSlider::valueChanged, this, [this](int v) {
		zoomValue_->setText(zoomLabel(v / 100.0));
		sendZoom(v / 100.0);
	});

	auto *toggles = new QHBoxLayout();
	torch_ = new QPushButton(QStringLiteral("Linterna"), controls_);
	mic_ = new QPushButton(QStringLiteral("Micrófono"), controls_);
	pause_ = new QPushButton(QStringLiteral("Pausar video"), controls_);
	for (QPushButton *b : {torch_, mic_, pause_}) {
		b->setCheckable(true);
		toggles->addWidget(b);
	}
	box->addLayout(toggles);
	connect(torch_, &QPushButton::clicked, this, [this](bool on) { sendBool("torch", on); });
	connect(mic_, &QPushButton::clicked, this, [this](bool on) { sendBool("mic", on); });
	connect(pause_, &QPushButton::clicked, this, [this](bool on) { sendBool("pause", on); });

	auto *focusRow = new QHBoxLayout();
	focusRow->addWidget(new QLabel(QStringLiteral("Enfoque"), controls_));
	focusAuto_ = new QPushButton(QStringLiteral("Auto"), controls_);
	focusManual_ = new QPushButton(QStringLiteral("Manual"), controls_);
	focusAuto_->setCheckable(true);
	focusManual_->setCheckable(true);
	focusManual_->setToolTip(QStringLiteral("Deja el enfoque fijo donde está ahora"));
	focusRow->addStretch(1);
	focusRow->addWidget(focusAuto_);
	focusRow->addWidget(focusManual_);
	box->addLayout(focusRow);
	focusPosRow_ = new QWidget(controls_);
	auto *posRow = new QHBoxLayout(focusPosRow_);
	posRow->setContentsMargins(0, 0, 0, 0);
	posRow->addWidget(new QLabel(QStringLiteral("Cerca"), focusPosRow_));
	focusPos_ = new QSlider(Qt::Horizontal, focusPosRow_);
	focusPos_->setRange(0, 100);
	focusPos_->setToolTip(QStringLiteral("Enfoque manual: mueve el lente del celular"));
	posRow->addWidget(focusPos_, 1);
	posRow->addWidget(new QLabel(QStringLiteral("Lejos"), focusPosRow_));
	focusPosRow_->hide();
	box->addWidget(focusPosRow_);
	focusHint_ = new QLabel(controls_);
	focusHint_->setWordWrap(true);
	focusHint_->setEnabled(false); // texto atenuado
	focusHint_->hide();
	box->addWidget(focusHint_);
	focusSend_ = new QTimer(this);
	focusSend_->setSingleShot(true);
	focusSend_->setInterval(50);
	connect(focusSend_, &QTimer::timeout, this, [this] {
		const QString number = QString::number(focusPos_->value() / 100.0, 'f', 2);
		podcam::sendCommand("{\"cmd\":\"focusPos\",\"value\":" + number.toStdString() + "}");
	});
	connect(focusPos_, &QSlider::valueChanged, this, [this] {
		focusTouched_.start();
		if (!focusSend_->isActive())
			focusSend_->start();
	});
	connect(focusAuto_, &QPushButton::clicked, this, [this] { sendText("focus", "auto"); });
	connect(focusManual_, &QPushButton::clicked, this, [this] { sendText("focus", "manual"); });

	lock_ = new QCheckBox(QStringLiteral("Bloquear exposición y blancos"), controls_);
	box->addWidget(lock_);
	connect(lock_, &QCheckBox::clicked, this, [this](bool on) { sendBool("lock", on); });

	buildVideoSection(box);
	root->addWidget(controls_);
	buildImageSection(root);
	root->addStretch(1);
	auto *version = new QLabel(QStringLiteral("Podcam para OBS ") + QStringLiteral(PODCAM_PLUGIN_VERSION), this);
	version->setEnabled(false);
	version->setAlignment(Qt::AlignRight);
	root->addWidget(version);

	timer_ = new QTimer(this);
	connect(timer_, &QTimer::timeout, this, &PodcamDock::refresh);
	timer_->start(250);
	refresh();

	// Actualizador: primera consulta poco despues de abrir OBS y luego cada 6 horas.
	updater_ = new PodcamUpdater(QStringLiteral(PODCAM_PLUGIN_VERSION),
				     QString::fromUtf8(obs_get_module_binary_path(obs_current_module())), this);
	connect(updater_, &PodcamUpdater::available, this, [this](const QString &, const QStringList &) { showUpdate(true); });
	connect(updater_, &PodcamUpdater::justUpdated, this, [this](const QString &version, const QStringList &notes) {
		QString text = QStringLiteral("Podcam para OBS se actualizó a la versión %1.").arg(version);
		if (!notes.isEmpty())
			text += QStringLiteral("\n\nNovedades:\n• ") + notes.join(QStringLiteral("\n• "));
		QMessageBox::information(window(), QStringLiteral("Podcam actualizado"), text);
	});
	connect(updater_, &PodcamUpdater::installFinished, this, [this](bool ok, const QString &message) {
		showUpdate(false);
		if (ok)
			QMessageBox::information(window(), QStringLiteral("Podcam"), message);
		else
			QMessageBox::warning(window(), QStringLiteral("Podcam"), message);
	});
	QTimer::singleShot(6000, updater_, [this] { updater_->check(); });
	auto *again = new QTimer(this);
	connect(again, &QTimer::timeout, updater_, [this] { updater_->check(); });
	again->start(6 * 60 * 60 * 1000);
}

void PodcamDock::showEvent(QShowEvent *event)
{
	QWidget::showEvent(event);
	first_ = true;
	refresh();
	timer_->start(250);
}

void PodcamDock::hideEvent(QHideEvent *event)
{
	QWidget::hideEvent(event);
	timer_->stop(); // con el panel cerrado no se consulta nada
}

// ---------------------------------------------------------------- actualizaciones

void PodcamDock::buildUpdateBanner(QVBoxLayout *root)
{
	banner_ = new QFrame(this);
	banner_->setFrameShape(QFrame::StyledPanel);
	auto *b = new QVBoxLayout(banner_);
	b->setContentsMargins(8, 8, 8, 8);
	b->setSpacing(6);
	bannerTitle_ = new QLabel(banner_);
	bannerTitle_->setStyleSheet(QStringLiteral("font-weight: 600;"));
	bannerTitle_->setWordWrap(true);
	bannerNotes_ = new QLabel(banner_);
	bannerNotes_->setWordWrap(true);
	bannerButton_ = new QPushButton(banner_);
	b->addWidget(bannerTitle_);
	b->addWidget(bannerNotes_);
	b->addWidget(bannerButton_);
	connect(bannerButton_, &QPushButton::clicked, this, [this] { startInstall(); });
	banner_->hide();
	root->addWidget(banner_);
}

void PodcamDock::startInstall()
{
	if (!updater_ || updater_->installed())
		return;
	if (!updater_->canInstall()) {
		QDesktopServices::openUrl(QUrl(QStringLiteral("https://github.com/alejox/Podvoice/releases/tag/podcam-latest")));
		return;
	}
	updater_->install();
	showUpdate(false);
}

void PodcamDock::showUpdate(bool prompt)
{
	const QString version = updater_->latestVersion();
	if (version.isEmpty())
		return;
	const QStringList notes = updater_->notes();
	const QString list = notes.isEmpty() ? QString() : QStringLiteral("• ") + notes.join(QStringLiteral("\n• "));
	bannerNotes_->setText(list);
	bannerNotes_->setVisible(!list.isEmpty());
	if (updater_->installed()) {
		bannerTitle_->setText(QStringLiteral("Podcam %1 instalado: reinicia OBS para usarlo").arg(version));
		bannerButton_->hide();
	} else if (updater_->busy()) {
		bannerTitle_->setText(QStringLiteral("Descargando Podcam %1…").arg(version));
		bannerButton_->setEnabled(false);
		bannerButton_->setText(QStringLiteral("Actualizando…"));
	} else {
		bannerTitle_->setText(QStringLiteral("Actualización disponible: Podcam %1").arg(version));
		bannerButton_->setEnabled(true);
		bannerButton_->setVisible(true);
		bannerButton_->setText(updater_->canInstall() ? QStringLiteral("Actualizar ahora") : QStringLiteral("Ver la descarga"));
	}
	banner_->show();
	if (!prompt || updater_->busy() || updater_->installed())
		return;

	// Se pregunta una sola vez por version; despues queda el aviso en el panel.
	QSettings settings(QSettings::IniFormat, QSettings::UserScope, QStringLiteral("Podvoice"), QStringLiteral("PodcamOBS"));
	if (settings.value(QStringLiteral("promptedVersion")).toString() == version)
		return;
	settings.setValue(QStringLiteral("promptedVersion"), version);
	QMessageBox box(window());
	box.setIcon(QMessageBox::Information);
	box.setWindowTitle(QStringLiteral("Actualización de Podcam"));
	box.setText(QStringLiteral("Hay una actualización disponible del plugin Podcam para OBS: versión %1 (tienes la %2).")
			    .arg(version, QStringLiteral(PODCAM_PLUGIN_VERSION)));
	if (!list.isEmpty())
		box.setInformativeText(QStringLiteral("Novedades:\n") + list);
	QPushButton *now = box.addButton(updater_->canInstall() ? QStringLiteral("Actualizar ahora") : QStringLiteral("Ver la descarga"),
					 QMessageBox::AcceptRole);
	box.addButton(QStringLiteral("Más tarde"), QMessageBox::RejectRole);
	box.exec();
	if (box.clickedButton() == now)
		startInstall();
}

// ---------------------------------------------------------------- resolucion y calidad

static QString resolutionName(int w, int h)
{
	const int m = std::min(w, h);
	if (m >= 2160)
		return QStringLiteral("4K");
	if (m >= 1440)
		return QStringLiteral("2K");
	return QString::number(m) + QStringLiteral("p");
}

void PodcamDock::buildVideoSection(QVBoxLayout *box)
{
	modeBox_ = new QWidget(controls_);
	auto *grid = new QVBoxLayout(modeBox_);
	grid->setContentsMargins(0, 0, 0, 0);
	grid->setSpacing(6);
	auto *r1 = new QHBoxLayout();
	r1->addWidget(new QLabel(QStringLiteral("Resolución"), modeBox_));
	resolution_ = new QComboBox(modeBox_);
	r1->addWidget(resolution_, 1);
	grid->addLayout(r1);
	auto *r2 = new QHBoxLayout();
	r2->addWidget(new QLabel(QStringLiteral("Calidad"), modeBox_));
	quality_ = new QComboBox(modeBox_);
	quality_->addItem(QStringLiteral("Ahorro"), QStringLiteral("low"));
	quality_->addItem(QStringLiteral("Normal"), QStringLiteral("normal"));
	quality_->addItem(QStringLiteral("Máxima"), QStringLiteral("high"));
	r2->addWidget(quality_, 1);
	grid->addLayout(r2);
	box->addWidget(modeBox_);
	modeHint_ = new QLabel(QStringLiteral("Actualiza la app Podcam del celular para cambiar la resolución desde aquí."), controls_);
	modeHint_->setWordWrap(true);
	modeHint_->hide();
	box->addWidget(modeHint_);
	connect(resolution_, QOverload<int>::of(&QComboBox::activated), this, [this](int i) {
		sendText("resolution", resolution_->itemData(i).toString().toLatin1().constData());
	});
	connect(quality_, QOverload<int>::of(&QComboBox::activated), this, [this](int i) {
		sendText("quality", quality_->itemData(i).toString().toLatin1().constData());
	});
}

void PodcamDock::syncVideoModes(const QJsonObject &st)
{
	const QJsonArray list = st.value(QStringLiteral("resolutions")).toArray();
	const bool supported = !list.isEmpty();
	modeBox_->setVisible(supported);
	modeHint_->setVisible(!supported);
	if (!supported)
		return;
	const QString key = QString::fromUtf8(QJsonDocument(list).toJson(QJsonDocument::Compact));
	if (key != modesKey_) {
		modesKey_ = key;
		const QSignalBlocker block(resolution_);
		resolution_->clear();
		for (const QJsonValue v : list) {
			const QJsonObject o = v.toObject();
			const int w = o.value(QStringLiteral("w")).toInt(), h = o.value(QStringLiteral("h")).toInt();
			const QJsonArray rates = o.value(QStringLiteral("fps")).toArray();
			for (const QJsonValue f : rates) {
				const int fps = f.toInt();
				if (w <= 0 || h <= 0 || fps <= 0)
					continue;
				resolution_->addItem(QStringLiteral("%1 · %2 fps").arg(resolutionName(w, h)).arg(fps),
						     QStringLiteral("%1x%2@%3").arg(w).arg(h).arg(fps));
			}
		}
	}
	if (!resolution_->view()->isVisible()) {
		const QSignalBlocker block(resolution_);
		const QString current = QStringLiteral("%1x%2@%3")
						.arg(st.value(QStringLiteral("width")).toInt())
						.arg(st.value(QStringLiteral("height")).toInt())
						.arg(st.value(QStringLiteral("fps")).toInt());
		resolution_->setCurrentIndex(resolution_->findData(current));
	}
	if (!quality_->view()->isVisible()) {
		const QSignalBlocker block(quality_);
		const int i = quality_->findData(st.value(QStringLiteral("quality")).toString());
		quality_->setCurrentIndex(i);
	}
}

// ---------------------------------------------------------------- imagen

// Referencia a la fuente Podcam elegida (hay que soltarla con obs_source_release) o nullptr.
static obs_source_t *pickedSource()
{
	obs_source_t *ref = nullptr;
	podcam::withSource([&ref](void *p) { ref = obs_source_get_ref(static_cast<obs_source_t *>(p)); });
	return ref;
}

struct Preset {
	const char *name;
	int exp, con, sat, temp, tint;
};
// Los mismos de las apps de escritorio.
static const Preset kPresets[] = {
	{"Natural", 0, 0, 0, 0, 0},
	{"Cálido", 8, 6, 10, 45, 0},
	{"Estudio", 14, 22, -8, -10, 0},
	{"B/N", 4, 18, -100, 0, 0},
};

QSlider *PodcamDock::addAdjustSlider(QVBoxLayout *box, const QString &title, const char *key, int min, int max)
{
	auto *row = new QHBoxLayout();
	auto *label = new QLabel(title, imageBox_);
	label->setMinimumWidth(84);
	auto *slider = new QSlider(Qt::Horizontal, imageBox_);
	slider->setRange(min, max);
	auto *value = new QLabel(imageBox_);
	value->setMinimumWidth(40);
	value->setAlignment(Qt::AlignRight | Qt::AlignVCenter);
	row->addWidget(label);
	row->addWidget(slider, 1);
	row->addWidget(value);
	box->addLayout(row);
	sliders_.push_back({key, slider, value});
	connect(slider, &QSlider::valueChanged, this, [this, key](int v) { setAdjust(key, v); });
	return slider;
}

static QString adjustText(const char *key, int v)
{
	if (QLatin1String(key) == QLatin1String("adj_zoom"))
		return QLocale(QLocale::Spanish).toString(v / 1000.0, 'f', 1) + QStringLiteral("×");
	return (v > 0 && QLatin1String(key) != QLatin1String("adj_vignette") ? QStringLiteral("+") : QString()) + QString::number(v);
}

void PodcamDock::buildImageSection(QVBoxLayout *root)
{
	imageBox_ = new QWidget(this);
	auto *box = new QVBoxLayout(imageBox_);
	box->setContentsMargins(0, 6, 0, 0);
	box->setSpacing(6);
	auto *title = new QLabel(QStringLiteral("Imagen"), imageBox_);
	title->setStyleSheet(QStringLiteral("font-weight: 600;"));
	box->addWidget(title);

	auto *presetRow = new QHBoxLayout();
	presetRow->setSpacing(4);
	for (const Preset &p : kPresets) {
		auto *b = new QPushButton(QString::fromUtf8(p.name), imageBox_);
		b->setCheckable(true);
		presetRow->addWidget(b);
		presets_.push_back(b);
		connect(b, &QPushButton::clicked, this, [this, p] { setPreset(p.exp, p.con, p.sat, p.temp, p.tint); });
	}
	box->addLayout(presetRow);

	addAdjustSlider(box, QStringLiteral("Exposición"), "adj_exp", -100, 100);
	addAdjustSlider(box, QStringLiteral("Contraste"), "adj_con", -100, 100);
	addAdjustSlider(box, QStringLiteral("Saturación"), "adj_sat", -100, 100);
	addAdjustSlider(box, QStringLiteral("Temperatura"), "adj_temp", -100, 100);
	addAdjustSlider(box, QStringLiteral("Tinte"), "adj_tint", -100, 100);
	addAdjustSlider(box, QStringLiteral("Viñeta"), "adj_vignette", 0, 100);
	addAdjustSlider(box, QStringLiteral("Zoom digital"), "adj_zoom", 1000, 4000)->setSingleStep(50);

	auto *geo = new QHBoxLayout();
	mirror_ = new QCheckBox(QStringLiteral("Espejo"), imageBox_);
	rotate_ = new QPushButton(QStringLiteral("Girar"), imageBox_);
	auto *reset = new QPushButton(QStringLiteral("Restablecer"), imageBox_);
	geo->addWidget(mirror_);
	geo->addStretch(1);
	geo->addWidget(rotate_);
	geo->addWidget(reset);
	box->addLayout(geo);
	connect(mirror_, &QCheckBox::clicked, this, [this](bool on) { setAdjust("adj_mirror", on ? 1 : 0); });
	connect(rotate_, &QPushButton::clicked, this, [this] { setAdjust("adj_rotate", (rotation_ + 90) % 360); });
	connect(reset, &QPushButton::clicked, this, [this] { resetImage(); });
	root->addWidget(imageBox_);
}

void PodcamDock::setAdjust(const char *key, int value)
{
	obs_source_t *source = pickedSource();
	if (!source)
		return;
	obs_data_t *d = obs_data_create();
	if (QLatin1String(key) == QLatin1String("adj_mirror"))
		obs_data_set_bool(d, key, value != 0);
	else
		obs_data_set_int(d, key, value);
	obs_source_update(source, d);
	obs_data_release(d);
	obs_source_release(source);
	syncImage();
}

void PodcamDock::setPreset(int exp, int con, int sat, int temp, int tint)
{
	obs_source_t *source = pickedSource();
	if (!source)
		return;
	obs_data_t *d = obs_data_create();
	obs_data_set_int(d, "adj_exp", exp);
	obs_data_set_int(d, "adj_con", con);
	obs_data_set_int(d, "adj_sat", sat);
	obs_data_set_int(d, "adj_temp", temp);
	obs_data_set_int(d, "adj_tint", tint);
	obs_source_update(source, d);
	obs_data_release(d);
	obs_source_release(source);
	syncImage();
}

void PodcamDock::resetImage()
{
	obs_source_t *source = pickedSource();
	if (!source)
		return;
	obs_data_t *d = obs_data_create();
	for (const AdjustSlider &s : sliders_)
		obs_data_set_int(d, s.key, QLatin1String(s.key) == QLatin1String("adj_zoom") ? 1000 : 0);
	obs_data_set_bool(d, "adj_mirror", false);
	obs_data_set_int(d, "adj_rotate", 0);
	obs_source_update(source, d);
	obs_data_release(d);
	obs_source_release(source);
	syncImage();
}

// Pone los controles como estan guardados en la fuente (tambien si se cambiaron en sus propiedades).
void PodcamDock::syncImage()
{
	obs_source_t *source = pickedSource();
	imageBox_->setEnabled(source != nullptr);
	if (!source)
		return;
	obs_data_t *d = obs_source_get_settings(source);
	int values[5] = {0, 0, 0, 0, 0};
	size_t i = 0;
	for (const AdjustSlider &s : sliders_) {
		const int v = static_cast<int>(obs_data_get_int(d, s.key));
		if (i < 5)
			values[i] = v;
		i++;
		if (!s.slider->isSliderDown() && s.slider->value() != v) {
			const QSignalBlocker block(s.slider);
			s.slider->setValue(v);
		}
		s.value->setText(adjustText(s.key, s.slider->value()));
	}
	mirror_->setChecked(obs_data_get_bool(d, "adj_mirror"));
	rotation_ = static_cast<int>(obs_data_get_int(d, "adj_rotate"));
	rotate_->setText(rotation_ == 0 ? QStringLiteral("Girar") : QStringLiteral("Girar (%1°)").arg(rotation_));
	for (size_t p = 0; p < presets_.size(); p++) {
		const Preset &k = kPresets[p];
		presets_[p]->setChecked(values[0] == k.exp && values[1] == k.con && values[2] == k.sat && values[3] == k.temp &&
					values[4] == k.tint);
	}
	obs_data_release(d);
	obs_source_release(source);
}

void PodcamDock::sendBool(const char *cmd, bool value)
{
	podcam::sendCommand(std::string("{\"cmd\":\"") + cmd + "\",\"value\":" + (value ? "true" : "false") + "}");
}

void PodcamDock::sendText(const char *cmd, const char *value)
{
	podcam::sendCommand(std::string("{\"cmd\":\"") + cmd + "\",\"value\":\"" + value + "\"}");
}

void PodcamDock::sendZoom(double value)
{
	// siempre con punto decimal, sin depender del idioma del sistema
	const QString number = QString::number(value, 'f', 2);
	podcam::sendCommand("{\"cmd\":\"zoom\",\"value\":" + number.toStdString() + "}");
}

void PodcamDock::setControlsEnabled(bool on)
{
	controls_->setEnabled(on);
}

void PodcamDock::rebuildZoomButtons(const std::vector<double> &zooms, double current)
{
	if (zooms != zooms_) {
		zooms_ = zooms;
		while (QLayoutItem *item = zoomLayout_->takeAt(0)) {
			delete item->widget();
			delete item;
		}
		for (double z : zooms_) {
			auto *b = new QPushButton(zoomLabel(z), zoomRow_);
			b->setCheckable(true);
			b->setProperty("zoom", z);
			connect(b, &QPushButton::clicked, this, [this, z] { sendZoom(z); });
			zoomLayout_->addWidget(b);
		}
	}
	for (int i = 0; i < zoomLayout_->count(); i++) {
		auto *b = qobject_cast<QPushButton *>(zoomLayout_->itemAt(i)->widget());
		if (b)
			b->setChecked(std::fabs(b->property("zoom").toDouble() - current) < 0.05);
	}
}

void PodcamDock::refresh()
{
	syncImage();
	const podcam::Snapshot snap = podcam::snapshot();
	if (!first_ && snap.generation == generation_ && snap.connected == wasConnected_ &&
	    snap.hasSource == hadSource_)
		return;
	first_ = false;
	generation_ = snap.generation;
	wasConnected_ = snap.connected;
	hadSource_ = snap.hasSource;

	const QJsonObject st = QJsonDocument::fromJson(QByteArray::fromStdString(snap.state)).object();
	if (!snap.hasSource) {
		status_->setText(QStringLiteral("Sin fuente Podcam"));
		detail_->setText(QStringLiteral("Agrega la fuente \"Podcam\" a una escena para ver y controlar el celular."));
		setControlsEnabled(false);
		return;
	}
	if (!snap.connected) {
		status_->setText(QStringLiteral("Esperando al celular"));
		detail_->setText(QStringLiteral("Abre Podcam en el celular y pulsa Iniciar. Se conecta solo por cable o por WiFi."));
		setControlsEnabled(false);
		return;
	}
	if (st.isEmpty()) {
		status_->setText(QStringLiteral("Recibiendo video"));
		detail_->setText(QStringLiteral("Actualiza la app Podcam del celular para controlarlo desde aquí."));
		setControlsEnabled(false);
		return;
	}

	const QString name = st.value(QStringLiteral("name")).toString(QStringLiteral("Celular"));
	status_->setText(snap.via.empty() ? name : name + QStringLiteral(" \u00B7 ") + QString::fromStdString(snap.via));
	const int h = st.value(QStringLiteral("height")).toInt();
	const int w = st.value(QStringLiteral("width")).toInt();
	QString res = h >= 2160 ? QStringLiteral("4K") : h >= 1440 ? QStringLiteral("2K") : QString::number(h) + "p";
	QString line = QStringLiteral("%1 (%2 × %3) · %4 fps")
			       .arg(res)
			       .arg(w)
			       .arg(h)
			       .arg(st.value(QStringLiteral("fps")).toInt());
	const int battery = st.value(QStringLiteral("battery")).toInt(-1);
	if (battery >= 0)
		line += QStringLiteral(" · batería %1 %").arg(battery);
	detail_->setText(line);
	setControlsEnabled(true);

	backCamera_ = st.value(QStringLiteral("camera")).toString() != QStringLiteral("front");
	hasFront_ = st.value(QStringLiteral("cameras")).toArray().size() > 1;
	camera_->setText(backCamera_ ? QStringLiteral("Cámara: trasera") : QStringLiteral("Cámara: frontal"));
	camera_->setEnabled(hasFront_);

	const double zoom = st.value(QStringLiteral("zoom")).toDouble(1.0);
	const double minZoom = st.value(QStringLiteral("minZoom")).toDouble(1.0);
	const double maxZoom = st.value(QStringLiteral("maxZoom")).toDouble(1.0);
	std::vector<double> zooms;
	const QJsonArray zoomList = st.value(QStringLiteral("zooms")).toArray();
	for (const QJsonValue v : zoomList)
		zooms.push_back(v.toDouble());
	rebuildZoomButtons(zooms, zoom);
	{
		const QSignalBlocker block(zoomSlider_);
		if (!zoomSlider_->isSliderDown()) {
			zoomSlider_->setRange(static_cast<int>(std::lround(minZoom * 100)),
					      static_cast<int>(std::lround(std::max(maxZoom, minZoom) * 100)));
			zoomSlider_->setValue(static_cast<int>(std::lround(zoom * 100)));
			zoomValue_->setText(zoomLabel(zoom));
		}
		zoomSlider_->setEnabled(maxZoom > minZoom);
	}

	const bool hasTorch = st.value(QStringLiteral("hasTorch")).toBool();
	torch_->setVisible(hasTorch);
	torch_->setChecked(st.value(QStringLiteral("torch")).toBool());
	const bool mic = st.value(QStringLiteral("mic")).toBool();
	mic_->setChecked(mic);
	mic_->setText(mic ? QStringLiteral("Micrófono: activo") : QStringLiteral("Micrófono: silenciado"));
	const bool paused = st.value(QStringLiteral("paused")).toBool();
	pause_->setChecked(paused);
	pause_->setText(paused ? QStringLiteral("Reanudar video") : QStringLiteral("Pausar video"));
	const bool manual = st.value(QStringLiteral("focus")).toString() == QStringLiteral("manual");
	focusAuto_->setChecked(!manual);
	focusManual_->setChecked(manual);
	focusPosRow_->setVisible(st.value(QStringLiteral("hasFocusPos")).toBool());
	// Sin deslizador, decir por que: app del celular sin actualizar o camara sin enfoque manual.
	if (!st.contains(QStringLiteral("hasFocusPos"))) {
		focusHint_->setText(QStringLiteral("Para el deslizador de enfoque manual, actualiza la app Podcam del celular."));
		focusHint_->show();
	} else if (!st.value(QStringLiteral("hasFocusPos")).toBool()) {
		focusHint_->setText(QStringLiteral("Esta cámara no permite mover el enfoque a mano."));
		focusHint_->show();
	} else {
		focusHint_->hide();
	}
	if (!focusPos_->isSliderDown() && !focusSend_->isActive() &&
	    (!focusTouched_.isValid() || focusTouched_.elapsed() > 800)) {
		// sigue al lente (tambien en automatico) sin reenviar el valor como comando
		const QSignalBlocker block(focusPos_);
		focusPos_->setValue(static_cast<int>(std::lround(st.value(QStringLiteral("focusPos")).toDouble() * 100)));
	}
	lock_->setChecked(st.value(QStringLiteral("lock")).toBool());
	syncVideoModes(st);
}

extern "C" void podcam_dock_register(void)
{
	auto *mainWindow = static_cast<QWidget *>(obs_frontend_get_main_window());
	if (!mainWindow)
		return; // OBS sin interfaz
	// Con todo lo que tiene el panel, mejor con barra de desplazamiento si no cabe.
	auto *scroll = new QScrollArea(mainWindow);
	scroll->setWidgetResizable(true);
	scroll->setFrameShape(QFrame::NoFrame);
	scroll->setHorizontalScrollBarPolicy(Qt::ScrollBarAlwaysOff);
	scroll->setMinimumWidth(260);
	scroll->setWidget(new PodcamDock(scroll));
	obs_frontend_add_dock_by_id("podcam-dock", "Podcam", scroll);
}

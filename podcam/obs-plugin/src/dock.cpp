#include "dock.h"

#include <QCheckBox>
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

#include <cmath>

#include <obs-frontend-api.h>
#include <obs-module.h>

#include "registry.h"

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

	controls_ = new QWidget(this);
	auto *box = new QVBoxLayout(controls_);
	box->setContentsMargins(0, 4, 0, 0);
	box->setSpacing(8);

	camera_ = new QPushButton(QStringLiteral("Trasera"), controls_);
	camera_->setToolTip(QStringLiteral("Cambiar entre la camara trasera y la frontal"));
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
	mic_ = new QPushButton(QStringLiteral("Microfono"), controls_);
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
	focusManual_->setToolTip(QStringLiteral("Deja el enfoque fijo donde esta ahora"));
	focusRow->addStretch(1);
	focusRow->addWidget(focusAuto_);
	focusRow->addWidget(focusManual_);
	box->addLayout(focusRow);
	connect(focusAuto_, &QPushButton::clicked, this, [this] { sendText("focus", "auto"); });
	connect(focusManual_, &QPushButton::clicked, this, [this] { sendText("focus", "manual"); });

	lock_ = new QCheckBox(QStringLiteral("Bloquear exposicion y blancos"), controls_);
	box->addWidget(lock_);
	connect(lock_, &QCheckBox::clicked, this, [this](bool on) { sendBool("lock", on); });

	root->addWidget(controls_);
	root->addStretch(1);

	timer_ = new QTimer(this);
	connect(timer_, &QTimer::timeout, this, &PodcamDock::refresh);
	timer_->start(250);
	refresh();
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
		detail_->setText(QStringLiteral("Actualiza la app Podcam del celular para controlarlo desde aqui."));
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
		line += QStringLiteral(" · bateria %1 %").arg(battery);
	detail_->setText(line);
	setControlsEnabled(true);

	backCamera_ = st.value(QStringLiteral("camera")).toString() != QStringLiteral("front");
	hasFront_ = st.value(QStringLiteral("cameras")).toArray().size() > 1;
	camera_->setText(backCamera_ ? QStringLiteral("Camara: trasera") : QStringLiteral("Camara: frontal"));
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
	mic_->setText(mic ? QStringLiteral("Microfono: activo") : QStringLiteral("Microfono: silenciado"));
	const bool paused = st.value(QStringLiteral("paused")).toBool();
	pause_->setChecked(paused);
	pause_->setText(paused ? QStringLiteral("Reanudar video") : QStringLiteral("Pausar video"));
	const bool manual = st.value(QStringLiteral("focus")).toString() == QStringLiteral("manual");
	focusAuto_->setChecked(!manual);
	focusManual_->setChecked(manual);
	lock_->setChecked(st.value(QStringLiteral("lock")).toBool());
}

extern "C" void podcam_dock_register(void)
{
	auto *mainWindow = static_cast<QWidget *>(obs_frontend_get_main_window());
	if (!mainWindow)
		return; // OBS sin interfaz
	auto *dock = new PodcamDock(mainWindow);
	obs_frontend_add_dock_by_id("podcam-dock", "Podcam", dock);
}

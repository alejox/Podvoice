// Dock "Podcam": controla la camara del celular desde OBS.
#pragma once
#include <QWidget>
#include <cstdint>
#include <vector>

class QLabel;
class QPushButton;
class QCheckBox;
class QHBoxLayout;
class QSlider;
class QTimer;

class PodcamDock : public QWidget {
	Q_OBJECT
public:
	explicit PodcamDock(QWidget *parent = nullptr);

private slots:
	void refresh();

private:
	void sendBool(const char *cmd, bool value);
	void sendText(const char *cmd, const char *value);
	void sendZoom(double value);
	void rebuildZoomButtons(const std::vector<double> &zooms, double current);
	void setControlsEnabled(bool on);

	QLabel *status_ = nullptr;
	QLabel *detail_ = nullptr;
	QPushButton *camera_ = nullptr;
	QWidget *zoomRow_ = nullptr;
	QHBoxLayout *zoomLayout_ = nullptr;
	QSlider *zoomSlider_ = nullptr;
	QLabel *zoomValue_ = nullptr;
	QPushButton *torch_ = nullptr;
	QPushButton *mic_ = nullptr;
	QPushButton *pause_ = nullptr;
	QPushButton *focusAuto_ = nullptr;
	QPushButton *focusManual_ = nullptr;
	QCheckBox *lock_ = nullptr;
	QWidget *controls_ = nullptr;
	QTimer *timer_ = nullptr;

	std::vector<double> zooms_;
	bool backCamera_ = true;
	bool hasFront_ = false;
	uint64_t generation_ = ~0ULL;
	bool wasConnected_ = false;
	bool hadSource_ = false;
	bool first_ = true;
};

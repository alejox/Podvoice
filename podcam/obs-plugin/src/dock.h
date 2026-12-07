// Dock "Podcam": controla la camara del celular desde OBS.
#pragma once
#include <QElapsedTimer>
#include <QWidget>
#include <cstdint>
#include <vector>

class QLabel;
class QPushButton;
class QCheckBox;
class QHBoxLayout;
class QSlider;
class QTimer;
class QComboBox;
class QFrame;
class PodcamUpdater;
struct obs_source;

class PodcamDock : public QWidget {
	Q_OBJECT
public:
	explicit PodcamDock(QWidget *parent = nullptr);

protected:
	void showEvent(QShowEvent *event) override;
	void hideEvent(QHideEvent *event) override;

private slots:
	void refresh();

private:
	void sendBool(const char *cmd, bool value);
	void sendText(const char *cmd, const char *value);
	void sendZoom(double value);
	void rebuildZoomButtons(const std::vector<double> &zooms, double current);
	void setControlsEnabled(bool on);
	void buildVideoSection(class QVBoxLayout *box);
	void buildImageSection(class QVBoxLayout *root);
	void buildUpdateBanner(class QVBoxLayout *root);
	QSlider *addAdjustSlider(class QVBoxLayout *box, const QString &title, const char *key, int min, int max);
	void syncImage();
	void syncVideoModes(const class QJsonObject &state);
	void setAdjust(const char *key, int value);
	void setPreset(int exp, int con, int sat, int temp, int tint);
	void resetImage();
	void showUpdate(bool prompt);
	void startInstall();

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
	QWidget *focusPosRow_ = nullptr;
	QSlider *focusPos_ = nullptr;
	QLabel *focusHint_ = nullptr;
	QElapsedTimer focusTouched_; // ultimo movimiento hecho aqui: un rato despues no se sigue al estado
	QTimer *focusSend_ = nullptr; // junta los movimientos del deslizador: como mucho 20 comandos por segundo
	QCheckBox *lock_ = nullptr;
	QWidget *controls_ = nullptr;
	QTimer *timer_ = nullptr;

	// Resolucion y calidad (las aplica el celular)
	QWidget *modeBox_ = nullptr;
	QComboBox *resolution_ = nullptr;
	QComboBox *quality_ = nullptr;
	QLabel *modeHint_ = nullptr;
	QString modesKey_;

	// Imagen (la aplica el plugin sobre la fuente)
	struct AdjustSlider {
		const char *key;
		QSlider *slider;
		QLabel *value;
	};
	std::vector<AdjustSlider> sliders_;
	std::vector<QPushButton *> presets_;
	QWidget *imageBox_ = nullptr;
	QCheckBox *mirror_ = nullptr;
	QPushButton *rotate_ = nullptr;
	int rotation_ = 0;

	// Actualizaciones
	PodcamUpdater *updater_ = nullptr;
	QFrame *banner_ = nullptr;
	QLabel *bannerTitle_ = nullptr;
	QLabel *bannerNotes_ = nullptr;
	QPushButton *bannerButton_ = nullptr;

	std::vector<double> zooms_;
	bool backCamera_ = true;
	bool hasFront_ = false;
	uint64_t generation_ = ~0ULL;
	bool wasConnected_ = false;
	bool hadSource_ = false;
	bool first_ = true;
};

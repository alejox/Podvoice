// Actualizador del plugin: consulta latest.json de la ultima release, avisa si hay una version nueva
// (con la lista de novedades) y la instala sobre el plugin actual. Usa curl del sistema (viene con macOS
// y con Windows 10/11) para no depender de QtNetwork.
#pragma once
#include <QObject>
#include <QString>
#include <QStringList>

class QProcess;

class PodcamUpdater : public QObject {
	Q_OBJECT
public:
	// `binaryPath`: ruta del binario del plugin cargado (para saber donde instalar).
	PodcamUpdater(const QString &currentVersion, const QString &binaryPath, QObject *parent = nullptr);

	void check();   // asincrono; emite available() o justUpdated() si corresponde
	void install(); // descarga, verifica e instala la version anunciada por available()
	bool busy() const { return busy_; }
	bool canInstall() const { return !url_.isEmpty(); }
	QString latestVersion() const { return latest_; }
	QStringList notes() const { return notes_; }
	bool installed() const { return installed_; } // ya se instalo: falta reiniciar OBS

	// true si `a` es una version mas nueva que `b` ("0.1.24" > "0.1.9").
	static bool newer(const QString &a, const QString &b);

signals:
	void available(const QString &version, const QStringList &notes);
	// Primera vez que se abre OBS con esta version tras una actualizacion.
	void justUpdated(const QString &version, const QStringList &notes);
	void installFinished(bool ok, const QString &message);

private:
	void parseManifest(const QByteArray &json);
	void downloaded(const QString &zip, const QString &workDir);
	bool replacePlugin(const QString &extracted, QString &error);
	void finish(bool ok, const QString &message);

	QString current_;
	QString binary_;
	QString latest_;
	QStringList notes_;
	QString url_;
	QString sha256_;
	bool busy_ = false;
	bool checking_ = false;
	bool installed_ = false;
};

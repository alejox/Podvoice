#include "updater.h"

#include <QCryptographicHash>
#include <QDir>
#include <QDirIterator>
#include <QFile>
#include <QFileInfo>
#include <QJsonArray>
#include <QJsonDocument>
#include <QJsonObject>
#include <QProcess>
#include <QSettings>
#include <QStandardPaths>
#include <QUuid>

namespace {

const char *kManifest = "https://github.com/alejox/Podvoice/releases/download/podcam-latest/latest.json";

#if defined(Q_OS_MACOS)
const char *kPlatform = "mac";
#elif defined(Q_OS_WIN)
const char *kPlatform = "windows";
#else
const char *kPlatform = "linux";
#endif

QString manifestUrl()
{
	const QByteArray env = qgetenv("PODCAM_UPDATE_URL"); // para pruebas
	return env.isEmpty() ? QString::fromLatin1(kManifest) : QString::fromLocal8Bit(env);
}

QSettings *settings(QObject *parent)
{
	return new QSettings(QSettings::IniFormat, QSettings::UserScope, QStringLiteral("Podvoice"),
			     QStringLiteral("PodcamOBS"), parent);
}

QProcess *curl(QObject *parent, const QStringList &extra, const QString &url)
{
	auto *p = new QProcess(parent);
	QStringList args = {QStringLiteral("-fsSL"), QStringLiteral("--connect-timeout"), QStringLiteral("15")};
	args += extra;
	args += url;
	p->setProgram(QStringLiteral("curl"));
	p->setArguments(args);
	return p;
}

bool run(const QString &program, const QStringList &args, int timeoutMs = 120000)
{
	QProcess p;
	p.start(program, args);
	if (!p.waitForStarted(10000))
		return false;
	if (!p.waitForFinished(timeoutMs)) {
		p.kill();
		return false;
	}
	return p.exitStatus() == QProcess::NormalExit && p.exitCode() == 0;
}

// Copia el arbol `from` sobre `to`. Un archivo que no se deja sobrescribir (el .dll cargado en Windows)
// se aparta con extension .old; el plugin borra esos restos la proxima vez que carga.
bool copyTree(const QString &from, const QString &to, QString &error)
{
	QDir().mkpath(to);
	QDirIterator it(from, QDir::Files | QDir::Dirs | QDir::NoDotAndDotDot | QDir::Hidden, QDirIterator::Subdirectories);
	const QDir base(from);
	while (it.hasNext()) {
		it.next();
		const QString rel = base.relativeFilePath(it.filePath());
		const QString dst = to + QLatin1Char('/') + rel;
		if (it.fileInfo().isDir()) {
			QDir().mkpath(dst);
			continue;
		}
		QDir().mkpath(QFileInfo(dst).absolutePath());
		if (QFile::exists(dst) && !QFile::remove(dst)) {
			const QString old = dst + QStringLiteral(".old");
			QFile::remove(old);
			if (!QFile::rename(dst, old)) {
				error = QStringLiteral("No se pudo reemplazar %1").arg(dst);
				return false;
			}
		}
		if (!QFile::copy(it.filePath(), dst)) {
			error = QStringLiteral("No se pudo escribir %1").arg(dst);
			return false;
		}
	}
	return true;
}

} // namespace

PodcamUpdater::PodcamUpdater(const QString &currentVersion, const QString &binaryPath, QObject *parent)
	: QObject(parent), current_(currentVersion), binary_(QFileInfo(binaryPath).absoluteFilePath())
{
	// Restos de una actualizacion anterior (solo quedan en Windows).
	const QFileInfo bin(binary_);
	if (bin.exists()) {
		QDirIterator it(bin.absolutePath(), {QStringLiteral("*.old")}, QDir::Files);
		while (it.hasNext())
			QFile::remove(it.next());
	}
}

bool PodcamUpdater::newer(const QString &a, const QString &b)
{
	const QStringList pa = a.split(QLatin1Char('.')), pb = b.split(QLatin1Char('.'));
	for (int i = 0; i < qMax(pa.size(), pb.size()); i++) {
		const int x = i < pa.size() ? pa[i].toInt() : 0;
		const int y = i < pb.size() ? pb[i].toInt() : 0;
		if (x != y)
			return x > y;
	}
	return false;
}

void PodcamUpdater::check()
{
	if (checking_ || busy_ || installed_)
		return;
	checking_ = true;
	QProcess *p = curl(this, {QStringLiteral("--max-time"), QStringLiteral("30")}, manifestUrl());
	connect(p, &QProcess::finished, this, [this, p](int code, QProcess::ExitStatus status) {
		checking_ = false;
		if (status == QProcess::NormalExit && code == 0)
			parseManifest(p->readAllStandardOutput());
		p->deleteLater();
	});
	connect(p, &QProcess::errorOccurred, this, [this, p](QProcess::ProcessError e) {
		if (e == QProcess::FailedToStart) { // sin curl: no hay actualizador, el plugin sigue igual
			checking_ = false;
			p->deleteLater();
		}
	});
	p->start();
}

void PodcamUpdater::parseManifest(const QByteArray &json)
{
	const QJsonObject o = QJsonDocument::fromJson(json).object();
	const QString version = o.value(QStringLiteral("version")).toString();
	if (version.isEmpty())
		return;
	QStringList notes;
	const QJsonArray list = o.value(QStringLiteral("notes")).toArray();
	for (const QJsonValue v : list) {
		const QString line = v.toString().trimmed();
		if (!line.isEmpty())
			notes << line;
	}

	QSettings *s = settings(this);
	const QString lastRun = s->value(QStringLiteral("lastRunVersion")).toString();
	if (lastRun != current_) {
		s->setValue(QStringLiteral("lastRunVersion"), current_);
		// Solo se cuentan las novedades si son las de esta misma version.
		if (!lastRun.isEmpty() && newer(current_, lastRun) && version == current_)
			emit justUpdated(current_, notes);
	}
	s->deleteLater();

	if (!newer(version, current_))
		return;
	const QJsonObject plugin = o.value(QStringLiteral("obsPlugin")).toObject().value(QLatin1String(kPlatform)).toObject();
	latest_ = version;
	notes_ = notes;
	url_ = plugin.value(QStringLiteral("url")).toString();
	sha256_ = plugin.value(QStringLiteral("sha256")).toString().toLower();
	if (!url_.startsWith(QStringLiteral("https://")) && qgetenv("PODCAM_UPDATE_URL").isEmpty())
		url_.clear();
	emit available(latest_, notes_);
}

void PodcamUpdater::finish(bool ok, const QString &message)
{
	busy_ = false;
	installed_ = ok;
	emit installFinished(ok, message);
}

void PodcamUpdater::install()
{
	if (busy_ || installed_ || url_.isEmpty())
		return;
	busy_ = true;
	const QString work = QStandardPaths::writableLocation(QStandardPaths::TempLocation) + QStringLiteral("/podcam-obs-") +
			     QUuid::createUuid().toString(QUuid::WithoutBraces);
	if (!QDir().mkpath(work)) {
		finish(false, QStringLiteral("No se pudo crear una carpeta temporal."));
		return;
	}
	const QString zip = work + QStringLiteral("/plugin.zip");
	QProcess *p = curl(this, {QStringLiteral("--max-time"), QStringLiteral("600"), QStringLiteral("-o"), zip}, url_);
	connect(p, &QProcess::finished, this, [this, p, zip, work](int code, QProcess::ExitStatus status) {
		p->deleteLater();
		if (status != QProcess::NormalExit || code != 0) {
			QDir(work).removeRecursively();
			finish(false, QStringLiteral("No se pudo descargar la actualización. Revisa la conexión a internet."));
			return;
		}
		downloaded(zip, work);
	});
	connect(p, &QProcess::errorOccurred, this, [this, p, work](QProcess::ProcessError e) {
		if (e == QProcess::FailedToStart) {
			p->deleteLater();
			QDir(work).removeRecursively();
			finish(false, QStringLiteral("No se encontró curl en el sistema para descargar la actualización."));
		}
	});
	p->start();
}

void PodcamUpdater::downloaded(const QString &zip, const QString &work)
{
	QString error;
	bool ok = false;
	do {
		QFile f(zip);
		QCryptographicHash hash(QCryptographicHash::Sha256);
		if (!f.open(QIODevice::ReadOnly) || !hash.addData(&f)) {
			error = QStringLiteral("No se pudo leer la descarga.");
			break;
		}
		f.close();
		if (sha256_.isEmpty() || QString::fromLatin1(hash.result().toHex()) != sha256_) {
			error = QStringLiteral("La descarga no coincide con la publicada (verificación fallida). No se instaló nada.");
			break;
		}
		const QString out = work + QStringLiteral("/x");
		QDir().mkpath(out);
#if defined(Q_OS_MACOS)
		const bool extracted = run(QStringLiteral("/usr/bin/ditto"), {QStringLiteral("-x"), QStringLiteral("-k"), zip, out});
#elif defined(Q_OS_WIN)
		const bool extracted = run(QStringLiteral("tar"), {QStringLiteral("-xf"), zip, QStringLiteral("-C"), out});
#else
		const bool extracted = run(QStringLiteral("unzip"), {QStringLiteral("-q"), zip, QStringLiteral("-d"), out});
#endif
		if (!extracted) {
			error = QStringLiteral("No se pudo descomprimir la actualización.");
			break;
		}
		ok = replacePlugin(out, error);
	} while (false);
	QDir(work).removeRecursively();
	finish(ok, ok ? QStringLiteral("Podcam %1 quedó instalado. Reinicia OBS para empezar a usarlo.").arg(latest_) : error);
}

bool PodcamUpdater::replacePlugin(const QString &extracted, QString &error)
{
	const QFileInfo bin(binary_);
	if (!bin.exists()) {
		error = QStringLiteral("No se encontró dónde está instalado el plugin.");
		return false;
	}
#if defined(Q_OS_MACOS)
	// .../podcam-obs.plugin/Contents/MacOS/podcam-obs
	QDir bundle = bin.absoluteDir();
	if (!bundle.cdUp() || !bundle.cdUp() || !bundle.dirName().endsWith(QStringLiteral(".plugin"))) {
		error = QStringLiteral("El plugin no está instalado como paquete .plugin.");
		return false;
	}
	QString fresh;
	QDirIterator it(extracted, {bundle.dirName()}, QDir::Dirs | QDir::NoDotAndDotDot, QDirIterator::Subdirectories);
	if (it.hasNext())
		fresh = it.next();
	if (fresh.isEmpty() || !QFile::exists(fresh + QStringLiteral("/Contents/MacOS/") + bin.fileName())) {
		error = QStringLiteral("La actualización no trae el plugin esperado.");
		return false;
	}
	const QString target = bundle.absolutePath();
	const QString staged = target + QStringLiteral(".nuevo");
	const QString old = target + QStringLiteral(".viejo");
	QDir(staged).removeRecursively();
	QDir(old).removeRecursively();
	// ditto conserva la firma y los permisos del paquete.
	if (!run(QStringLiteral("/usr/bin/ditto"), {fresh, staged})) {
		QDir(staged).removeRecursively();
		error = QStringLiteral("No se pudo copiar la actualización a la carpeta de plugins de OBS.");
		return false;
	}
	run(QStringLiteral("/usr/bin/xattr"), {QStringLiteral("-dr"), QStringLiteral("com.apple.quarantine"), staged});
	if (!QDir().rename(target, old)) {
		QDir(staged).removeRecursively();
		error = QStringLiteral("No se pudo reemplazar el plugin instalado.");
		return false;
	}
	if (!QDir().rename(staged, target)) {
		QDir().rename(old, target); // deja todo como estaba
		QDir(staged).removeRecursively();
		error = QStringLiteral("No se pudo reemplazar el plugin instalado.");
		return false;
	}
	QDir(old).removeRecursively(); // el binario cargado sigue en memoria hasta cerrar OBS
	return true;
#else
	// .../podcam-obs/bin/64bit/podcam-obs.dll (+ data/)
	QDir root = bin.absoluteDir();
	if (!root.cdUp() || !root.cdUp()) {
		error = QStringLiteral("No se encontró la carpeta del plugin.");
		return false;
	}
	QString fresh;
	QDirIterator it(extracted, {bin.fileName()}, QDir::Files, QDirIterator::Subdirectories);
	while (it.hasNext()) {
		QDir d = QFileInfo(it.next()).absoluteDir();
		if (d.dirName() == bin.absoluteDir().dirName() && d.cdUp() && d.cdUp()) {
			fresh = d.absolutePath();
			break;
		}
	}
	if (fresh.isEmpty()) {
		error = QStringLiteral("La actualización no trae el plugin esperado.");
		return false;
	}
	return copyTree(fresh, root.absolutePath(), error);
#endif
}

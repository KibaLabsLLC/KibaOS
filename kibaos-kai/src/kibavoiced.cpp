// kibavoiced - the Gummi assistant daemon for the KibaDE shell.
//
// Owns org.kibaos.Kiba on the session bus, at /org/kibaos/Kiba, and implements
// org.kibaos.Kiba1 (see org.kibaos.Kiba1.xml). The shell draws the card, the
// icon and the wave; this process owns the microphone, the wake phrase, the
// models and the voice. It never draws anything itself, so it needs Qt Core
// and Qt DBus only - no Widgets, no display.
//
// The engine (llama.cpp, whisper-cli, Piper) lives in the `kibavoice` CLI,
// which is run as a child process with argv vectors, never a shell.
//
//   kibavoiced            run in the foreground (systemd starts it at login)
//   kibavoiced --quit     stop the running instance

#include "audio.h"
#include "backend.h"
#include "wake.h"

#include <QCoreApplication>
#include <QDBusAbstractAdaptor>
#include <QDBusConnection>
#include <QDBusMessage>
#include <QDebug>
#include <QDir>
#include <QFile>
#include <QByteArray>
#include <QSocketNotifier>
#include <QStringList>
#include <QTimer>
#include <QVariantMap>

#include <cerrno>
#include <csignal>
#include <cstdio>
#include <sys/socket.h>
#include <unistd.h>

namespace {

constexpr auto kService = "org.kibaos.Kiba";
constexpr auto kPath = "/org/kibaos/Kiba";
constexpr auto kInterface = "org.kibaos.Kiba1";

// One daemon per user session. The pid file sits beside the models, which the
// unit lets us write (ReadWritePaths), so `kibavoiced --quit` works from the
// hardened service too. A stale entry is checked against the live process
// before anything is signalled.
QString pidFile() { return Backend::dataDir() + QStringLiteral("/kibavoiced.pid"); }

// The pid from the file, but only while it is still a kibavoiced process.
::pid_t runningPid() {
    QFile file(pidFile());
    if (!file.open(QIODevice::ReadOnly)) return 0;
    bool ok = false;
    const ::pid_t pid = ::pid_t(file.readAll().trimmed().toLongLong(&ok));
    if (!ok || pid <= 1 || ::kill(pid, 0) != 0) return 0;
    QFile comm(QStringLiteral("/proc/%1/comm").arg(pid));
    if (!comm.open(QIODevice::ReadOnly)) return 0;
    if (QString::fromLocal8Bit(comm.readAll()).trimmed() != QLatin1String("kibavoiced")) return 0;
    return pid;
}

bool writePidFile() {
    QFile file(pidFile());
    if (!file.open(QIODevice::WriteOnly | QIODevice::Truncate)) return false;
    file.write(QByteArray::number(::getpid()) + '\n');
    return true;
}

// --quit, and SIGTERM/SIGINT, all end the same way: the app quits and the
// microphone closes.
int gQuitFds[2] = {-1, -1};
void onSignal(int) {
    const char c = 1;
    if (gQuitFds[1] >= 0) (void)!::write(gQuitFds[1], &c, 1);
}

}  // namespace

class Daemon;

// The D-Bus face of the daemon: every member here is in the XML contract, and
// each one only relays to Daemon, where the behaviour lives.
class KibaInterface : public QDBusAbstractAdaptor {
    Q_OBJECT
    Q_CLASSINFO("D-Bus Interface", "org.kibaos.Kiba1")
    Q_PROPERTY(QString State READ state)
    Q_PROPERTY(QString Status READ status)
    Q_PROPERTY(bool Muted READ muted)
    Q_PROPERTY(bool Ready READ ready)

public:
    explicit KibaInterface(Daemon* daemon);

    QString state() const;
    QString status() const;
    bool muted() const;
    bool ready() const;

public slots:
    void Talk();
    void Stop();
    void Ask(const QString& text);
    void SetMuted(bool muted);
    void SetLevelStream(bool enabled);

signals:
    void StateChanged(const QString& state, const QString& status);
    void WakeHeard();
    void Transcribed(const QString& text);
    void Answered(const QString& question, const QString& answer);
    void Level(double rms, double low, double mid, double high);

private:
    Daemon* d_;
};

class Daemon : public QObject {
    Q_OBJECT
public:
    enum class State { Setup, Idle, Listening, Transcribing, Thinking, Speaking, Unavailable };

    explicit Daemon(QObject* parent = nullptr);

    bool start();
    QString stateName() const;
    QString status() const { return status_; }
    bool muted() const { return muted_; }
    bool ready() const { return ready_; }

    void talk();
    void stop();
    void ask(const QString& text);
    void setMuted(bool muted);
    void setLevelStream(bool enabled);

signals:
    void stateChanged(const QString& state, const QString& status);
    void wakeHeard();
    void transcribed(const QString& text);
    void answered(const QString& question, const QString& answer);
    void level(double rms, double low, double mid, double high);

private:
    void ensureReady();
    void startWatching();
    void idleAgain();
    void setState(State state, const QString& status = QString());
    void notifyProperties();
    void onUtterance(const QString& wavPath, bool command);
    void onTranscribed(const QString& text);
    void onAnswered(const QString& question, const QString& answer);

    MicCapture mic_;
    Backend backend_;
    State state_ = State::Setup;
    QString status_;
    QString question_;
    bool ready_ = false;
    bool muted_ = false;
    bool levelStream_ = false;
    bool transcribingCommand_ = false;  // the segment being transcribed was a request, not a wake check
    bool cancelled_ = false;            // Stop() while the model was thinking
};

// ---------------------------------------------------------------- interface --

KibaInterface::KibaInterface(Daemon* daemon) : QDBusAbstractAdaptor(daemon), d_(daemon) {
    connect(d_, &Daemon::stateChanged, this, &KibaInterface::StateChanged);
    connect(d_, &Daemon::wakeHeard, this, &KibaInterface::WakeHeard);
    connect(d_, &Daemon::transcribed, this, &KibaInterface::Transcribed);
    connect(d_, &Daemon::answered, this, &KibaInterface::Answered);
    connect(d_, &Daemon::level, this, &KibaInterface::Level);
}

QString KibaInterface::state() const { return d_->stateName(); }
QString KibaInterface::status() const { return d_->status(); }
bool KibaInterface::muted() const { return d_->muted(); }
bool KibaInterface::ready() const { return d_->ready(); }

void KibaInterface::Talk() { d_->talk(); }
void KibaInterface::Stop() { d_->stop(); }
void KibaInterface::Ask(const QString& text) { d_->ask(text); }
void KibaInterface::SetMuted(bool muted) { d_->setMuted(muted); }
void KibaInterface::SetLevelStream(bool enabled) { d_->setLevelStream(enabled); }

// ------------------------------------------------------------------ daemon --

Daemon::Daemon(QObject* parent) : QObject(parent) {
    // Recordings land beside the rest of the assistant's state, which the unit
    // lets us write (see ReadWritePaths in kibavoiced.service).
    const QString dir = Backend::dataDir();
    QDir().mkpath(dir);
    mic_.setDir(dir);

    connect(&mic_, &MicCapture::utteranceReady, this, &Daemon::onUtterance);
    connect(&mic_, &MicCapture::nothingHeard, this, [this] {
        if (state_ == State::Listening) idleAgain();
    });
    connect(&mic_, &MicCapture::error, this, [this](const QString& message) {
        setState(State::Unavailable, message);
    });
    connect(&mic_, &MicCapture::level, this, [this](float rms, float low, float mid, float high) {
        if (levelStream_) emit level(rms, low, mid, high);
    });
    connect(&mic_, &MicCapture::micYielded, this, [this](bool yielded, const QString& who) {
        // Another app has the microphone. Say so instead of looking broken; the
        // capture engine takes it back by itself once that app stops.
        if (yielded) status_ = who.isEmpty() ? tr("The microphone is in use") : tr("%1 is using the microphone").arg(who);
        else status_.clear();
        emit stateChanged(stateName(), status_);
        notifyProperties();
    });

    connect(&backend_, &Backend::transcribed, this, &Daemon::onTranscribed);
    connect(&backend_, &Backend::answered, this, &Daemon::onAnswered);
    connect(&backend_, &Backend::speechFinished, this, [this] {
        if (state_ == State::Speaking) idleAgain();
    });
    connect(&backend_, &Backend::failed, this, [this](const QString& message) {
        if (state_ == State::Setup) return;  // the fetch path has its own retry
        question_.clear();
        if (!muted_) mic_.setMode(MicCapture::Wake);
        setState(State::Idle, message);
    });
    connect(&backend_, &Backend::fetched, this, [this](bool ok) {
        if (!ok) {  // no network at login, most likely: try again without drama
            setState(State::Unavailable, tr("The voice models could not be downloaded"));
            QTimer::singleShot(60000, this, &Daemon::ensureReady);
            return;
        }
        ensureReady();
    });
}

QString Daemon::stateName() const {
    switch (state_) {
        case State::Setup: return QStringLiteral("setup");
        case State::Idle: return QStringLiteral("idle");
        case State::Listening: return QStringLiteral("listening");
        case State::Transcribing: return QStringLiteral("transcribing");
        case State::Thinking: return QStringLiteral("thinking");
        case State::Speaking: return QStringLiteral("speaking");
        case State::Unavailable: return QStringLiteral("unavailable");
    }
    return QStringLiteral("unavailable");
}

void Daemon::setState(State state, const QString& status) {
    const bool changed = state != state_ || status != status_;
    state_ = state;
    status_ = status;
    if (!changed) return;
    emit stateChanged(stateName(), status_);
    notifyProperties();
}

void Daemon::notifyProperties() {
    QVariantMap changed;
    changed.insert(QStringLiteral("State"), stateName());
    changed.insert(QStringLiteral("Status"), status_);
    changed.insert(QStringLiteral("Muted"), muted_);
    changed.insert(QStringLiteral("Ready"), ready_);
    QDBusMessage message = QDBusMessage::createSignal(QString::fromLatin1(kPath),
                                                      QStringLiteral("org.freedesktop.DBus.Properties"),
                                                      QStringLiteral("PropertiesChanged"));
    message << QString::fromLatin1(kInterface) << changed << QStringList();
    QDBusConnection::sessionBus().send(message);
}

bool Daemon::start() {
    auto bus = QDBusConnection::sessionBus();
    if (!bus.isConnected()) {
        qCritical("kibavoiced: no session bus");
        return false;
    }
    new KibaInterface(this);  // exported with the object below
    if (!bus.registerObject(QString::fromLatin1(kPath), this,
                            QDBusConnection::ExportAdaptors | QDBusConnection::ExportAllProperties)) {
        qCritical("kibavoiced: cannot export %s", kPath);
        return false;
    }
    if (!bus.registerService(QString::fromLatin1(kService))) {
        qCritical("kibavoiced: %s is already on the bus", kService);
        return false;
    }

    if (runningPid() != 0) {  // a second copy would fight over the microphone
        qCritical("kibavoiced: already running");
        return false;
    }
    if (!writePidFile()) qWarning("kibavoiced: cannot write %s", qPrintable(pidFile()));
    connect(QCoreApplication::instance(), &QCoreApplication::aboutToQuit, this, [] { QFile::remove(pidFile()); });

    // SIGTERM/SIGINT from systemd: close the microphone and leave cleanly.
    if (::socketpair(AF_UNIX, SOCK_STREAM, 0, gQuitFds) == 0) {
        auto* notifier = new QSocketNotifier(gQuitFds[0], QSocketNotifier::Read, this);
        connect(notifier, &QSocketNotifier::activated, this, [notifier] {
            notifier->setEnabled(false);
            QCoreApplication::quit();
        });
        std::signal(SIGTERM, onSignal);
        std::signal(SIGINT, onSignal);
    }

    ensureReady();
    return true;
}

void Daemon::ensureReady() {
    if (!backend_.available()) {
        ready_ = false;
        setState(State::Unavailable, tr("The voice engine is not installed"));
        return;
    }
    if (!backend_.hasLlm() || !backend_.hasStt()) {
        ready_ = false;
        // KIBAVOICE_FETCH=0 keeps a machine (or a package check) from pulling
        // the models down; the shell can still Ask once they are on disk.
        if (qEnvironmentVariable("KIBAVOICE_FETCH", "1") == "0") {
            setState(State::Setup, tr("The voice models are not installed"));
            return;
        }
        setState(State::Setup, tr("Getting the voice models ready"));
        backend_.fetchModels();
        return;
    }
    ready_ = true;
    if (!muted_) startWatching();
    setState(State::Idle, status_);
}

void Daemon::startWatching() { mic_.setMode(MicCapture::Wake); }

void Daemon::idleAgain() {
    cancelled_ = false;
    question_.clear();
    if (muted_) {
        mic_.setMode(MicCapture::Off);
        setState(State::Idle, tr("Muted"));
        return;
    }
    startWatching();
    setState(State::Idle);
}

void Daemon::onUtterance(const QString& wavPath, bool command) {
    if (!ready_) {  // the models went away under us; the recording is not useful
        QFile::remove(wavPath);
        ensureReady();
        return;
    }
    transcribingCommand_ = command;
    // Do not listen to ourselves while the request is being written down.
    mic_.setMode(MicCapture::Paused);
    if (command) setState(State::Transcribing, tr("Writing down your question"));
    backend_.transcribe(wavPath, !command);
}

void Daemon::onTranscribed(const QString& text) {
    if (!transcribingCommand_) {
        const WakeMatch match = matchWake(text);
        if (!match.matched) {  // ordinary speech in the room: back to waiting
            if (state_ != State::Idle) idleAgain();
            else startWatching();
            return;
        }
        emit wakeHeard();
        if (match.rest.isEmpty()) {  // "Hey Gummi." and then the question
            mic_.setMode(MicCapture::Command);
            setState(State::Listening);
            return;
        }
        ask(match.rest);
        return;
    }
    emit transcribed(text);
    ask(text);
}

void Daemon::ask(const QString& text) {
    const QString question = text.trimmed();
    if (question.isEmpty()) { idleAgain(); return; }
    if (!ready_) { setState(State::Unavailable, tr("The voice models are not ready")); return; }
    if (!question_.isEmpty()) return;  // already answering something
    cancelled_ = false;
    question_ = question;
    mic_.setMode(MicCapture::Paused);
    setState(State::Thinking);
    backend_.ask(question);
}

void Daemon::onAnswered(const QString& question, const QString& answer) {
    question_.clear();
    if (cancelled_) { idleAgain(); return; }
    emit answered(question, answer);
    if (muted_ || answer.isEmpty()) { idleAgain(); return; }
    setState(State::Speaking);
    backend_.speak(answer);
}

void Daemon::talk() {
    if (!ready_ || muted_) return;
    backend_.stopSpeaking();
    cancelled_ = false;
    question_.clear();
    mic_.setMode(MicCapture::Command);
    setState(State::Listening);
}

void Daemon::stop() {
    backend_.stopSpeaking();
    switch (state_) {
        case State::Listening:
        case State::Transcribing:
            idleAgain();
            break;
        case State::Thinking:
            // The engine answers in a child process with no cancel path, so drop
            // the answer instead of speaking it.
            cancelled_ = true;
            setState(State::Idle);
            break;
        case State::Speaking:
            idleAgain();
            break;
        default:
            break;
    }
}

void Daemon::setMuted(bool muted) {
    if (muted == muted_) return;
    muted_ = muted;
    if (muted_) {
        backend_.stopSpeaking();
        mic_.setMode(MicCapture::Off);
        setState(State::Idle, tr("Muted"));
        return;
    }
    if (ready_) startWatching();
    setState(State::Idle);
}

void Daemon::setLevelStream(bool enabled) { levelStream_ = enabled; }

// -------------------------------------------------------------------- main --

int main(int argc, char** argv) {
    QCoreApplication app(argc, argv);
    QCoreApplication::setApplicationName(QStringLiteral("kibavoiced"));

    bool quit = false;
    for (int i = 1; i < argc; ++i) {
        const QString arg = QString::fromLocal8Bit(argv[i]);
        if (arg == "--quit") quit = true;
        else if (arg == "-h" || arg == "--help") {
            std::puts("kibavoiced [--quit]\n  Runs the Gummi assistant daemon: org.kibaos.Kiba on the session bus.");
            return 0;
        }
    }

    if (quit) {  // ask the running instance to leave; nothing running is not an error
        const ::pid_t pid = runningPid();
        if (pid != 0) ::kill(pid, SIGTERM);
        return 0;
    }

    Daemon daemon;
    if (!daemon.start()) return 1;
    return app.exec();
}

#include "kibavoiced.moc"

// viber-store-dump: run one SQL statement on a Viber message store and print
// the rows as JSON lines (specs/003-viber research.md R1).
//
//   VIBER_HEXKEY=<64 hex> viber-store-dump <viber.db> "<SQL>"
//
// Stock SQLCipher cannot open Viber's store; Viber's own Qt sqlite plugin
// can, after PRAGMA hexkey. Run this against Viber's Qt so the "QSQLITE"
// driver is Viber's: LD_LIBRARY_PATH=<viber>/lib QT_PLUGIN_PATH=<viber>/plugins.
// The key comes from the environment, never argv, and is never printed
// (key.memory-only). viber-helper only ever passes a copy of the store.
//
// Exit codes: 0 ok, 64 usage, 65 bad key variable, 66 no QSQLITE driver,
// 67 open failed, 68 the store does not open with the key, 69 query failed.

#include <sys/prctl.h>

#include <QCoreApplication>
#include <QJsonDocument>
#include <QJsonObject>
#include <QJsonValue>
#include <QMetaType>
#include <QSqlDatabase>
#include <QSqlError>
#include <QSqlQuery>
#include <QSqlRecord>
#include <QString>
#include <QVariant>

#include <cstdio>
#include <cstdlib>
#include <cstring>

namespace {

bool isHexKey(const char *key) {
    if (key == nullptr || std::strlen(key) != 64)
        return false;
    for (const char *p = key; *p != '\0'; ++p) {
        const char c = *p;
        const bool hex = (c >= '0' && c <= '9') || (c >= 'a' && c <= 'f') || (c >= 'A' && c <= 'F');
        if (!hex)
            return false;
    }
    return true;
}

QJsonValue toJson(const QVariant &v) {
    if (v.isNull())
        return QJsonValue(QJsonValue::Null);
    switch (v.typeId()) {
    case QMetaType::Int:
    case QMetaType::LongLong:
    case QMetaType::UInt:
    case QMetaType::ULongLong:
        return QJsonValue(v.toLongLong());
    case QMetaType::Double:
        return QJsonValue(v.toDouble());
    case QMetaType::QByteArray:
        return QJsonValue(QString::fromUtf8(v.toByteArray()));
    default:
        return QJsonValue(v.toString());
    }
}

int run(const QString &path, const QString &sql, const char *key) {
    QSqlDatabase db = QSqlDatabase::addDatabase(QStringLiteral("QSQLITE"), QStringLiteral("store"));
    if (!db.isValid()) {
        std::fputs("viber-store-dump: the QSQLITE driver is not available\n", stderr);
        return 66;
    }
    db.setDatabaseName(path);
    if (!db.open()) {
        std::fprintf(stderr, "viber-store-dump: open failed: %s\n",
                     db.lastError().text().toUtf8().constData());
        return 67;
    }
    {
        QSqlQuery keyQuery(db);
        QSqlQuery probe(db);
        // The error text of the PRAGMA is not printed: it could echo the key.
        if (!keyQuery.exec(QStringLiteral("PRAGMA hexkey='%1'").arg(QString::fromLatin1(key))) ||
            !probe.exec(QStringLiteral("SELECT count(*) FROM sqlite_master")) || !probe.next()) {
            std::fputs("viber-store-dump: the store does not open with this key\n", stderr);
            db.close();
            return 68;
        }
    }
    int rc = 0;
    {
        QSqlQuery q(db);
        q.setForwardOnly(true);
        if (!q.exec(sql)) {
            std::fprintf(stderr, "viber-store-dump: query failed: %s\n",
                         q.lastError().text().toUtf8().constData());
            rc = 69;
        } else {
            while (q.next()) {
                const QSqlRecord rec = q.record();
                QJsonObject row;
                for (int i = 0; i < rec.count(); ++i)
                    row.insert(rec.fieldName(i), toJson(rec.value(i)));
                const QByteArray line = QJsonDocument(row).toJson(QJsonDocument::Compact);
                std::fwrite(line.constData(), 1, static_cast<size_t>(line.size()), stdout);
                std::fputc('\n', stdout);
            }
        }
    }
    db.close();
    return rc;
}

} // namespace

int main(int argc, char **argv) {
    // key.memory-only: the key is in this process's memory; never dump it.
    prctl(PR_SET_DUMPABLE, 0, 0, 0, 0);
    if (argc != 3) {
        std::fputs("usage: VIBER_HEXKEY=<64 hex> viber-store-dump <viber.db> <SQL>\n", stderr);
        return 64;
    }
    const char *key = std::getenv("VIBER_HEXKEY");
    if (!isHexKey(key)) {
        std::fputs("viber-store-dump: VIBER_HEXKEY must be 64 hex characters\n", stderr);
        return 65;
    }
    QCoreApplication app(argc, argv);
    int rc = run(QString::fromLocal8Bit(argv[1]), QString::fromUtf8(argv[2]), key);
    QSqlDatabase::removeDatabase(QStringLiteral("store"));
    std::fflush(stdout);
    return rc;
}

# mkdb

The database layer of the MK programs: connections to PostgreSQL, MariaDB and SQLite, SQL as text, values that keep the database's own text. Free Pascal, no LCL. Used by mkdata, and by mkcalc through mksheet's query units.

| Unit | What |
|---|---|
| `uDbTypes` | values, kinds, columns of a result, `EDbError` |
| `uSqlText` | the dialects, one statement with `:name` parameters, names |
| `uDbSession` | the connection, the same for every database |
| `uDbPg` | PostgreSQL through `libpq`, loaded when first used |
| `uDbMy` | MariaDB and MySQL through `libmariadb`, loaded when first used; values are written into the SQL as hex text or checked digits |
| `uDbLite` | SQLite files, the library loaded when first used |
| `uDbCatalog` | tables and views: columns, keys, indexes, foreign keys, checks, triggers |
| `uDbConnList` | the list of saved connections, one for all the programs (`~/.config/mk/connections.ini`), never with a password; their passwords in the keyring |
| `uKeyring` | passwords in the desktop's keyring (libsecret) |

A session stays open and is used by one thread at a time; `Cancel` may be called from another. A program with threads needs `cthreads` first in its main `uses`.

```pascal
s := TPgSession.Create;
s.Connect(conn, password, True);                 { True: only reads }
s.Run('select name from t where id = $1', params, @Take, cols);
```

`make test` runs everything. The PostgreSQL and MariaDB tests use servers of their own, made and removed by `tools/testdb.sh`; your own servers are never touched. Without the programs they are skipped and say so.

**State (2026-12-26):** PostgreSQL, MariaDB and SQLite sessions, the catalogue and the list of connections work and are tested with PostgreSQL 17 and MariaDB 11.8. MySQL itself has not been tried.

For a program without threads of its own, `OnWait` is asked while a statement runs, and stops it. For statements somebody else wrote, an SQLite session's `SelectOnly` refuses everything but reading, `ATTACH` and `PRAGMA` too.

GPL-3.0-or-later.

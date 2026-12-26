#!/bin/bash
# Throwaway database servers for the tests: made in a temporary folder, reachable only from this machine, removed at the end.
# Your own servers are never touched.
#
#   tools/testdb.sh run COMMAND [ARG...]   start, run the command, stop and remove; the exit code is the command's
#   tools/testdb.sh start                  start and print the environment (use: eval "$(tools/testdb.sh start)")
#   tools/testdb.sh stop FOLDER            stop and remove what start made (FOLDER is in $MKDB_TESTDB)
#
# The command sees MKDB_PGTEST and MKDB_MYTEST as host|database|user|password|port; a server whose programs
# are not installed is left out, and its variable stays unset.  PGBIN names another folder with initdb and pg_ctl.
set -euo pipefail

# nothing from the user's own environment may point a client at a real server
unset PGHOST PGHOSTADDR PGPORT PGDATABASE PGUSER PGPASSWORD PGPASSFILE PGSERVICE PGSERVICEFILE PGOPTIONS
unset MYSQL_HOST MYSQL_PWD MYSQL_TCP_PORT MYSQL_UNIX_PORT MKDB_PGTEST MKDB_MYTEST

NAME=mkdb
MARK=.mkdb-testdb      # only a folder that holds this is ever removed

say() { echo "testdb: $*" >&2; }

pgbin() {
  if [ -n "${PGBIN:-}" ]; then echo "$PGBIN"; return; fi
  ls -d /usr/lib/postgresql/*/bin 2>/dev/null | sort -V | tail -n 1
}

mariadbd_path() { command -v mariadbd || { [ -x /usr/sbin/mariadbd ] && echo /usr/sbin/mariadbd; } || true; }

free_port() { python3 -I -c 'import socket; s = socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1])'; }

new_password() { python3 -I -c 'import secrets; print(secrets.token_hex(12))'; }

start_pg() {
  local bin port pw
  bin=$(pgbin)
  if [ -z "$bin" ] || [ ! -x "$bin/initdb" ]; then say "no PostgreSQL programs: skipped"; return; fi
  port=$(free_port); pw=$(new_password)
  echo "$pw" > "$DIR/pgpw"
  "$bin/initdb" -D "$DIR/pg" -U $NAME --pwfile="$DIR/pgpw" --auth=scram-sha-256 -E UTF8 --no-locale > "$DIR/initdb.log" 2>&1 \
    || { cat "$DIR/initdb.log" >&2; return 1; }
  "$bin/pg_ctl" -D "$DIR/pg" -l "$DIR/pg.log" -w -o "-p $port -h 127.0.0.1 -k '$DIR' -F" start > /dev/null \
    || { cat "$DIR/pg.log" >&2; return 1; }
  PGPASSWORD=$pw "$bin/psql" -X -q -h 127.0.0.1 -p "$port" -U $NAME -d postgres -v ON_ERROR_STOP=1 -c "create database $NAME"
  PGTEST="127.0.0.1|$NAME|$NAME|$pw|$port"
}

start_my() {
  local server port pw rootpw i
  server=$(mariadbd_path)
  if [ -z "$server" ] || ! command -v mariadb-install-db > /dev/null; then say "no MariaDB programs: skipped"; return; fi
  port=$(free_port); pw=$(new_password); rootpw=$(new_password)
  mariadb-install-db --no-defaults --datadir="$DIR/my" --auth-root-authentication-method=normal --skip-test-db \
    > "$DIR/install.log" 2>&1 || { cat "$DIR/install.log" >&2; return 1; }
  # no network until the accounts are set: a new server's root has no password
  "$server" --no-defaults --datadir="$DIR/my" --socket="$DIR/my.sock" --skip-networking --pid-file="$DIR/my.pid" \
    --log-error="$DIR/my.log" > /dev/null 2>&1 &
  wait_my
  mariadb --no-defaults --skip-ssl -S "$DIR/my.sock" -u root <<SQL
delete from mysql.global_priv where not (User = 'root' and Host = 'localhost') and User <> 'mariadb.sys';
flush privileges;
create database $NAME character set utf8mb4;
create user '$NAME'@'127.0.0.1' identified by '$pw';
grant all on $NAME.* to '$NAME'@'127.0.0.1';
alter user 'root'@'localhost' identified by '$rootpw';
shutdown;
SQL
  for i in $(seq 100); do [ -S "$DIR/my.sock" ] || break; sleep 0.1; done
  "$server" --no-defaults --datadir="$DIR/my" --socket="$DIR/my.sock" --bind-address=127.0.0.1 --port="$port" \
    --skip-name-resolve --pid-file="$DIR/my.pid" --log-error="$DIR/my.log" > /dev/null 2>&1 &
  wait_my
  MYTEST="127.0.0.1|$NAME|$NAME|$pw|$port"
}

wait_my() {
  local i
  for i in $(seq 300); do
    [ -S "$DIR/my.sock" ] && return 0
    sleep 0.1
  done
  cat "$DIR/my.log" >&2
  return 1
}

stop_all() {
  local dir=$1 bin pid i
  [ -f "$dir/$MARK" ] || { say "not a folder of mine: $dir"; return 1; }
  if [ -f "$dir/pg/postmaster.pid" ]; then
    bin=$(pgbin)
    "$bin/pg_ctl" -D "$dir/pg" -m immediate -w stop > /dev/null 2>&1 || say "PostgreSQL did not stop"
  fi
  if [ -f "$dir/my.pid" ]; then
    pid=$(cat "$dir/my.pid")
    kill "$pid" 2>/dev/null || true
    for i in $(seq 200); do kill -0 "$pid" 2>/dev/null || break; sleep 0.1; done
    kill -9 "$pid" 2>/dev/null || true
  fi
  rm -rf -- "$dir"
}

start_all() {
  DIR=$(mktemp -d "${TMPDIR:-/tmp}/mkdb-testdb.XXXXXX")
  touch "$DIR/$MARK"
  trap 'stop_all "$DIR"' EXIT
  trap 'exit 130' INT TERM HUP
  PGTEST=""; MYTEST=""
  start_pg
  start_my
}

case "${1:-}" in
  run)
    shift
    [ $# -gt 0 ] || { say "run what?"; exit 2; }
    start_all
    [ -n "$PGTEST" ] && export MKDB_PGTEST="$PGTEST"
    [ -n "$MYTEST" ] && export MKDB_MYTEST="$MYTEST"
    export MKDB_TESTDB="$DIR"
    "$@"
    ;;
  start)
    start_all
    printf "export MKDB_TESTDB=%q\n" "$DIR"
    [ -n "$PGTEST" ] && printf "export MKDB_PGTEST=%q\n" "$PGTEST"
    [ -n "$MYTEST" ] && printf "export MKDB_MYTEST=%q\n" "$MYTEST"
    trap - EXIT
    ;;
  stop)
    [ $# -eq 2 ] || { say "stop which folder?"; exit 2; }
    stop_all "$2"
    ;;
  *)
    sed -n '2,11p' "$0" >&2
    exit 2
    ;;
esac

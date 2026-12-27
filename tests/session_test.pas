{ mkdb sessions.  SQLite always; PostgreSQL when MKDB_PGTEST holds host|database|user|password|port (tools/testdb.sh).
  "session_test deadline" is for tests/deadline.sh only: it cuts the line in a network of its own. }
program session_test;
{$mode objfpc}{$H+}

uses
  {$IFDEF UNIX}cthreads,{$ENDIF}
  Classes, SysUtils, Process, uDbTypes, uDbSession, uDbPg, uDbLite, uDbMy, uSqlText;

type
  TRows = class
    Rows: array of TDbRow;
    StopAt: Integer;
    FailAt: Integer;
    procedure Take(const row: TDbRow; var stop: Boolean);
  end;

  { connects and asks once, started together with its twin }
  TFirst = class(TThread)
    Conn: TDbConn;
    Password, Error: string;
    Go: PRTLEvent;
    Answer: string;
    procedure Execute; override;
  end;

  TCanceller = class(TThread)
    Session: TDbSession;
    After: Integer;
    At: QWord;
    procedure Execute; override;
  end;

  { "stop after this long", asked by the session itself while it waits }
  TGiveUp = class
    From: QWord;
    After, Asked: Integer;
    function Now_: Boolean;
  end;

var
  Checks, Passed: Integer;
  Got: TRows;

procedure Check(ok: Boolean; const what: string);
begin
  Inc(Checks);
  if ok then Inc(Passed) else WriteLn('FAILED: ', what);
end;

procedure TRows.Take(const row: TDbRow; var stop: Boolean);
begin
  if (FailAt > 0) and (Length(Rows) + 1 = FailAt) then raise Exception.Create('from the caller');
  SetLength(Rows, Length(Rows) + 1);
  Rows[High(Rows)] := Copy(row);
  stop := (StopAt > 0) and (Length(Rows) >= StopAt);
end;

function Ask(s: TDbSession; const sql: string; const params: TDbValues = nil): Int64;
var
  cols: TDbResultColumns;
begin
  Got.Rows := nil;
  Got.StopAt := 0;
  Got.FailAt := 0;
  Result := s.Run(sql, params, @Got.Take, cols);
end;

function One(s: TDbSession; const sql: string): string;
begin
  Ask(s, sql);
  if (Length(Got.Rows) = 0) or (Got.Rows[0][0].State = dsNull) then Result := 'NULL' else Result := Got.Rows[0][0].Text;
end;

function Values(const a: array of TDbValue): TDbValues;
var
  i: Integer;
begin
  Result := nil;
  SetLength(Result, Length(a));
  for i := 0 to High(a) do Result[i] := a[i];
end;

{ the error a statement gives; class ecOther with no message when it gives none }
function Refused(s: TDbSession; const sql: string; out code, constraintName, column: string): TDbErrorClass;
begin
  Result := ecOther;
  code := '';
  constraintName := '';
  column := '';
  try
    s.Exec(sql);
    code := '(it was accepted)';
  except
    on e: EDbError do
    begin
      Result := e.ErrClass;
      code := e.Code;
      constraintName := e.Constraint;
      column := e.Column;
    end;
  end;
end;

procedure TFirst.Execute;
var
  s: TDbSession;
  rows: TRows;
  cols: TDbResultColumns;
begin
  RTLEventWaitFor(Go);
  RTLEventSetEvent(Go);
  rows := TRows.Create;
  case Conn.Kind of
    skPostgres: s := TPgSession.Create;
    skMysql: s := TMySession.Create;
  else
    s := TLiteSession.Create;
  end;
  try
    try
      s.Connect(Conn, Password, True);
      s.Run('select 7', nil, @rows.Take, cols);
      Answer := rows.Rows[0][0].Text;
    except
      on e: Exception do Error := e.Message;
    end;
  finally
    s.Free;
    rows.Free;
  end;
end;

procedure TCanceller.Execute;
begin
  Sleep(After);
  At := GetTickCount64;
  Session.Cancel;
end;

{ must be the first use of the library in the process: two threads load it at the same moment }
procedure BothAtOnce(const conn: TDbConn; const password, name: string);
var
  t: array[0..1] of TFirst;
  go: PRTLEvent;
  i: Integer;
begin
  go := RTLEventCreate;
  for i := 0 to 1 do
  begin
    t[i] := TFirst.Create(True);
    t[i].Conn := conn;
    t[i].Password := password;
    t[i].Go := go;
    t[i].Start;
  end;
  Sleep(50);
  RTLEventSetEvent(go);
  for i := 0 to 1 do t[i].WaitFor;
  for i := 0 to 1 do
  begin
    Check(t[i].Answer = '7', name + ': two first connections at once ' + t[i].Error);
    t[i].Free;
  end;
  RTLEventDestroy(go);
end;

function TGiveUp.Now_: Boolean;
begin
  Inc(Asked);
  Result := GetTickCount64 - From >= After;
end;

{ the same from the thread that runs the statement, for a program with no second thread to cancel from }
procedure WaitTest(s: TDbSession; const slow, name: string);
var
  g: TGiveUp;
  cls: TDbErrorClass;
  code, a, b: string;
  took: Int64;
begin
  g := TGiveUp.Create;
  g.From := GetTickCount64;
  g.After := 500;
  s.OnWait := @g.Now_;
  cls := Refused(s, slow, code, a, b);
  took := Int64(GetTickCount64 - g.From);
  Check((cls = ecCancelled) and (took < 1500) and (g.Asked > 1), Format('%s: stopped when the waiting one says so (%d ms, %s)', [name, took, code]));
  g.From := GetTickCount64;
  Check(One(s, 'select 1') = '1', name + ': and works afterwards');
  s.OnWait := nil;
  g.Free;
end;

procedure CancelTest(s: TDbSession; const slow, name: string);
var
  c: TCanceller;
  cls: TDbErrorClass;
  took: Int64;
  code, a, b: string;
begin
  c := TCanceller.Create(True);
  c.Session := s;
  c.After := 500;
  c.Start;
  cls := Refused(s, slow, code, a, b);
  took := Int64(GetTickCount64) - Int64(c.At);
  c.WaitFor;
  c.Free;
  Check((cls = ecCancelled) and (took < 1000), Format('%s: cancelled from another thread within a second (%d ms, %s)', [name, took, code]));
  Check(One(s, 'select 1') = '1', name + ': the session still works after a cancel');
  WaitTest(s, slow, name);
end;

{ what all the databases must do in the same way.  t has: id integer primary key, name unique and not null, price
  greater than 0, ref pointing at p(id) }
procedure Common(s: TDbSession; const name: string);
var
  code, cons, col, p1, p2: string;
  cls: TDbErrorClass;
  i: Integer;
  cols: TDbResultColumns;
  n: Int64;
begin
  if s.Dialect = sdPostgres then begin p1 := '$1'; p2 := '$2'; end else begin p1 := '?1'; p2 := '?2'; end;
  s.Exec('create table p(id integer primary key)');
  { constraints after the columns: MariaDB reads a REFERENCES beside a column and does nothing with it }
  s.Exec('create table t(id integer primary key, name varchar(100) not null unique, price integer, ref integer, ' +
    'constraint price_positive check (price > 0), foreign key (ref) references p(id))');
  s.Exec('insert into p values (1)');
  n := s.Run('insert into t values (1, ''a'', 1, 1), (2, ''b'', 2, 1), (3, ''c'', 3, null)', nil, nil, cols);
  Check(n = 3, name + ': rows written are counted');
  Check(s.Run('update t set price = price where id > 1', nil, nil, cols) = 2, name + ': rows matched are counted');
  Check(s.Run('update t set price = 1 where id = 99', nil, nil, cols) = 0, name + ': none matched');

  for i := 1 to 200 do
    if One(s, 'select count(*) from t') <> '3' then break;
  Check(i >= 200, name + ': many statements on one session');

  n := Ask(s, 'select name from t where id >= ' + p1 + ' and name <> ' + p2 + ' order by id', Values([DbText('2', dkInteger), DbText(':x''; drop table t; --')]));
  Check((n = 2) and (Got.Rows[0][0].Text = 'b'), name + ': parameters go apart');

  s.Run('select id from t order by id', nil, @Got.Take, cols);
  Check((Length(cols) = 1) and (cols[0].Name = 'id') and (cols[0].Kind = dkInteger), name + ': columns');
  Got.Rows := nil; Got.StopAt := 2;
  s.Run('select id from t order by id', nil, @Got.Take, cols);
  Check(Length(Got.Rows) = 2, name + ': the caller can stop the rows');
  Check(One(s, 'select count(*) from t') = '3', name + ': usable after stopping');
  Got.Rows := nil; Got.StopAt := 0; Got.FailAt := 2;
  try
    s.Run('select id from t order by id', nil, @Got.Take, cols);
    Check(False, name + ': the caller''s exception comes out');
  except
    on e: Exception do Check(e.Message = 'from the caller', name + ': the caller''s exception comes out');
  end;
  Check(One(s, 'select count(*) from t') = '3', name + ': usable after an exception of the caller');

  cls := Refused(s, 'insert into t values (4, ''a'', 1, 1)', code, cons, col);
  Check((cls = ecUnique) and (code <> ''), name + ': unique ' + code);
  if s.Dialect = sdPostgres then Check((code = '23505') and (cons = 't_name_key'), name + ': unique, code and constraint ' + cons)
  else if s.Dialect = sdMysql then Check((code = '1062') and (cons = 'name'), name + ': unique, code and constraint ' + cons)
  else Check((code = '2067') and (col = 'name'), name + ': unique, code and column ' + col);
  cls := Refused(s, 'insert into t values (4, null, 1, 1)', code, cons, col);
  Check((cls = ecNotNull) and (col = 'name'), name + ': not null, with its column ' + code);
  cls := Refused(s, 'insert into t values (4, ''d'', -1, 1)', code, cons, col);
  Check((cls = ecCheck) and (cons = 'price_positive'), name + ': check, with its name ' + cons);
  cls := Refused(s, 'insert into t values (4, ''d'', 1, 9)', code, cons, col);
  Check(cls = ecForeignKey, name + ': foreign key ' + code);
  Refused(s, 'select nonsense from nowhere', code, cons, col);
  Check((code <> '') and (code <> '(it was accepted)'), name + ': a mistake has a code');

  s.BeginWrite;
  s.Exec('delete from t');
  s.Rollback;
  Check(One(s, 'select count(*) from t') = '3', name + ': rollback');
  s.BeginWrite;
  s.Exec('update t set price = 10 where id = 1');
  s.Commit;
  Check(One(s, 'select price from t where id = 1') = '10', name + ': commit');
  s.BeginWrite;
  Refused(s, 'insert into t values (1, ''z'', 1, 1)', code, cons, col);
  if s.Dialect = sdPostgres then
  begin
    try
      s.Commit;
      Check(False, name + ': commit after a failure must not look like success');
    except
      on e: EDbError do Check(True, '');
    end;
  end
  else s.Rollback;
  Check(One(s, 'select count(*) from t') = '3', name + ': after the failed transaction');
end;

procedure ReadOnlyTest(s: TDbSession; const name: string);
var
  code, a, b: string;
  cls: TDbErrorClass;
begin
  cls := Refused(s, 'insert into p values (2)', code, a, b);
  Check(cls = ecDenied, name + ': a write on a read-only session is refused by the database ' + code);
  try
    s.BeginWrite;
    Check(False, name + ': BeginWrite refused');
  except
    on e: EDbError do Check(e.ErrClass = ecDenied, name + ': BeginWrite refused');
  end;
  s.BeginRead;
  Check(One(s, 'select count(*) from p') = '1', name + ': reading in a read transaction');
  s.Rollback;
end;

{ every value must come back as this exact text }
procedure Exact(s: TDbSession; const expr, want, name: string; kind: TDbKind);
var
  ok: Boolean;
begin
  Ask(s, 'select ' + expr);
  if want = 'NULL' then ok := Got.Rows[0][0].State = dsNull
  else ok := (Got.Rows[0][0].State = dsFull) and (Got.Rows[0][0].Text = want);
  if not ok then WriteLn('  ', name, ' ', expr, ' gave ', Got.Rows[0][0].Text);
  Check(ok and (Got.Rows[0][0].Kind = kind), name + ': ' + expr);
end;

procedure LiteTests;
var
  conn: TDbConn;
  s: TLiteSession;
  dir, code, a, b: string;
  t: THandle;
  cls: TDbErrorClass;
  other: TLiteSession;
  start: QWord;
begin
  dir := GetTempDir + 'mkdb-test-' + IntToStr(GetProcessID);
  ForceDirectories(dir);
  conn := Default(TDbConn);
  conn.Kind := skSqlite;
  conn.Database := dir + PathDelim + 'a.sqlite';
  t := FileCreate(conn.Database);       { an empty file is an empty database }
  FileClose(t);

  BothAtOnce(conn, '', 'sqlite');
  s := TLiteSession.Create;
  s.Connect(conn, '', False);
  Common(s, 'sqlite');
  Check(s.LastInsertId <> '0', 'sqlite: last insert id');

  Exact(s, '9007199254740993', '9007199254740993', 'sqlite', dkInteger);
  Exact(s, '-9223372036854775807', '-9223372036854775807', 'sqlite', dkInteger);
  Exact(s, '0.1 + 0.2', '0.30000000000000004', 'sqlite', dkFloat);
  Exact(s, '0.1', '0.1', 'sqlite', dkFloat);
  Exact(s, '''0.10''', '0.10', 'sqlite', dkText);
  Exact(s, 'null', 'NULL', 'sqlite', dkOther);
  Exact(s, '''''', '', 'sqlite', dkText);
  Exact(s, 'x''00ff27''', #0#255'''', 'sqlite', dkBinary);
  Exact(s, '''ü € 😀''', 'ü € 😀', 'sqlite', dkText);
  Ask(s, 'select cast(x''ff41'' as text)');
  Check(Got.Rows[0][0].State = dsBad, 'sqlite: text that is not UTF-8 is marked');
  s.Exec('create table v(d date, b boolean, n numeric(10,2), x blob)');
  s.Exec('insert into v values (?1, ?2, ?3, ?4)', Values([DbText('2026-01-31', dkDate), DbText('1', dkBool), DbText('12.50', dkDecimal), DbText(#1#0#2, dkBinary)]));
  Ask(s, 'select d, b, n, x, typeof(b), typeof(x) from v');
  Check((Got.Rows[0][0].Kind = dkDate) and (Got.Rows[0][0].Text = '2026-01-31'), 'sqlite: a date as stored');
  Check((Got.Rows[0][1].Kind = dkBool) and (Got.Rows[0][4].Text = 'integer'), 'sqlite: a boolean');
  Check(Got.Rows[0][2].Text = '12.5', 'sqlite: a decimal has no exact type, and comes as SQLite keeps it');
  Check((Got.Rows[0][3].Text = #1#0#2) and (Got.Rows[0][5].Text = 'blob'), 'sqlite: bytes both ways');

  Check(Refused(s, 'select 1; select 2', code, a, b) = ecOther, 'sqlite: one statement');
  Check(code <> '(it was accepted)', 'sqlite: a second statement is refused');
  CancelTest(s, 'with recursive n(i) as (select 1 union all select i + 1 from n) select count(*) from n', 'sqlite');

  { a lock held by another: waiting for it can be cancelled too }
  other := TLiteSession.Create;
  other.Connect(conn, '', False);
  other.BeginWrite;
  CancelTest(s, 'update t set price = 1', 'sqlite, waiting for a lock');
  start := GetTickCount64;
  cls := Refused(s, 'update t set price = 1', code, a, b);
  Check((cls = ecLocked) and (GetTickCount64 - start >= 4000), 'sqlite: locked, after waiting');
  other.Rollback;
  other.Free;
  s.Free;

  s := TLiteSession.Create;
  s.Connect(conn, '', True);
  ReadOnlyTest(s, 'sqlite');
  s.Free;

  s := TLiteSession.Create;
  try
    conn.Database := dir + PathDelim + 'none.sqlite';
    s.Connect(conn, '', False);
    Check(False, 'sqlite: a missing file');
  except
    on e: EDbError do Check(not FileExists(conn.Database), 'sqlite: a missing file is not made');
  end;
  conn.Database := ParamStr(0);
  try
    s.Connect(conn, '', True);
    Check(False, 'sqlite: not a database');
  except
    on e: EDbError do Check(not s.Connected, 'sqlite: not a database ' + e.Message);
  end;
  { somebody else's statement: nothing but reading }
  conn.Database := dir + PathDelim + 'a.sqlite';
  s.Connect(conn, '', True);
  Check(One(s, 'select count(*) from pragma_table_info(''t'')') <> '', 'sqlite: the program may use a pragma');
  s.SelectOnly := True;
  Check(One(s, 'select 1') = '1', 'sqlite: select only still selects');
  Check((Refused(s, 'pragma table_info(t)', code, a, b) = ecDenied) and (Refused(s, 'attach database '':memory:'' as x', code, a, b) = ecDenied),
    'sqlite: select only refuses PRAGMA and ATTACH');
  s.SelectOnly := False;
  Check(Refused(s, 'attach database '':memory:'' as x', code, a, b) = ecOther, 'sqlite: and lets them be again');
  s.Free;
  DeleteFile(dir + PathDelim + 'a.sqlite');
  RemoveDir(dir);
end;

function PgConn(out conn: TDbConn; out password: string): Boolean;
var
  p: TStringArray;
begin
  conn := Default(TDbConn);
  password := '';
  p := GetEnvironmentVariable('MKDB_PGTEST').Split('|');
  Result := Length(p) = 5;
  if not Result then exit;
  conn.Kind := skPostgres;
  conn.Host := p[0];
  conn.Database := p[1];
  conn.User := p[2];
  password := p[3];
  conn.Port := StrToInt(p[4]);
end;

procedure PgTests;
var
  conn: TDbConn;
  password, code, a, b: string;
  s: TPgSession;
  cls: TDbErrorClass;
begin
  if not PgConn(conn, password) then
  begin
    WriteLn('  PostgreSQL: skipped (MKDB_PGTEST is not set; tools/testdb.sh sets it)');
    exit;
  end;
  BothAtOnce(conn, password, 'postgres');

  s := TPgSession.Create;
  try
    s.Connect(conn, password + 'x', False);
    Check(False, 'postgres: a wrong password');
  except
    on e: EDbError do Check((e.ErrClass = ecDenied) and not e.NeedPassword and not s.Connected, 'postgres: a wrong password ' + e.Message);
  end;
  try
    s.Connect(conn, '', False);
    Check(False, 'postgres: no password');
  except
    on e: EDbError do Check(e.NeedPassword, 'postgres: a password is asked for');
  end;
  s.Connect(conn, password, False);
  Check(s.Connected and (s.ServerVersion > 90000), 'postgres: the right password');
  Common(s, 'postgres');

  Exact(s, '9007199254740993::bigint', '9007199254740993', 'postgres', dkInteger);
  Exact(s, '0.10::numeric(10,2)', '0.10', 'postgres', dkDecimal);
  Exact(s, '123456789012345678901234567890.000000001::numeric', '123456789012345678901234567890.000000001', 'postgres', dkDecimal);
  Exact(s, '''NaN''::numeric', 'NaN', 'postgres', dkDecimal);
  Exact(s, '(0.1::float8 + 0.2::float8)', '0.30000000000000004', 'postgres', dkFloat);
  Exact(s, 'null::text', 'NULL', 'postgres', dkText);
  Exact(s, '''''::text', '', 'postgres', dkText);
  Exact(s, 'true', 't', 'postgres', dkBool);
  Exact(s, '''2026-01-31''::date', '2026-01-31', 'postgres', dkDate);
  Exact(s, '''infinity''::date', 'infinity', 'postgres', dkDate);
  Exact(s, '''23:59:59.5''::time', '23:59:59.5', 'postgres', dkTime);
  Exact(s, '''2026-01-31 12:00:00.000001''::timestamp', '2026-01-31 12:00:00.000001', 'postgres', dkTimestamp);
  s.Exec('set timezone = ''UTC''');
  Exact(s, '''2026-01-31 12:00:00+00''::timestamptz', '2026-01-31 12:00:00+00', 'postgres', dkTimestampTz);
  Exact(s, '''1 day 02:00''::interval', '1 day 02:00:00', 'postgres', dkInterval);
  Exact(s, '''{"a": 1}''::jsonb', '{"a": 1}', 'postgres', dkJson);
  Exact(s, '''00000000-0000-0000-0000-000000000001''::uuid', '00000000-0000-0000-0000-000000000001', 'postgres', dkUuid);
  Exact(s, 'b''101''::bit(3)', '101', 'postgres', dkBits);
  Exact(s, '''\x00ff27''::bytea', #0#255'''', 'postgres', dkBinary);
  Exact(s, 'array[1,2]', '{1,2}', 'postgres', dkOther);
  Exact(s, '''ü € 😀''::text', 'ü € 😀', 'postgres', dkText);
  Ask(s, 'select $1::bytea = ''\x010002''::bytea', Values([DbText(#1#0#2, dkBinary)]));
  Check(Got.Rows[0][0].Text = 't', 'postgres: bytes as a parameter');
  s.Exec('create type mood as enum (''glad'', ''sad'')');
  s.Connect(conn, password, False);               { the enum types are read on connecting }
  Exact(s, '''sad''::mood', 'sad', 'postgres', dkEnum);

  CancelTest(s, 'select pg_sleep(30)', 'postgres');
  Check(Refused(s, 'copy p to stdout', code, a, b) = ecOther, 'postgres: COPY is refused');
  Check(not s.Connected, 'postgres: and ends the connection');
  s.Connect(conn, password, False);
  Check(Refused(s, 'select 1; select 2', code, a, b) <> ecCancelled, 'postgres: one statement');
  Check(code = '42601', 'postgres: a second statement is refused ' + code);

  s.Exec('set lock_timeout = ''200ms''');
  with TPgSession.Create do
  try
    Connect(conn, password, False);
    BeginWrite;
    Exec('update t set price = 5 where id = 1');
    cls := Refused(s, 'update t set price = 6 where id = 1', code, a, b);
    Check((cls = ecLocked) and (code = '55P03'), 'postgres: locked ' + code);
    Rollback;
  finally
    Free;
  end;

  { the server ends the connection: it is said to be lost, and Connect brings it back }
  with TPgSession.Create do
  try
    Connect(conn, password, False);
    Exec('select pg_terminate_backend(' + One(s, 'select pg_backend_pid()') + ')');
  finally
    Free;
  end;
  cls := Refused(s, 'select 1', code, a, b);
  Check((cls = ecLost) and not s.Connected, 'postgres: a lost connection ' + code);
  Check(Refused(s, 'select 1', code, a, b) = ecLost, 'postgres: and stays lost');
  s.Connect(conn, password, True);
  Check(One(s, 'select 1') = '1', 'postgres: connected again');
  ReadOnlyTest(s, 'postgres');
  try
    s.Exec('select nothing from nowhere');
    Check(False, 'postgres: an error');
  except
    on e: EDbError do Check((Pos('LINE 1', e.Full) > 0) and (Pos('LINE 1', e.Message) = 0), 'postgres: the whole report is kept beside the message');
  end;
  s.Free;
end;

function MyConn(out conn: TDbConn; out password: string): Boolean;
var
  p: TStringArray;
begin
  conn := Default(TDbConn);
  password := '';
  p := GetEnvironmentVariable('MKDB_MYTEST').Split('|');
  Result := Length(p) = 5;
  if not Result then exit;
  conn.Kind := skMysql;
  conn.Host := p[0];
  conn.Database := p[1];
  conn.User := p[2];
  password := p[3];
  conn.Port := StrToInt(p[4]);
end;

procedure MyTests;
var
  conn: TDbConn;
  password, code, a, b: string;
  s: TMySession;
  other: TMySession;
  cls: TDbErrorClass;
begin
  if not MyConn(conn, password) then
  begin
    WriteLn('  MariaDB: skipped (MKDB_MYTEST is not set; tools/testdb.sh sets it)');
    exit;
  end;
  BothAtOnce(conn, password, 'mariadb');

  s := TMySession.Create;
  try
    s.Connect(conn, password + 'x', False);
    Check(False, 'mariadb: a wrong password');
  except
    on e: EDbError do Check((e.ErrClass = ecDenied) and not e.NeedPassword and not s.Connected, 'mariadb: a wrong password ' + e.Message);
  end;
  try
    s.Connect(conn, '', False);
    Check(False, 'mariadb: no password');
  except
    on e: EDbError do Check(e.NeedPassword, 'mariadb: a password is asked for');
  end;
  s.Connect(conn, password, False);
  Check(s.Connected and (s.ServerVersion > 100000), 'mariadb: the right password');
  Common(s, 'mariadb');

  Exact(s, '9007199254740993', '9007199254740993', 'mariadb', dkInteger);
  Exact(s, 'cast(''0.10'' as decimal(10,2))', '0.10', 'mariadb', dkDecimal);
  Exact(s, 'cast(''123456789012345678901234567890.000000001'' as decimal(40,9))', '123456789012345678901234567890.000000001', 'mariadb', dkDecimal);
  Exact(s, 'null', 'NULL', 'mariadb', dkOther);
  Exact(s, '''''', '', 'mariadb', dkText);
  Exact(s, 'cast(''2026-01-31'' as date)', '2026-01-31', 'mariadb', dkDate);
  Exact(s, 'cast(''23:59:59.5'' as time(1))', '23:59:59.5', 'mariadb', dkTime);
  Exact(s, 'cast(''2026-01-31 12:00:00.000001'' as datetime(6))', '2026-01-31 12:00:00.000001', 'mariadb', dkTimestamp);
  Exact(s, 'x''00ff27''', #0#255'''', 'mariadb', dkBinary);
  Exact(s, '''ü € 😀''', 'ü € 😀', 'mariadb', dkText);
  s.Exec('create table v(b boolean, m bit(3), one bit(1), e enum(''sad'', ''glad''), f set(''a'', ''b''), u bigint unsigned, ' +
    'x blob, t text, d double, stamp timestamp null)');
  s.Exec('insert into v values (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, null)', Values([DbText('1', dkBool), DbText('101', dkBits),
    DbText('1', dkBool), DbText('glad', dkEnum), DbText('a,b', dkSet), DbText('18446744073709551615', dkDecimal),
    DbText(#1#0#2, dkBinary), DbText('it''s \ ?1 -- "x"'), DbText('0.30000000000000004', dkFloat)]));
  Ask(s, 'select b, m, one, e, f, u, x, t, d, stamp from v');
  Check((Got.Rows[0][0].Kind = dkBool) and (Got.Rows[0][0].Text = '1'), 'mariadb: a boolean');
  Check((Got.Rows[0][1].Kind = dkBits) and (Got.Rows[0][1].Text = '101'), 'mariadb: bits ' + Got.Rows[0][1].Text);
  Check((Got.Rows[0][2].Kind = dkBool) and (Got.Rows[0][2].Text = '1'), 'mariadb: one bit');
  Check((Got.Rows[0][3].Kind = dkEnum) and (Got.Rows[0][3].Text = 'glad'), 'mariadb: an enum');
  Check((Got.Rows[0][4].Kind = dkSet) and (Got.Rows[0][4].Text = 'a,b'), 'mariadb: a set');
  Check(Got.Rows[0][5].Text = '18446744073709551615', 'mariadb: the largest unsigned number');
  Check((Got.Rows[0][6].Kind = dkBinary) and (Got.Rows[0][6].Text = #1#0#2), 'mariadb: bytes both ways');
  Check(Got.Rows[0][7].Text = 'it''s \ ?1 -- "x"', 'mariadb: quotes, a backslash and marks stay text ' + Got.Rows[0][7].Text);
  Check((Got.Rows[0][8].Kind = dkFloat) and (Got.Rows[0][8].Text = '0.30000000000000004'), 'mariadb: a double ' + Got.Rows[0][8].Text);
  Check((Got.Rows[0][9].Kind = dkTimestampTz) and (Got.Rows[0][9].State = dsNull), 'mariadb: a time with a zone');
  Ask(s, 'select ''?1'', `id`, ?1 from p /* ?2 */', Values([DbText('5', dkInteger)]));
  Check((Got.Rows[0][0].Text = '?1') and (Got.Rows[0][2].Text = '5'), 'mariadb: marks in quotes and comments are left alone');
  Ask(s, 'select 10-?1', Values([DbText('-3', dkInteger)]));
  Check(Got.Rows[0][0].Text = '13', 'mariadb: a minus before a negative number');
  Ask(s, 'select ?1', Values([DbText('1; drop table p', dkInteger)]));
  Check(Got.Rows[0][0].Text = '1; drop table p', 'mariadb: what is no number is sent as text');
  Ask(s, 'select count(*) from t where id = ?1', Values([DbText('9007199254740993', dkInteger)]));
  Check(Got.Rows[0][0].Text = '0', 'mariadb: a large key is compared as digits');

  CancelTest(s, 'select sleep(30)', 'mariadb');
  CancelTest(s, 'select benchmark(1000000000, sha2(''x'', 512))', 'mariadb, working');
  Check(Refused(s, 'select 1; select 2', code, a, b) = ecOther, 'mariadb: one statement');
  Check(code = '1064', 'mariadb: a second statement is refused ' + code);

  other := TMySession.Create;
  try
    other.Connect(conn, password, False);
    other.Exec('set session innodb_lock_wait_timeout = 1');
    s.BeginWrite;
    s.Exec('update t set price = 5 where id = 1');
    other.BeginWrite;
    cls := Refused(other, 'update t set price = 6 where id = 1', code, a, b);
    Check((cls = ecLocked) and (code = '1205'), 'mariadb: locked ' + code);
    other.Rollback;
    s.Rollback;
  finally
    other.Free;
  end;

  { the server ends the connection: it is said to be lost, and Connect brings it back }
  other := TMySession.Create;
  try
    other.Connect(conn, password, False);
    other.Exec('kill ' + One(s, 'select connection_id()'));
  finally
    other.Free;
  end;
  Sleep(200);
  cls := Refused(s, 'select 1', code, a, b);
  Check((cls = ecLost) and not s.Connected, 'mariadb: a lost connection ' + code);
  Check(Refused(s, 'select 1', code, a, b) = ecLost, 'mariadb: and stays lost');
  s.Connect(conn, password, True);
  Check(One(s, 'select 1') = '1', 'mariadb: connected again');
  ReadOnlyTest(s, 'mariadb');
  s.Free;
end;

{ in a network namespace of its own (tests/deadline.sh): packets to the server are dropped without a word }
procedure DeadLine(kind: TDbServerKind);
var
  conn: TDbConn;
  password, code, a, b, out1, name: string;
  s: TDbSession;
  cls: TDbErrorClass;
  start, took: QWord;

  procedure Nft(const args: array of string);
  begin
    if not RunCommand('/usr/sbin/nft', args, out1) then raise Exception.Create('nft failed');
  end;

begin
  if kind = skPostgres then
  begin
    if not PgConn(conn, password) then begin Check(False, 'no server'); exit; end;
    s := TPgSession.Create;
    name := 'postgres';
  end
  else
  begin
    if not MyConn(conn, password) then exit;
    s := TMySession.Create;
    name := 'mariadb';
  end;
  s.Connect(conn, password, True);
  Check(One(s, 'select 1') = '1', 'before the line dies');
  Nft(['add', 'table', 'inet', 't']);
  Nft(['add', 'chain', 'inet', 't', 'i', '{ type filter hook input priority 0 ; }']);
  { the statement reaches the server, and then nothing more comes: the hardest case, nothing of ours is waiting to be sent }
  Nft(['add', 'rule', 'inet', 't', 'i', 'tcp', 'sport', IntToStr(conn.Port), 'drop']);
  Nft(['add', 'rule', 'inet', 't', 'i', 'tcp', 'dport', IntToStr(conn.Port), 'drop']);
  start := GetTickCount64;
  cls := Refused(s, 'select 1', code, a, b);
  took := (GetTickCount64 - start) div 1000;
  WriteLn('  ', name, ': a dead line was noticed after ', took, ' s');
  Check((cls = ecLost) and (took <= 60), name + ': a dead line is noticed within a minute');
  Nft(['delete', 'table', 'inet', 't']);
  s.Free;
end;

begin
  {$IFDEF WINDOWS}
  { as the programs with windows do (the LCL sets it): strings are UTF-8 }
  SetMultiByteConversionCodePage(CP_UTF8);
  SetMultiByteRTLFileSystemCodePage(CP_UTF8);
  {$ENDIF}
  Got := TRows.Create;
  if ParamStr(1) = 'deadline' then
  begin
    DeadLine(skPostgres);
    DeadLine(skMysql);
  end
  else
  begin
    LiteTests;
    PgTests;
    MyTests;
  end;
  Got.Free;
  WriteLn('session: ', Passed, '/', Checks, ' checks passed');
  if Passed <> Checks then Halt(1);
end.

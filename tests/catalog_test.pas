{ mkdb catalogue: the same made-up tables in SQLite and, with MKDB_PGTEST, in PostgreSQL }
program catalog_test;
{$mode objfpc}{$H+}

uses
  {$IFDEF UNIX}cthreads,{$ENDIF}
  Classes, SysUtils, uDbTypes, uDbSession, uSqlText, uDbPg, uDbLite, uDbMy, uDbCatalog, uDbConnList, uKeyring;

var
  Checks, Passed: Integer;

procedure Check(ok: Boolean; const what: string);
begin
  Inc(Checks);
  if ok then Inc(Passed) else WriteLn('FAILED: ', what);
end;

function Find(const c: TCatalog; const name: string): TCatTable;
var
  t: TCatTable;
begin
  for t in c do
    if t.Name = name then exit(t);
  Result := Default(TCatTable);
  Check(False, 'no table ' + name);
end;

procedure Run(s: TDbSession; const name: string);
var
  cat: TCatalog;
  t: TCatTable;
  lite, my: Boolean;
begin
  lite := s.Dialect = sdSqlite;
  my := s.Dialect = sdMysql;
  s.Exec('create table kind(a integer, b integer, label varchar(50) not null unique, primary key (b, a))');
  s.Exec('create table thing(id integer primary key, name varchar(100) default ''x'', price numeric(10,2), ' +
    'a integer, b integer, note text check (note <> ''check (not one)''), constraint positive check (price > 0), ' +
    'foreign key (b, a) references kind(b, a))');
  s.Exec('create index thing_name on thing(name)');
  s.Exec('create view cheap as select * from thing where price < 10');
  if lite then s.Exec('create trigger t1 after insert on thing begin select 1; end')
  else if my then
  begin
    s.Exec('create trigger t1 before insert on thing for each row set new.name = new.name');
    s.Exec('alter table thing comment = ''Things''');
    s.Exec('alter table thing modify name varchar(100) default ''x'' comment ''what it is called''');
  end
  else
  begin
    s.Exec('create function f() returns trigger language plpgsql as ''begin return new; end''');
    s.Exec('create trigger t1 before insert on thing for each row execute function f()');
    s.Exec('comment on table thing is ''Things''');
    s.Exec('comment on column thing.name is ''what it is called''');
  end;
  cat := ReadCatalog(s);
  Check(Length(cat) = 3, name + ': three of them ' + IntToStr(Length(cat)));
  t := Find(cat, 'thing');
  Check((Length(t.Columns) = 6) and (t.Columns[1].Name = 'name') and (t.Columns[1].Kind = dkText), name + ': columns');
  Check(Pos('x', t.Columns[1].DefaultText) > 0, name + ': default');
  Check((t.Columns[2].Kind = dkDecimal) and (t.Columns[0].Kind = dkInteger), name + ': kinds');
  Check((Length(t.Key) = 1) and (t.Key[0] = 0) and (t.Columns[0].NotNull), name + ': key');
  { MariaDB makes an index for a foreign key }
  if my then Check((Length(t.Indexed) = 2) and (Length(t.IndexText) = 2), name + ': indexes')
  else
  begin
    Check((Length(t.Indexed) = 1) and (t.Indexed[0] = 'name'), name + ': index');
    Check((Length(t.IndexText) = 1) and (Pos('index thing_name: ', t.IndexText[0]) = 1) and (Pos('(name)', t.IndexText[0]) > 0), name + ': index in full');
  end;
  Check(Length(t.Checks) = 2, name + ': checks ' + IntToStr(Length(t.Checks)));
  Check((Length(t.Checks) = 2) and ((Pos('positive', t.Checks[0]) = 1) or (Pos('positive', t.Checks[1]) = 1)), name + ': a check with its name');
  if my then Check((Length(t.ForeignKeys) = 1) and (t.ForeignKeys[0] = 'FOREIGN KEY (`b`, `a`) REFERENCES `kind` (`b`, `a`)'), name + ': foreign key')
  else Check((Length(t.ForeignKeys) = 1) and (Pos('(b, a)', t.ForeignKeys[0]) > 0) and (Pos('kind', t.ForeignKeys[0]) > 0), name + ': foreign key');
  Check((Length(t.Triggers) = 1) and (Pos('t1', t.Triggers[0]) > 0), name + ': trigger');
  if lite then Check(t.Rowid = 'rowid', name + ': rowid')
  else if my then Check((t.Comment = 'Things') and (t.Columns[1].Comment = 'what it is called') and (t.Schema = '') and t.Current, name + ': comments')
  else Check((t.Comment = 'Things') and (t.Columns[1].Comment = 'what it is called') and (t.Schema = 'public') and t.Current, name + ': comments, schema');
  t := Find(cat, 'kind');
  Check((Length(t.Key) = 2) and (t.Columns[t.Key[0]].Name = 'b') and (t.Columns[t.Key[1]].Name = 'a'), name + ': compound key in its order');
  Check(t.Columns[2].Unique and t.Columns[2].NotNull, name + ': unique');
  t := Find(cat, 'cheap');
  Check(t.IsView and (Pos('price', t.ViewText) > 0) and (Length(t.Key) = 0), name + ': view');
end;

{ what a foreign key does when its target goes is part of what is said of it }
procedure Actions(s: TDbSession; const name: string);
var
  t: TCatTable;
begin
  s.Exec('create table mother (id integer primary key)');
  s.Exec('create table child (id integer primary key, m integer, foreign key (m) references mother (id) on delete cascade)');
  t := Find(ReadCatalog(s), 'child');
  Check((Length(t.ForeignKeys) = 1) and (Pos('ON DELETE CASCADE', t.ForeignKeys[0]) > 0), name + ': what happens on delete');
end;

var
  conn: TDbConn;
  s: TDbSession;
  p: TStringArray;
  dir: string;
  list: TDbSavedList;
begin
  dir := GetTempDir + 'mkdb-cat-' + IntToStr(GetProcessID) + PathDelim;
  ForceDirectories(dir);
  FileClose(FileCreate(dir + 'a.sqlite'));
  conn := Default(TDbConn);
  conn.Kind := skSqlite;
  conn.Database := dir + 'a.sqlite';
  s := TLiteSession.Create;
  s.Connect(conn, '', False);
  Run(s, 'sqlite');
  Actions(s, 'sqlite');
  s.Free;

  SetLength(list, 2);
  list[0] := Default(TDbSaved);
  list[0].Name := 'Shop';
  list[0].Conn.Kind := skPostgres;
  list[0].Conn.Host := 'db.invalid';
  list[0].Conn.Port := 5433;
  list[0].Conn.Database := 'shop';
  list[0].Conn.User := 'ann';
  list[0].AskPassword := True;
  list[1].Name := 'File';
  list[1].Conn := conn;
  SaveConnections(dir + 'c.ini', list);
  SaveConnections(dir + 'c.ini', list);
  list := LoadConnections(dir + 'c.ini');
  Check((Length(list) = 2) and (list[0].Name = 'Shop') and (list[0].Conn.Port = 5433) and list[0].AskPassword
    and (list[1].Conn.Kind = skSqlite) and (list[1].Conn.Database = conn.Database), 'connections kept');
  Check((AccountOf(list[0].Conn) = 'ann@db.invalid:5433/shop') and (AccountOf(list[1].Conn) = ''), 'accounts');
  { the keyring itself is the user's own: it is not written to by a test }
  Check(KeyringSchema <> '', 'the keyring has a name of its own');
  DeleteFile(dir + 'a.sqlite');
  DeleteFile(dir + 'c.ini');
  RemoveDir(dir);

  p := GetEnvironmentVariable('MKDB_PGTEST').Split('|');
  if Length(p) = 5 then
  begin
    conn := Default(TDbConn);
    conn.Host := p[0];
    conn.Database := p[1];
    conn.User := p[2];
    conn.Port := StrToInt(p[4]);
    s := TPgSession.Create;
    s.Connect(conn, p[3], False);
    Run(s, 'postgres');
    s.Free;
  end
  else WriteLn('  PostgreSQL: skipped');
  p := GetEnvironmentVariable('MKDB_MYTEST').Split('|');
  if Length(p) = 5 then
  begin
    conn := Default(TDbConn);
    conn.Kind := skMysql;
    conn.Host := p[0];
    conn.Database := p[1];
    conn.User := p[2];
    conn.Port := StrToInt(p[4]);
    s := TMySession.Create;
    s.Connect(conn, p[3], False);
    Run(s, 'mariadb');
    s.Free;
  end
  else WriteLn('  MariaDB: skipped');
  WriteLn('catalog: ', Passed, '/', Checks, ' checks passed');
  if Passed <> Checks then Halt(1);
end.

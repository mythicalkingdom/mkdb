{ mkdb - the database layer of the MK programs (no GUI).
  Copyright (C) 2026 The mkdb authors

  This program is free software: you can redistribute it and/or modify
  it under the terms of the GNU General Public License as published by
  the Free Software Foundation, either version 3 of the License, or
  (at your option) any later version.

  This program is distributed in the hope that it will be useful,
  but WITHOUT ANY WARRANTY; without even the implied warranty of
  MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
  GNU General Public License for more details.

  You should have received a copy of the GNU General Public License
  along with this program.  If not, see <https://www.gnu.org/licenses/>. }

{ The shared list of connections, in a folder of its own. }
program connlist_test;
{$mode objfpc}{$H+}

uses
  Classes, SysUtils, uDbSession, uDbConnList;

var
  Checks, Passed: Integer;
  Dir: string;

procedure Check(ok: Boolean; const what: string);
begin
  Inc(Checks);
  if ok then Inc(Passed) else WriteLn('  FAIL: ', what);
end;

procedure Write_(const fileName, text: string);
var
  l: TStringList;
begin
  l := TStringList.Create;
  l.Text := text;
  l.SaveToFile(fileName);
  l.Free;
end;

function Read_(const fileName: string): string;
var
  l: TStringList;
begin
  l := TStringList.Create;
  l.LoadFromFile(fileName);
  Result := l.Text;
  l.Free;
end;

procedure Import_;
var
  shared, calc, data, before: string;
  list: TDbSavedList;
  i: Integer;
begin
  shared := Dir + 'mk' + PathDelim + 'connections.ini';
  calc := Dir + 'calc.ini';
  data := Dir + 'data.ini';
  ImportOldLists(shared, calc, data);
  Check(not FileExists(shared), 'nothing to bring over: no file');
  Write_(calc, '[shop]' + LineEnding + 'kind=sqlite' + LineEnding + 'path=/x/shop.db' + LineEnding +
    '[office]' + LineEnding + 'kind=mysql' + LineEnding + 'host=a' + LineEnding + 'port=0' + LineEnding +
    'database=d' + LineEnding + 'user=u' + LineEnding + 'password=ask' + LineEnding +
    '[same]' + LineEnding + 'kind=postgresql' + LineEnding + 'host=h' + LineEnding + 'database=d' + LineEnding + 'user=u');
  Write_(data, '[connection1]' + LineEnding + 'name=Office' + LineEnding + 'kind=postgresql' + LineEnding + 'host=b' + LineEnding +
    'database=d' + LineEnding + 'user=u' + LineEnding + 'keeppassword=yes' + LineEnding +
    '[connection2]' + LineEnding + 'name=same' + LineEnding + 'kind=postgresql' + LineEnding + 'host=h' + LineEnding +
    'database=d' + LineEnding + 'user=u');
  before := Read_(calc) + Read_(data);
  ImportOldLists(shared, calc, data);
  list := LoadConnections(shared);
  Check(Length(list) = 4, 'both lists, the one they shared once: ' + IntToStr(Length(list)));
  i := ConnectionIndex(list, 'shop');
  Check((i >= 0) and (list[i].Conn.Kind = skSqlite) and (list[i].Conn.Database = '/x/shop.db'), 'mkcalc''s file of SQLite');
  i := ConnectionIndex(list, 'office');
  Check((i >= 0) and (list[i].Conn.Kind = skMysql) and list[i].AskPassword, 'mkcalc''s name stays its own');
  i := ConnectionIndex(list, 'Office 2');
  Check((i >= 0) and (list[i].Conn.Host = 'b') and not list[i].AskPassword, 'mkdata''s other one of that name gets a number');
  Check(Read_(calc) + Read_(data) = before, 'the old files are left as they were');
  DropConnection(shared, 'shop');
  DropConnection(shared, 'office');
  DropConnection(shared, 'Office 2');
  DropConnection(shared, 'same');
  ImportOldLists(shared, calc, data);
  Check(FileExists(shared) and (Length(LoadConnections(shared)) = 0), 'an emptied list stays empty');
end;

procedure Keeping;
var
  f: string;
  list: TDbSavedList;
  c: TDbSaved;
begin
  f := Dir + 'keep.ini';
  Write_(f, '[connection1]' + LineEnding + 'name=a' + LineEnding + 'kind=sqlite' + LineEnding + 'database=/a' + LineEnding +
    'later=kept' + LineEnding + '[connection2]' + LineEnding + 'name=z' + LineEnding + 'kind=oracle' + LineEnding + 'host=zz');
  list := LoadConnections(f);
  Check((Length(list) = 1) and (list[0].Name = 'a'), 'a kind not known here is not shown');
  c := list[0];
  c.Name := 'a';
  c.Conn.Database := '/b';
  PutConnection(f, 'A', c);
  Check((Pos('later=kept', Read_(f)) > 0) and (Pos('kind=oracle', Read_(f)) > 0) and (Pos('host=zz', Read_(f)) > 0),
    'what is not known here is kept');
  list := LoadConnections(f);
  Check((Length(list) = 1) and (list[0].Conn.Database = '/b'), 'changed where it was');
  c.Name := 'b';
  PutConnection(f, 'a', c);
  list := LoadConnections(f);
  Check((Length(list) = 1) and (list[0].Name = 'b'), 'renamed, not doubled');
  c.Name := 'c';
  PutConnection(f, '', c);
  Check(Length(LoadConnections(f)) = 2, 'added');
  Check(ConnectionsFileFor(Dir) = IncludeTrailingPathDelimiter(Dir) + 'connections.ini', 'a folder of one''s own keeps its own list');
end;

procedure Accounts;
var
  c: TDbConn;
begin
  c := Default(TDbConn);
  c.User := 'u';
  c.Host := 'h';
  c.Database := 'd';
  Check(AccountOf(c) = 'u@h:0/d', 'account: PostgreSQL');
  c.Kind := skMysql;
  Check(AccountOf(c) = 'mysql:u@h:0/d', 'account: MariaDB is another');
  c.Kind := skSqlite;
  Check(AccountOf(c) = '', 'account: none for a file');
end;

begin
  Dir := IncludeTrailingPathDelimiter(GetTempDir) + 'mkdb-connlist-' + IntToStr(GetProcessID) + PathDelim;
  ForceDirectories(Dir);
  Import_;
  Keeping;
  Accounts;
  DeleteFile(Dir + 'calc.ini');
  DeleteFile(Dir + 'data.ini');
  DeleteFile(Dir + 'keep.ini');
  DeleteFile(Dir + 'mk' + PathDelim + 'connections.ini');
  RemoveDir(Dir + 'mk');
  RemoveDir(Dir);
  WriteLn('connlist: ', Passed, '/', Checks, ' checks passed');
  if Passed <> Checks then Halt(1);
end.

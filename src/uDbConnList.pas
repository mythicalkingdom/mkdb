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

{ The list of connections, one for the MK programs, and the passwords that go with it.  The list is an ini file and
  never holds a password; those are in the desktop's keyring.

  Because two programs read and write it, it is read afresh before every change, what one of them does not know about
  is kept, and it is replaced in one step. }
unit uDbConnList;
{$mode objfpc}{$H+}

interface

uses
  Classes, SysUtils, IniFiles, uDbSession;

type
  TDbSaved = record
    Name: string;                { the programs tell connections apart by it, whatever its letters' case }
    Conn: TDbConn;
    AskPassword: Boolean;       { do not keep it in the keyring }
  end;
  TDbSavedList = array of TDbSaved;

{ the file for a program whose settings are in dir: the shared one when that is the program's usual folder, and one
  in dir itself when it has been told to keep its settings elsewhere (as a test does) }
function ConnectionsFileFor(const dir: string): string;
{ <settings>/mk/connections.ini.  The first time, what mkcalc and mkdata each had is brought into it }
function SharedConnectionsFile: string;
{ the two old lists into a shared file that is not there yet; the old files stay.  mkcalc's names are kept as they
  are, because workbooks refer to them; a different connection of mkdata's with the same name gets a number }
procedure ImportOldLists(const shared, calcFile, dataFile: string);

{ kinds this version does not know are left out, and left in the file }
function LoadConnections(const fileName: string): TDbSavedList;
{ the list as a whole: what is not in it goes }
procedure SaveConnections(const fileName: string; const list: TDbSavedList);
{ one connection added, or changed where the one called oldName was }
procedure PutConnection(const fileName, oldName: string; const c: TDbSaved);
procedure DropConnection(const fileName, name: string);
{ -1 when there is none of that name }
function ConnectionIndex(const list: TDbSavedList; const name: string): Integer;

{ who the password belongs to; '' for a database that has none }
function AccountOf(const conn: TDbConn): string;
{ the kept password, '' when there is none; one kept under a program's own name is found and taken over }
function SavedPassword(const conn: TDbConn): string;
function StorePassword(const conn: TDbConn; const labelText, password: string; out why: string): Boolean;
procedure ForgetPassword(const conn: TDbConn);

implementation

uses
  uKeyring;

const
  CalcSchema = 'org.mythicalkingdom.mkcalc.Database';
  DataSchema = 'org.mythicalkingdom.mkdata.Database';
  Kinds: array[TDbServerKind] of string = ('postgresql', 'sqlite', 'mariadb');
  Keeps: array[Boolean] of string = ('yes', 'no');
  Head = 'mk';                   { a section of its own, so that an emptied list still is a file }

function KindOfText(const s: string; out kind: TDbServerKind): Boolean;
begin
  Result := True;
  case LowerCase(s) of
    'postgresql': kind := skPostgres;
    'sqlite': kind := skSqlite;
    'mariadb', 'mysql': kind := skMysql;
  else
    Result := False;
  end;
end;

function ConnectionIndex(const list: TDbSavedList; const name: string): Integer;
var
  i: Integer;
begin
  for i := 0 to High(list) do
    if SameText(list[i].Name, name) then exit(i);
  Result := -1;
end;

{ the settings folder of all programs: the parent of this program's own }
function SettingsRoot: string;
begin
  Result := ExtractFilePath(ExcludeTrailingPathDelimiter(GetAppConfigDir(False)));
end;

function SharedConnectionsFile: string;
begin
  Result := SettingsRoot + 'mk' + PathDelim + 'connections.ini';
  if not FileExists(Result) then
    ImportOldLists(Result, SettingsRoot + 'mkcalc' + PathDelim + 'connections.ini',
      SettingsRoot + 'mkdata' + PathDelim + 'connections.ini');
end;

function ConnectionsFileFor(const dir: string): string;
begin
  if SameFileName(IncludeTrailingPathDelimiter(dir), IncludeTrailingPathDelimiter(GetAppConfigDir(False))) then
    Result := SharedConnectionsFile
  else
    Result := IncludeTrailingPathDelimiter(dir) + 'connections.ini';
end;

{ a section's name is its connection's: the value "name", or in mkcalc's old file the section itself }
function ReadOne(ini: TCustomIniFile; const section: string; const usual: string; out c: TDbSaved): Boolean;
begin
  c := Default(TDbSaved);
  c.Name := ini.ReadString(section, 'name', section);
  Result := KindOfText(ini.ReadString(section, 'kind', usual), c.Conn.Kind);
  c.Conn.Host := ini.ReadString(section, 'host', '');
  c.Conn.Port := ini.ReadInteger(section, 'port', 0);
  c.Conn.Database := ini.ReadString(section, 'database', '');
  c.Conn.User := ini.ReadString(section, 'user', '');
  c.Conn.SslMode := ini.ReadString(section, 'sslmode', '');
  c.AskPassword := ini.ReadString(section, 'keeppassword', 'yes') = 'no';
end;

function LoadList(const fileName, usual: string): TDbSavedList;
var
  ini: TMemIniFile;
  names: TStringList;
  s: string;
  c: TDbSaved;
begin
  Result := nil;
  if not FileExists(fileName) then exit;
  ini := TMemIniFile.Create(fileName);
  names := TStringList.Create;
  try
    ini.ReadSections(names);
    for s in names do
      if (s <> Head) or ini.ValueExists(s, 'kind') then
        if ReadOne(ini, s, usual, c) then Insert(c, Result, Length(Result));
  finally
    names.Free;
    ini.Free;
  end;
end;

function LoadConnections(const fileName: string): TDbSavedList;
begin
  Result := LoadList(fileName, 'postgresql');
end;

procedure SaveConnections(const fileName: string; const list: TDbSavedList);
var
  ini: TMemIniFile;
  names, lines: TStringList;
  old: array of TStringList;      { each section as it was, to keep what is not known here }
  others: array of TStringList;   { connections of a kind that is not known here }
  kind: TDbServerKind;
  s, temp: string;
  i, j, n: Integer;

  procedure PutBack(const section: string; values: TStringList);
  var
    k, p: Integer;
  begin
    for k := 0 to values.Count - 1 do
    begin
      p := Pos('=', values[k]);
      if p > 0 then ini.WriteString(section, Copy(values[k], 1, p - 1), Copy(values[k], p + 1, MaxInt));
    end;
  end;

begin
  ForceDirectories(ExtractFileDir(fileName));
  ini := TMemIniFile.Create(fileName);
  names := TStringList.Create;
  old := nil;
  others := nil;
  try
    ini.ReadSections(names);
    for s in names do
    begin
      if (s = Head) and not ini.ValueExists(s, 'kind') then continue;
      lines := TStringList.Create;
      ini.ReadSectionValues(s, lines);
      if KindOfText(ini.ReadString(s, 'kind', 'postgresql'), kind) then
      begin
        lines.Values['name'] := ini.ReadString(s, 'name', s);
        Insert(lines, old, Length(old));
      end
      else Insert(lines, others, Length(others));
    end;
    for s in names do ini.EraseSection(s);
    ini.WriteString(Head, 'format', '1');
    for i := 0 to High(list) do
    begin
      s := 'connection' + IntToStr(i + 1);
      for j := 0 to High(old) do
        if SameText(old[j].Values['name'], list[i].Name) then PutBack(s, old[j]);
      ini.WriteString(s, 'name', list[i].Name);
      ini.WriteString(s, 'kind', Kinds[list[i].Conn.Kind]);
      ini.WriteString(s, 'host', list[i].Conn.Host);
      ini.WriteInteger(s, 'port', list[i].Conn.Port);
      ini.WriteString(s, 'database', list[i].Conn.Database);
      ini.WriteString(s, 'user', list[i].Conn.User);
      ini.WriteString(s, 'sslmode', list[i].Conn.SslMode);
      ini.WriteString(s, 'keeppassword', Keeps[list[i].AskPassword]);
    end;
    n := Length(list);
    for i := 0 to High(others) do
    begin
      Inc(n);
      PutBack('connection' + IntToStr(n), others[i]);
    end;
    { written beside the file and moved over it: the other program never reads half a list }
    temp := fileName + '.' + IntToStr(GetProcessID) + '.new';
    lines := TStringList.Create;
    try
      ini.GetStrings(lines);
      lines.SaveToFile(temp);
    finally
      lines.Free;
    end;
    {$IFDEF WINDOWS}
    DeleteFile(fileName);
    {$ENDIF}
    if not RenameFile(temp, fileName) then
    begin
      DeleteFile(temp);
      raise EFCreateError.Create('Could not write ' + fileName);
    end;
  finally
    for i := 0 to High(old) do old[i].Free;
    for i := 0 to High(others) do others[i].Free;
    names.Free;
    ini.Free;
  end;
end;

procedure PutConnection(const fileName, oldName: string; const c: TDbSaved);
var
  list: TDbSavedList;
  i: Integer;
begin
  list := LoadConnections(fileName);
  i := -1;
  if oldName <> '' then i := ConnectionIndex(list, oldName);
  if i < 0 then i := ConnectionIndex(list, c.Name);
  if i < 0 then Insert(c, list, Length(list)) else list[i] := c;
  SaveConnections(fileName, list);
end;

procedure DropConnection(const fileName, name: string);
var
  list: TDbSavedList;
  i: Integer;
begin
  list := LoadConnections(fileName);
  i := ConnectionIndex(list, name);
  if i < 0 then exit;
  Delete(list, i, 1);
  SaveConnections(fileName, list);
end;

function SameTarget(const a, b: TDbSaved): Boolean;
begin
  Result := (a.Conn.Kind = b.Conn.Kind) and (a.Conn.Host = b.Conn.Host) and (a.Conn.Port = b.Conn.Port) and
    (a.Conn.Database = b.Conn.Database) and (a.Conn.User = b.Conn.User) and (a.Conn.SslMode = b.Conn.SslMode);
end;

{ mkcalc's old file: a section for each name, the file of SQLite under "path", "password" for "keeppassword" }
function LoadCalcList(const fileName: string): TDbSavedList;
var
  ini: TMemIniFile;
  i: Integer;
begin
  Result := LoadList(fileName, 'sqlite');
  if Result = nil then exit;
  ini := TMemIniFile.Create(fileName);
  try
    for i := 0 to High(Result) do
    begin
      if Result[i].Conn.Kind = skSqlite then Result[i].Conn.Database := ini.ReadString(Result[i].Name, 'path', '');
      Result[i].AskPassword := ini.ReadString(Result[i].Name, 'password', 'keyring') = 'ask';
    end;
  finally
    ini.Free;
  end;
end;

procedure ImportOldLists(const shared, calcFile, dataFile: string);
var
  list: TDbSavedList;
  c: TDbSaved;
  i, n: Integer;
  name: string;
begin
  if FileExists(shared) or not (FileExists(calcFile) or FileExists(dataFile)) then exit;
  list := LoadCalcList(calcFile);
  for c in LoadConnections(dataFile) do
  begin
    name := c.Name;
    n := 1;
    repeat
      i := ConnectionIndex(list, name);
      if (i < 0) or SameTarget(list[i], c) then break;
      Inc(n);
      name := c.Name + ' ' + IntToStr(n);
    until False;
    if i >= 0 then continue;              { the two had the same one }
    Insert(c, list, Length(list));
    list[High(list)].Name := name;
  end;
  SaveConnections(shared, list);
end;

function AccountOf(const conn: TDbConn): string;
begin
  if conn.Kind = skSqlite then exit('');
  Result := conn.User + '@' + conn.Host + ':' + IntToStr(conn.Port) + '/' + conn.Database;
  { a port left empty means another one for each kind of server }
  if conn.Kind = skMysql then Result := 'mysql:' + Result;
end;

{ mkdata's own accounts did not say which kind of server }
function DataAccount(const conn: TDbConn): string;
begin
  Result := conn.User + '@' + conn.Host + ':' + IntToStr(conn.Port) + '/' + conn.Database;
end;

function SavedPassword(const conn: TDbConn): string;
var
  why: string;
begin
  Result := '';
  if AccountOf(conn) = '' then exit;
  Result := KeyringLookup(AccountOf(conn));
  if Result <> '' then exit;
  Result := KeyringLookupAs(CalcSchema, AccountOf(conn));
  if Result = '' then Result := KeyringLookupAs(DataSchema, DataAccount(conn));
  if Result <> '' then KeyringStore(AccountOf(conn), 'MK: ' + AccountOf(conn), Result, why);
end;

function StorePassword(const conn: TDbConn; const labelText, password: string; out why: string): Boolean;
begin
  Result := KeyringStore(AccountOf(conn), labelText, password, why);
end;

{ the old copies too, or the password would come back }
procedure ForgetPassword(const conn: TDbConn);
begin
  if AccountOf(conn) = '' then exit;
  KeyringForget(AccountOf(conn));
  KeyringForgetAs(CalcSchema, AccountOf(conn));
  KeyringForgetAs(DataSchema, DataAccount(conn));
end;

end.

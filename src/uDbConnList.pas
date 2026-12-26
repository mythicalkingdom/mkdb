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

{ The list of connections in an ini file, and the account a password belongs to.  No password is ever in it. }
unit uDbConnList;
{$mode objfpc}{$H+}

interface

uses
  Classes, SysUtils, IniFiles, uDbSession;

type
  TDbSaved = record
    Name: string;
    Conn: TDbConn;
    AskPassword: Boolean;       { do not keep it in the keyring }
  end;
  TDbSavedList = array of TDbSaved;

function LoadConnections(const fileName: string): TDbSavedList;
procedure SaveConnections(const fileName: string; const list: TDbSavedList);
{ who the password belongs to; '' for a database that has none }
function AccountOf(const conn: TDbConn): string;

implementation

function LoadConnections(const fileName: string): TDbSavedList;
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
    begin
      c := Default(TDbSaved);
      c.Name := ini.ReadString(s, 'name', s);
      case LowerCase(ini.ReadString(s, 'kind', 'postgresql')) of
        'sqlite': c.Conn.Kind := skSqlite;
        'mariadb', 'mysql': c.Conn.Kind := skMysql;
      else
        c.Conn.Kind := skPostgres;
      end;
      c.Conn.Host := ini.ReadString(s, 'host', '');
      c.Conn.Port := ini.ReadInteger(s, 'port', 0);
      c.Conn.Database := ini.ReadString(s, 'database', '');
      c.Conn.User := ini.ReadString(s, 'user', '');
      c.Conn.SslMode := ini.ReadString(s, 'sslmode', '');
      c.AskPassword := ini.ReadString(s, 'keeppassword', 'yes') = 'no';
      Insert(c, Result, Length(Result));
    end;
  finally
    names.Free;
    ini.Free;
  end;
end;

procedure SaveConnections(const fileName: string; const list: TDbSavedList);
const
  Kinds: array[TDbServerKind] of string = ('postgresql', 'sqlite', 'mariadb');
  Keeps: array[Boolean] of string = ('yes', 'no');
var
  ini: TMemIniFile;
  names: TStringList;
  s: string;
  i: Integer;
begin
  ForceDirectories(ExtractFileDir(fileName));
  ini := TMemIniFile.Create(fileName);
  names := TStringList.Create;
  try
    ini.ReadSections(names);
    for s in names do ini.EraseSection(s);
    for i := 0 to High(list) do
    begin
      s := 'connection' + IntToStr(i + 1);
      ini.WriteString(s, 'name', list[i].Name);
      ini.WriteString(s, 'kind', Kinds[list[i].Conn.Kind]);
      ini.WriteString(s, 'host', list[i].Conn.Host);
      ini.WriteInteger(s, 'port', list[i].Conn.Port);
      ini.WriteString(s, 'database', list[i].Conn.Database);
      ini.WriteString(s, 'user', list[i].Conn.User);
      ini.WriteString(s, 'sslmode', list[i].Conn.SslMode);
      ini.WriteString(s, 'keeppassword', Keeps[list[i].AskPassword]);
    end;
    ini.UpdateFile;
  finally
    names.Free;
    ini.Free;
  end;
end;

function AccountOf(const conn: TDbConn): string;
begin
  if conn.Kind = skSqlite then exit('');
  Result := conn.User + '@' + conn.Host + ':' + IntToStr(conn.Port) + '/' + conn.Database;
end;

end.

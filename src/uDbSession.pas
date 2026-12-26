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

{ One connection to a database, kept open.  It is used by one thread at a time; only Cancel may be called from
  another.  A statement's parameters go apart from it, and its rows are handed over one by one.  Every failure is an
  EDbError. }
unit uDbSession;
{$mode objfpc}{$H+}

interface

uses
  SysUtils, uDbTypes, uSqlText;

type
  TDbServerKind = (skPostgres, skSqlite, skMysql);        { skMysql: MariaDB, and MySQL }

  { where to connect; the password goes apart and is never kept here }
  TDbConn = record
    Kind: TDbServerKind;
    Host: string;               { '' the local socket }
    Port: Integer;              { 0 the usual one }
    Database: string;           { for SQLite the file }
    User: string;
    SslMode: string;            { '' prefer }
    AppName: string;            { how the server's list of sessions shows the program; '' mkdb }
  end;

  TDbRowEvent = procedure(const row: TDbRow; var stop: Boolean) of object;

  TDbSession = class
  private
    FReadOnly: Boolean;
  protected
    FConnected: Boolean;
    procedure NeedConnection;
    procedure Simple(const sql: string);             { a statement without parameters or rows }
    property ReadOnlySession: Boolean read FReadOnly write FReadOnly;
  public
    procedure Connect(const conn: TDbConn; const password: string; reading: Boolean); virtual; abstract;
    procedure Disconnect; virtual; abstract;
    { one statement.  each = nil: no rows are expected.  The result is the number of rows matched, or handed over }
    function Run(const sql: string; const params: TDbValues; each: TDbRowEvent; out cols: TDbResultColumns): Int64; virtual; abstract;
    procedure Exec(const sql: string; const params: TDbValues = nil);
    procedure BeginRead; virtual; abstract;          { a read-only transaction }
    procedure BeginWrite; virtual;                   { refused on a read-only session, before anything is sent }
    procedure Commit; virtual;
    procedure Rollback; virtual;
    function LastInsertId: string; virtual;
    function ServerVersion: Integer; virtual; abstract;
    function Dialect: TSqlDialect; virtual; abstract;
    procedure Cancel; virtual; abstract;             { from any thread }
    property Connected: Boolean read FConnected;
    property ReadOnly: Boolean read FReadOnly;
  end;

implementation

procedure TDbSession.NeedConnection;
begin
  if not FConnected then raise EDbError.CreateDb(ecLost, 'There is no connection.');
end;

procedure TDbSession.Simple(const sql: string);
var
  cols: TDbResultColumns;
begin
  Run(sql, nil, nil, cols);
end;

procedure TDbSession.Exec(const sql: string; const params: TDbValues);
var
  cols: TDbResultColumns;
begin
  Run(sql, params, nil, cols);
end;

procedure TDbSession.BeginWrite;
begin
  if FReadOnly then raise EDbError.CreateDb(ecDenied, 'This connection only reads.');
end;

procedure TDbSession.Commit;
begin
  Simple('commit');
end;

procedure TDbSession.Rollback;
begin
  Simple('rollback');
end;

function TDbSession.LastInsertId: string;
begin
  Result := '';
end;

end.

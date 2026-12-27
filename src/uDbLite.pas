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

{ An SQLite file.  The library is loaded when first used, once for all threads.  A session that only reads opens
  the file read-only. }
unit uDbLite;
{$mode objfpc}{$H+}

interface

uses
  SysUtils, uDbTypes, uDbSession, uSqlText;

type
  TLiteSession = class(TDbSession)
  private
    FDb: Pointer;
    FCancelLock: TRTLCriticalSection;
    FCancelled: Boolean;
    FSelectOnly: Boolean;
    FBusyMs: Integer;
    procedure SetSelectOnly(yes: Boolean);
    function Failure: EDbError;
  public
    constructor Create;
    destructor Destroy; override;
    { conn.Database is the file, which must be there; the password is not used }
    procedure Connect(const conn: TDbConn; const password: string; reading: Boolean); override;
    procedure Disconnect; override;
    function Run(const sql: string; const params: TDbValues; each: TDbRowEvent; out cols: TDbResultColumns): Int64; override;
    procedure BeginRead; override;
    procedure BeginWrite; override;
    procedure Rollback; override;
    function LastInsertId: string; override;
    function ServerVersion: Integer; override;
    function Dialect: TSqlDialect; override;
    procedure Cancel; override;
    { for statements that somebody else wrote: everything but reading is refused, ATTACH and PRAGMA too.  Set it after
      Connect; off, the program's own statements may use pragmas }
    property SelectOnly: Boolean read FSelectOnly write SetSelectOnly;
  end;

{ the kind of a column by its declared type }
function KindOfDecl(const decl: string): TDbKind;

implementation

uses
  ctypes, sqlite3dyn;

var
  LoadLock: TRTLCriticalSection;
  Loaded: Boolean = False;
  Point: TFormatSettings;

procedure LoadLib;
begin
  EnterCriticalSection(LoadLock);
  try
    if Loaded then exit;
    try
      {$IFDEF UNIX}
      InitializeSqlite('libsqlite3.so.0');
      {$ELSE}
      InitializeSqlite;
      {$ENDIF}
    except
      on E: Exception do raise EDbError.CreateDb(ecOther, 'The SQLite library is not installed. ' + E.Message);
    end;
    Loaded := True;
  finally
    LeaveCriticalSection(LoadLock);
  end;
end;

{ waiting for another program's lock, five seconds at most, and no longer once cancelled }
function Busy(user: pointer; times: cint): cint; cdecl;
var
  s: TLiteSession;
begin
  s := TLiteSession(user);
  if times = 0 then s.FBusyMs := 0;
  s.Poll;
  if s.FCancelled or (s.FBusyMs >= 5000) then exit(0);
  Sleep(20);
  Inc(s.FBusyMs, 20);
  Result := 1;
end;

function Progress(user: pointer): cint; cdecl;
var
  s: TLiteSession;
begin
  s := TLiteSession(user);
  s.Poll;
  Result := Ord(s.FCancelled);
end;

function Allow(user: pointer; code: cint; s1, s2, s3, s4: PAnsiChar): cint; cdecl;
begin
  case code of
    SQLITE_SELECT, SQLITE_READ, SQLITE_FUNCTION, SQLITE_RECURSIVE: Result := SQLITE_OK;
  else
    Result := SQLITE_DENY;
  end;
end;

{$IFDEF WINDOWS}
{ 64 bit Windows has no wider number than a Double, and there Free Pascal writes no more than 15 digits and
  may read the last one wrongly: the C library does both exactly }
function c_snprintf(buffer: PAnsiChar; size: PtrUInt; format: PAnsiChar): cint; cdecl; varargs; external 'msvcrt.dll' name '_snprintf';
function c_strtod(text: PAnsiChar; rest: PPAnsiChar): Double; cdecl; external 'msvcrt.dll' name 'strtod';
{$ENDIF}

function RealValue(const s: string; out d: Double): Boolean;
begin
  Result := TryStrToFloat(s, d, Point);
  {$IFDEF WINDOWS}
  if Result then d := c_strtod(PAnsiChar(AnsiString(Trim(s))), nil);
  {$ENDIF}
end;

{ 15 digits where they say the same number, else up to 17 }
function RealText(d: Double): string;
var
  digits: Integer;
  back: Double;                     { compared as a Double: StrToFloat alone is compared more finely }
  {$IFDEF WINDOWS}
  buffer: array[0..63] of AnsiChar;
  {$ENDIF}
begin
  for digits := 15 to 17 do
  begin
    Result := FloatToStrF(d, ffGeneral, digits, 0, Point);
    {$IFDEF WINDOWS}
    if (digits > 15) and (c_snprintf(@buffer[0], SizeOf(buffer), '%.*g', cint(digits), d) > 0) then Result := StrPas(@buffer[0]);
    {$ENDIF}
    if RealValue(Result, back) and (back = d) then exit;
  end;
end;

function KindOfDecl(const decl: string): TDbKind;
var
  d: string;

  function Has(const s: string): Boolean;
  begin
    Result := Pos(s, d) > 0;
  end;

begin
  d := UpperCase(decl);
  { the order of SQLite's own rules for what a column takes, after the names it has no class for }
  if Has('BOOL') then Result := dkBool
  else if Has('TIMESTAMP') or Has('DATETIME') then Result := dkTimestamp
  else if Has('DATE') then Result := dkDate
  else if Has('TIME') then Result := dkTime
  else if Has('INT') then Result := dkInteger
  else if Has('CHAR') or Has('CLOB') or Has('TEXT') then Result := dkText
  else if Has('BLOB') then Result := dkBinary
  else if Has('REAL') or Has('FLOA') or Has('DOUB') then Result := dkFloat
  else if Has('DEC') or Has('NUMERIC') then Result := dkDecimal
  else Result := dkOther;
end;

constructor TLiteSession.Create;
begin
  inherited Create;
  InitCriticalSection(FCancelLock);
end;

destructor TLiteSession.Destroy;
begin
  Disconnect;
  DoneCriticalSection(FCancelLock);
  inherited Destroy;
end;

procedure TLiteSession.Connect(const conn: TDbConn; const password: string; reading: Boolean);
var
  db: psqlite3;
  flags: cint;
  name: AnsiString;
  cols: TDbResultColumns;
begin
  Disconnect;
  LoadLib;
  if not FileExists(conn.Database) then raise EDbError.CreateDb(ecOther, 'There is no database file ' + conn.Database + '.');
  if reading then flags := SQLITE_OPEN_READONLY else flags := SQLITE_OPEN_READWRITE;
  name := conn.Database;
  db := nil;
  if sqlite3_open_v2(PAnsiChar(name), @db, flags, nil) <> SQLITE_OK then
  begin
    if db <> nil then sqlite3_close(db);
    raise EDbError.CreateDb(ecOther, 'Could not open ' + conn.Database + '.');
  end;
  FDb := db;
  FConnected := True;
  ReadOnlySession := reading;
  sqlite3_busy_handler(db, @Busy, Pointer(Self));
  sqlite3_progress_handler(db, 1000, @Progress, Pointer(Self));
  try
    { opening reads nothing: a file that is no database must be told now }
    Run('select count(*) from sqlite_master', nil, nil, cols);
    if not reading then Run('pragma foreign_keys = on', nil, nil, cols);
  except
    Disconnect;
    raise;
  end;
end;

procedure TLiteSession.Disconnect;
begin
  EnterCriticalSection(FCancelLock);
  if FDb <> nil then sqlite3_close(FDb);
  FDb := nil;
  FSelectOnly := False;
  LeaveCriticalSection(FCancelLock);
  FConnected := False;
end;

procedure TLiteSession.SetSelectOnly(yes: Boolean);
begin
  NeedConnection;
  if yes then sqlite3_set_authorizer(FDb, @Allow, nil) else sqlite3_set_authorizer(FDb, nil, nil);
  FSelectOnly := yes;
end;

function TLiteSession.Failure: EDbError;
var
  code, i: Integer;
  msg, what: string;
  cls: TDbErrorClass;
begin
  code := sqlite3_extended_errcode(FDb);
  msg := StrPas(sqlite3_errmsg(FDb));
  case code of
    1555, 2067, 2579: cls := ecUnique;         { primary key, unique, rowid }
    787: cls := ecForeignKey;
    1299: cls := ecNotNull;
    275, 1811: cls := ecCheck;                 { check, raised by a trigger }
    3091: cls := ecBadValue;                   { a STRICT table's type }
  else
    case code and $FF of
      3, 8, 23: cls := ecDenied;               { permission, read-only, not authorized }
      5, 6: cls := ecLocked;
      9: cls := ecCancelled;
      18: cls := ecTooLong;
      20: cls := ecBadValue;
    else
      cls := ecOther;
    end;
  end;
  if FCancelled and (cls = ecLocked) then cls := ecCancelled;
  Result := EDbError.CreateDb(cls, msg, IntToStr(code));
  i := Pos('constraint failed: ', msg);
  if i > 0 then
  begin
    what := Copy(msg, i + Length('constraint failed: '), MaxInt);
    if code = 275 then Result.Constraint := what
    else if cls in [ecUnique, ecNotNull] then Result.Column := Copy(what, Pos('.', what) + 1, MaxInt);
  end;
end;

function TLiteSession.Run(const sql: string; const params: TDbValues; each: TDbRowEvent; out cols: TDbResultColumns): Int64;
var
  st: psqlite3_stmt;
  tail: PAnsiChar;
  text: AnsiString;
  p: PAnsiChar;
  row: TDbRow;
  i, n, rc, before: Integer;
  whole: Int64;
  d: Double;
  stop: Boolean;

  function Column(c: Integer): TDbValue;
  var
    s: RawByteString;
    bytes: Integer;
    data: PAnsiChar;
  begin
    Result := Default(TDbValue);
    Result.Kind := cols[c].Kind;
    case sqlite3_column_type(st, c) of
      SQLITE_NULL: exit;
      SQLITE_INTEGER:
        begin
          s := IntToStr(sqlite3_column_int64(st, c));
          if (cols[c].Kind <> dkBool) or ((s <> '0') and (s <> '1')) then Result.Kind := dkInteger;
        end;
      SQLITE_FLOAT:
        begin
          s := RealText(sqlite3_column_double(st, c));
          Result.Kind := dkFloat;
        end;
      SQLITE_BLOB:
        begin
          data := PAnsiChar(sqlite3_column_blob(st, c));
          bytes := sqlite3_column_bytes(st, c);
          SetString(s, data, bytes);
          Result.Kind := dkBinary;
        end;
    else
      begin
        data := PAnsiChar(sqlite3_column_text(st, c));
        bytes := sqlite3_column_bytes(st, c);
        SetString(s, data, bytes);
        SetCodePage(s, CP_UTF8, False);
        if not (cols[c].Kind in [dkDate, dkTime, dkTimestamp, dkJson]) then Result.Kind := dkText;
      end;
    end;
    Result.State := dsFull;
    Result.Text := s;
    if (sqlite3_column_type(st, c) = SQLITE3_TEXT) and not IsUtf8(s) then Result.State := dsBad;
  end;

begin
  Result := 0;
  cols := nil;
  NeedConnection;
  FCancelled := False;
  NewStatement;
  text := sql;
  st := nil;
  tail := nil;
  if sqlite3_prepare_v2(FDb, PAnsiChar(text), -1, @st, @tail) <> SQLITE_OK then raise Failure;
  try
    if st = nil then raise EDbError.CreateDb(ecOther, 'There is no SQL.');
    if (tail <> nil) and (Trim(StrPas(tail)) <> '') then raise EDbError.CreateDb(ecOther, 'Only one statement can be run.');
    if sqlite3_bind_parameter_count(st) <> Length(params) then
      raise EDbError.CreateDb(ecOther, 'The statement and its values do not match.');
    for i := 0 to High(params) do
    begin
      n := i + 1;
      rc := SQLITE_OK;
      if params[i].State = dsNull then rc := sqlite3_bind_null(st, n)
      else if params[i].State <> dsFull then raise EDbError.CreateDb(ecBadValue, 'Only a whole, readable value can be written.')
      else
        { the texts live in params until the statement is gone, so SQLite need not copy them (nil) }
        case params[i].Kind of
          dkBinary: rc := sqlite3_bind_blob(st, n, PAnsiChar(params[i].Text), Length(params[i].Text), nil);
          dkInteger, dkBool:
            if TryStrToInt64(params[i].Text, whole) then rc := sqlite3_bind_int64(st, n, whole)
            else rc := sqlite3_bind_text(st, n, PAnsiChar(params[i].Text), Length(params[i].Text), nil);
          dkFloat:
            if RealValue(params[i].Text, d) then rc := sqlite3_bind_double(st, n, d)
            else rc := sqlite3_bind_text(st, n, PAnsiChar(params[i].Text), Length(params[i].Text), nil);
        else
          rc := sqlite3_bind_text(st, n, PAnsiChar(params[i].Text), Length(params[i].Text), nil);
        end;
      if rc <> SQLITE_OK then raise Failure;
    end;
    SetLength(cols, sqlite3_column_count(st));
    for i := 0 to High(cols) do
    begin
      cols[i].Name := StrPas(sqlite3_column_name(st, i));
      p := sqlite3_column_decltype(st, i);
      if p = nil then cols[i].DeclType := '' else cols[i].DeclType := StrPas(p);
      cols[i].Kind := KindOfDecl(cols[i].DeclType);
    end;
    before := sqlite3_total_changes(FDb);
    stop := False;
    repeat
      rc := sqlite3_step(st);
      if rc <> SQLITE_ROW then break;
      Inc(Result);
      if Assigned(each) then
      begin
        SetLength(row, Length(cols));
        for i := 0 to High(cols) do row[i] := Column(i);
        each(row, stop);
      end;
    until stop;
    if not stop and (rc <> SQLITE_DONE) then raise Failure;
    if (Length(cols) = 0) and (sqlite3_total_changes(FDb) <> before) then Result := sqlite3_changes(FDb);
  finally
    if st <> nil then sqlite3_finalize(st);
  end;
end;

procedure TLiteSession.BeginRead;
begin
  Simple('begin');
end;

{ the lock is taken at once, so that a save does not fail half way }
procedure TLiteSession.BeginWrite;
begin
  inherited BeginWrite;
  Simple('begin immediate');
end;

{ some errors have already rolled back }
procedure TLiteSession.Rollback;
begin
  NeedConnection;
  if sqlite3_get_autocommit(FDb) = 0 then inherited Rollback;
end;

function TLiteSession.LastInsertId: string;
begin
  NeedConnection;
  Result := IntToStr(sqlite3_last_insert_rowid(FDb));
end;

function TLiteSession.ServerVersion: Integer;
begin
  NeedConnection;
  Result := sqlite3_libversion_number();
end;

function TLiteSession.Dialect: TSqlDialect;
begin
  Result := sdSqlite;
end;

procedure TLiteSession.Cancel;
begin
  EnterCriticalSection(FCancelLock);
  try
    FCancelled := True;
    if FDb <> nil then sqlite3_interrupt(FDb);
  finally
    LeaveCriticalSection(FCancelLock);
  end;
end;

initialization
  InitCriticalSection(LoadLock);
  Point := DefaultFormatSettings;
  Point.DecimalSeparator := '.';
finalization
  DoneCriticalSection(LoadLock);
end.

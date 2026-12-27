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

{ PostgreSQL through libpq, which is loaded when first used, once for all threads. }
unit uDbPg;
{$mode objfpc}{$H+}

interface

uses
  SysUtils, uDbTypes, uDbSession, uSqlText;

type
  TPgSession = class(TDbSession)
  private
    FConn, FCancel: Pointer;
    FCancelLock: TRTLCriticalSection;
    FEnums: string;                           { ',oid,oid,' of the enum types }
    procedure TakeEnums(const row: TDbRow; var stop: Boolean);
    function KindOf(oid: LongWord): TDbKind;
    function Failure(res: Pointer): EDbError;
    function Value(res: Pointer; col: Integer; kind: TDbKind): TDbValue;
    procedure Drain;
    function InTransaction: Boolean;
  public
    constructor Create;
    destructor Destroy; override;
    procedure Connect(const conn: TDbConn; const password: string; reading: Boolean); override;
    procedure Disconnect; override;
    function Run(const sql: string; const params: TDbValues; each: TDbRowEvent; out cols: TDbResultColumns): Int64; override;
    procedure BeginRead; override;
    procedure BeginWrite; override;
    procedure Commit; override;
    function ServerVersion: Integer; override;
    function Dialect: TSqlDialect; override;
    procedure Cancel; override;
  end;

{ the kind of one of PostgreSQL's own types; dkOther for every other }
function PgKind(oid: LongWord): TDbKind;

implementation

uses
  dynlibs;

type
  PConn = Pointer;
  PRes = Pointer;
  PPAnsi = ^PAnsiChar;

var
  Lib: TLibHandle = NilHandle;
  LoadLock: TRTLCriticalSection;
  {$IFDEF WINDOWS}
  { on Windows, two connections made at the same moment before any other has been made end the program from
    inside the library: until one has been through, they go one at a time }
  FirstLock: TRTLCriticalSection;
  FirstDone: Boolean = False;
  {$ENDIF}
  PQconnectdbParams: function(keywords, values: PPAnsi; expand: Integer): PConn; cdecl;
  PQstatus: function(c: PConn): Integer; cdecl;
  PQtransactionStatus: function(c: PConn): Integer; cdecl;
  PQerrorMessage: function(c: PConn): PAnsiChar; cdecl;
  PQfinish: procedure(c: PConn); cdecl;
  PQconnectionNeedsPassword: function(c: PConn): Integer; cdecl;
  PQsetNoticeProcessor: function(c: PConn; proc, arg: Pointer): Pointer; cdecl;
  PQsendQueryParams: function(c: PConn; command: PAnsiChar; n: Integer; types: Pointer; values: PPAnsi;
    lengths, formats: Pointer; resultFormat: Integer): Integer; cdecl;
  PQsetSingleRowMode: function(c: PConn): Integer; cdecl;
  PQgetResult: function(c: PConn): PRes; cdecl;
  PQisBusy: function(c: PConn): Integer; cdecl;
  PQconsumeInput: function(c: PConn): Integer; cdecl;
  PQresultStatus: function(r: PRes): Integer; cdecl;
  PQresultErrorMessage: function(r: PRes): PAnsiChar; cdecl;
  PQresultErrorField: function(r: PRes; field: Integer): PAnsiChar; cdecl;
  PQcmdTuples: function(r: PRes): PAnsiChar; cdecl;
  PQnfields: function(r: PRes): Integer; cdecl;
  PQfname: function(r: PRes; col: Integer): PAnsiChar; cdecl;
  PQftype: function(r: PRes; col: Integer): LongWord; cdecl;
  PQgetisnull: function(r: PRes; row, col: Integer): Integer; cdecl;
  PQgetlength: function(r: PRes; row, col: Integer): Integer; cdecl;
  PQgetvalue: function(r: PRes; row, col: Integer): PAnsiChar; cdecl;
  PQclear: procedure(r: PRes); cdecl;
  PQserverVersion: function(c: PConn): Integer; cdecl;
  PQgetCancel: function(c: PConn): Pointer; cdecl;
  PQcancel: function(cancel: Pointer; errbuf: PAnsiChar; size: Integer): Integer; cdecl;
  PQfreeCancel: procedure(cancel: Pointer); cdecl;

const
  ConnectionOk = 0;
  CommandOk = 1;
  TuplesOk = 2;
  CopyOut = 3;
  CopyIn = 4;
  CopyBoth = 8;
  SingleTuple = 9;
  TransIdle = 0;
  { fields of an error }
  FieldState = Ord('C');
  FieldPrimary = Ord('M');
  FieldColumn = Ord('c');
  FieldConstraint = Ord('n');

{ the handle is set only when every function has been found: another thread never sees half a library }
procedure LoadLib;
var
  h: TLibHandle;
  missing: Boolean;

  function P(const name: string): Pointer;
  begin
    Result := GetProcedureAddress(h, name);
    if Result = nil then missing := True;
  end;

begin
  EnterCriticalSection(LoadLock);
  try
    if Lib <> NilHandle then exit;
    {$IFDEF WINDOWS}
    h := LoadLibrary('libpq.dll');
    {$ELSE}{$IFDEF DARWIN}
    h := LoadLibrary('libpq.5.dylib');
    {$ELSE}
    h := LoadLibrary('libpq.so.5');
    {$ENDIF}{$ENDIF}
    missing := h = NilHandle;
    if not missing then
    begin
      Pointer(PQconnectdbParams) := P('PQconnectdbParams');
      Pointer(PQstatus) := P('PQstatus');
      Pointer(PQtransactionStatus) := P('PQtransactionStatus');
      Pointer(PQerrorMessage) := P('PQerrorMessage');
      Pointer(PQfinish) := P('PQfinish');
      Pointer(PQconnectionNeedsPassword) := P('PQconnectionNeedsPassword');
      Pointer(PQsetNoticeProcessor) := P('PQsetNoticeProcessor');
      Pointer(PQsendQueryParams) := P('PQsendQueryParams');
      Pointer(PQsetSingleRowMode) := P('PQsetSingleRowMode');
      Pointer(PQgetResult) := P('PQgetResult');
      Pointer(PQisBusy) := P('PQisBusy');
      Pointer(PQconsumeInput) := P('PQconsumeInput');
      Pointer(PQresultStatus) := P('PQresultStatus');
      Pointer(PQresultErrorMessage) := P('PQresultErrorMessage');
      Pointer(PQresultErrorField) := P('PQresultErrorField');
      Pointer(PQcmdTuples) := P('PQcmdTuples');
      Pointer(PQnfields) := P('PQnfields');
      Pointer(PQfname) := P('PQfname');
      Pointer(PQftype) := P('PQftype');
      Pointer(PQgetisnull) := P('PQgetisnull');
      Pointer(PQgetlength) := P('PQgetlength');
      Pointer(PQgetvalue) := P('PQgetvalue');
      Pointer(PQclear) := P('PQclear');
      Pointer(PQserverVersion) := P('PQserverVersion');
      Pointer(PQgetCancel) := P('PQgetCancel');
      Pointer(PQcancel) := P('PQcancel');
      Pointer(PQfreeCancel) := P('PQfreeCancel');
    end;
    if missing then
    begin
      if h <> NilHandle then UnloadLibrary(h);
      raise EDbError.CreateDb(ecOther, 'The PostgreSQL client library (libpq) is not installed.');
    end;
    Lib := h;
  finally
    LeaveCriticalSection(LoadLock);
  end;
end;

procedure Quiet(arg: Pointer; msg: PAnsiChar); cdecl;
begin
end;

function Str(p: PAnsiChar): string;
begin
  if p = nil then Result := '' else Result := Trim(StrPas(p));
end;

{ 57014 query cancelled; class 08 and the server shutting down: the connection is gone }
function ClassOf(const state: string): TDbErrorClass;
begin
  case state of
    '23505': Result := ecUnique;
    '23503': Result := ecForeignKey;
    '23502': Result := ecNotNull;
    '23514', '23P01': Result := ecCheck;
    '22001': Result := ecTooLong;
    '42501', '25006', '28000', '28P01': Result := ecDenied;
    '55P03': Result := ecLocked;
    '40P01': Result := ecDeadlock;
    '57014': Result := ecCancelled;
    '57P01', '57P02', '57P03', '25P03': Result := ecLost;
  else
    if Copy(state, 1, 2) = '22' then Result := ecBadValue
    else if Copy(state, 1, 2) = '08' then Result := ecLost
    else Result := ecOther;
  end;
end;

function PgKind(oid: LongWord): TDbKind;
begin
  case oid of
    20, 21, 23, 26: Result := dkInteger;
    1700: Result := dkDecimal;
    700, 701: Result := dkFloat;
    16: Result := dkBool;
    1082: Result := dkDate;
    1083, 1266: Result := dkTime;
    1114: Result := dkTimestamp;
    1184: Result := dkTimestampTz;
    1186: Result := dkInterval;
    2950: Result := dkUuid;
    114, 3802: Result := dkJson;
    1560, 1562: Result := dkBits;
    17: Result := dkBinary;
    18, 19, 25, 1042, 1043: Result := dkText;
  else
    Result := dkOther;
  end;
end;

constructor TPgSession.Create;
begin
  inherited Create;
  InitCriticalSection(FCancelLock);
end;

destructor TPgSession.Destroy;
begin
  Disconnect;
  DoneCriticalSection(FCancelLock);
  inherited Destroy;
end;

procedure TPgSession.Connect(const conn: TDbConn; const password: string; reading: Boolean);
var
  keys, vals: array[0..16] of PAnsiChar;
  names, texts: array[0..16] of AnsiString;
  k: Integer;
  err: EDbError;
  cols: TDbResultColumns;
  setup: string;

  procedure Setting(const key, v: AnsiString);
  begin
    if v = '' then exit;
    names[k] := key;
    texts[k] := v;
    keys[k] := PAnsiChar(names[k]);
    vals[k] := PAnsiChar(texts[k]);
    Inc(k);
  end;

  procedure Put(const name, value: string);
  begin
    if setup <> '' then setup := setup + ', ';
    setup := setup + Format('pg_catalog.set_config(%s, %s, false)', [QuotedStr(name), QuotedStr(value)]);
  end;

begin
  Disconnect;
  LoadLib;
  FillChar(keys, SizeOf(keys), 0);
  FillChar(vals, SizeOf(vals), 0);
  k := 0;
  Setting('host', conn.Host);
  if conn.Port > 0 then Setting('port', IntToStr(conn.Port));
  Setting('dbname', conn.Database);
  Setting('user', conn.User);
  Setting('password', password);
  Setting('sslmode', conn.SslMode);
  Setting('connect_timeout', '10');
  { a dead line is noticed in about half a minute instead of a quarter of an hour }
  Setting('keepalives', '1');
  Setting('keepalives_idle', '30');
  Setting('keepalives_interval', '10');
  Setting('keepalives_count', '3');
  Setting('tcp_user_timeout', '30000');
  Setting('client_encoding', 'UTF8');
  if conn.AppName <> '' then Setting('application_name', conn.AppName) else Setting('application_name', 'mkdb');
  {$IFDEF WINDOWS}
  if not FirstDone then
  begin
    EnterCriticalSection(FirstLock);
    try
      FConn := PQconnectdbParams(@keys[0], @vals[0], 0);
      FirstDone := PQstatus(FConn) = ConnectionOk;
    finally
      LeaveCriticalSection(FirstLock);
    end;
  end
  else
  {$ENDIF}
  FConn := PQconnectdbParams(@keys[0], @vals[0], 0);       { 0: the database name is never read as more settings }
  if PQstatus(FConn) <> ConnectionOk then
  begin
    err := EDbError.CreateDb(ecOther, Str(PQerrorMessage(FConn)));
    err.NeedPassword := (PQconnectionNeedsPassword(FConn) <> 0) and (password = '');
    { libpq gives no SQLSTATE for a refused connection; the text is in the server's language }
    if err.NeedPassword or (Pos('password authentication failed', err.Message) > 0) then err.ErrClass := ecDenied;
    PQfinish(FConn);
    FConn := nil;
    raise err;
  end;
  PQsetNoticeProcessor(FConn, @Quiet, nil);
  EnterCriticalSection(FCancelLock);
  FCancel := PQgetCancel(FConn);
  LeaveCriticalSection(FCancelLock);
  FConnected := True;
  ReadOnlySession := reading;
  FEnums := ',';
  { all the settings and the list of enum types in one statement, sent after connecting so that a pooler passes them on }
  setup := '';
  Put('datestyle', 'ISO');                 { the server's day-month order stays, for dates that are typed }
  Put('intervalstyle', 'postgres');
  Put('extra_float_digits', '3');
  Put('bytea_output', 'hex');
  if reading then Put('default_transaction_read_only', 'on')
  else
  begin
    Put('idle_in_transaction_session_timeout', '30s');
    Put('lock_timeout', '5s');
  end;
  setup := 'select (select pg_catalog.string_agg(oid::text, '','') from pg_catalog.pg_type where typtype = ''e''), ' + setup;
  try
    Run(setup, nil, @TakeEnums, cols);
  except
    Disconnect;
    raise;
  end;
end;

procedure TPgSession.TakeEnums(const row: TDbRow; var stop: Boolean);
begin
  if row[0].State = dsFull then FEnums := ',' + row[0].Text + ',';
end;

procedure TPgSession.Disconnect;
begin
  EnterCriticalSection(FCancelLock);
  if FCancel <> nil then PQfreeCancel(FCancel);
  FCancel := nil;
  LeaveCriticalSection(FCancelLock);
  if FConn <> nil then PQfinish(FConn);
  FConn := nil;
  FConnected := False;
end;

function TPgSession.KindOf(oid: LongWord): TDbKind;
begin
  Result := PgKind(oid);
  if (Result = dkOther) and (Pos(',' + IntToStr(oid) + ',', FEnums) > 0) then Result := dkEnum;
end;

{ the one value of the column in a row on its own }
function TPgSession.Value(res: Pointer; col: Integer; kind: TDbKind): TDbValue;
var
  s: RawByteString;
  bytes: RawByteString;
  i, n: Integer;
begin
  Result := Default(TDbValue);
  Result.Kind := kind;
  if PQgetisnull(res, 0, col) <> 0 then exit;
  SetString(s, PQgetvalue(res, 0, col), PQgetlength(res, 0, col));
  Result.State := dsFull;
  if (kind = dkBinary) and (Copy(s, 1, 2) = '\x') then
  begin
    n := (Length(s) - 2) div 2;
    SetLength(bytes, n);
    for i := 1 to n do bytes[i] := AnsiChar(StrToInt('$' + Copy(s, i * 2 + 1, 2)));
    Result.Text := bytes;
  end
  else
  begin
    SetCodePage(s, CP_UTF8, False);
    Result.Text := s;
    if not IsUtf8(s) then Result.State := dsBad;      { a SQL_ASCII database holds any bytes }
  end;
end;

function TPgSession.Failure(res: Pointer): EDbError;
var
  state, msg: string;
begin
  state := '';
  msg := '';
  if res <> nil then
  begin
    state := Str(PQresultErrorField(res, FieldState));
    msg := Str(PQresultErrorField(res, FieldPrimary));
    if msg = '' then msg := Str(PQresultErrorMessage(res));
  end;
  if msg = '' then msg := Str(PQerrorMessage(FConn));
  Result := EDbError.CreateDb(ClassOf(state), msg, state);
  if res <> nil then
  begin
    Result.Constraint := Str(PQresultErrorField(res, FieldConstraint));
    Result.Column := Str(PQresultErrorField(res, FieldColumn));
    Result.Full := Str(PQresultErrorMessage(res));
  end;
  { a server ending the session says so before the line closes }
  if PQstatus(FConn) <> ConnectionOk then Result.ErrClass := ecLost;
  if Result.ErrClass = ecLost then FConnected := False;
end;

{ what is left of an answer must be taken before the next statement can be sent }
procedure TPgSession.Drain;
var
  r: PRes;
begin
  repeat
    r := PQgetResult(FConn);
    if r = nil then break;
    PQclear(r);
  until False;
end;

function TPgSession.InTransaction: Boolean;
begin
  Result := PQtransactionStatus(FConn) <> TransIdle;
end;

function TPgSession.Run(const sql: string; const params: TDbValues; each: TDbRowEvent; out cols: TDbResultColumns): Int64;
var
  texts: array of AnsiString;
  pointers: array of PAnsiChar;
  text: AnsiString;
  row: TDbRow;
  r: PRes;
  err: EDbError;
  i, j, status: Integer;
  stop, inside, done: Boolean;
  affected: Int64;

  procedure Columns(res: PRes);
  var
    c: Integer;
  begin
    if Length(cols) > 0 then exit;
    SetLength(cols, PQnfields(res));
    for c := 0 to High(cols) do
    begin
      cols[c].Name := StrPas(PQfname(res, c));
      cols[c].Kind := KindOf(PQftype(res, c));
      cols[c].DeclType := '';
    end;
  end;

begin
  Result := 0;
  cols := nil;
  NeedConnection;
  SetLength(texts, Length(params));
  SetLength(pointers, Length(params) + 1);
  for i := 0 to High(params) do
  begin
    pointers[i] := nil;
    if params[i].State = dsNull then continue;
    if params[i].State <> dsFull then raise EDbError.CreateDb(ecBadValue, 'Only a whole, readable value can be written.');
    if params[i].Kind = dkBinary then
    begin
      SetLength(texts[i], Length(params[i].Text) * 2);
      for j := 1 to Length(params[i].Text) do Move(PAnsiChar(AnsiString(LowerCase(IntToHex(Ord(params[i].Text[j]), 2))))^, texts[i][j * 2 - 1], 2);
      texts[i] := '\x' + texts[i];
    end
    else
    begin
      if Pos(#0, params[i].Text) > 0 then raise EDbError.CreateDb(ecBadValue, 'PostgreSQL text cannot hold a zero byte.');
      texts[i] := params[i].Text;
    end;
    pointers[i] := PAnsiChar(texts[i]);
  end;
  text := sql;
  inside := InTransaction;
  if PQsendQueryParams(FConn, PAnsiChar(text), Length(params), nil, @pointers[0], nil, nil, 0) = 0 then
  begin
    err := Failure(nil);
    Drain;
    raise err;
  end;
  PQsetSingleRowMode(FConn);
  err := nil;
  stop := False;
  done := False;
  affected := 0;
  NewStatement;
  try
    repeat
      if Assigned(OnWait) then
        while PQisBusy(FConn) <> 0 do
        begin
          Poll;
          Sleep(10);
          if PQconsumeInput(FConn) = 0 then break;
        end;
      r := PQgetResult(FConn);
      if r = nil then break;
      try
        status := PQresultStatus(r);
        case status of
          SingleTuple:
            if not stop then
            begin
              Columns(r);
              Inc(Result);
              if Assigned(each) then
              begin
                SetLength(row, Length(cols));
                for i := 0 to High(cols) do row[i] := Value(r, i, cols[i].Kind);
                each(row, stop);
                { outside a transaction the server can be told to send no more; inside one that would spoil it }
                if stop and not inside then Cancel;
              end;
            end;
          TuplesOk:
            begin
              Columns(r);                               { the end of the rows, or a result with none }
              affected := StrToInt64Def(Str(PQcmdTuples(r)), 0);
            end;
          CommandOk: affected := StrToInt64Def(Str(PQcmdTuples(r)), 0);
          CopyOut, CopyIn, CopyBoth:
            begin
              Disconnect;                               { there is no way back from a half-done COPY here }
              raise EDbError.CreateDb(ecOther, 'COPY is not supported.');
            end;
        else
          if not stop and (err = nil) then err := Failure(r);
        end;
      finally
        PQclear(r);
      end;
    until False;
    done := True;
  finally
    { an exception out of "each": the session stays usable }
    if not done and (FConn <> nil) then
    begin
      if not inside then Cancel;
      Drain;
    end;
  end;
  if err <> nil then raise err;
  if Length(cols) = 0 then Result := affected;
end;

procedure TPgSession.BeginRead;
begin
  Simple('begin transaction read only');
end;

procedure TPgSession.BeginWrite;
begin
  inherited BeginWrite;
  Simple('begin');
end;

{ PostgreSQL answers COMMIT of a failed transaction with success, and rolls back }
procedure TPgSession.Commit;
begin
  NeedConnection;
  if PQtransactionStatus(FConn) = 3 then
  begin
    Rollback;
    raise EDbError.CreateDb(ecOther, 'Nothing was saved: a statement in this transaction had failed.');
  end;
  inherited Commit;
end;

function TPgSession.ServerVersion: Integer;
begin
  NeedConnection;
  Result := PQserverVersion(FConn);
end;

function TPgSession.Dialect: TSqlDialect;
begin
  Result := sdPostgres;
end;

procedure TPgSession.Cancel;
var
  errbuf: array[0..255] of AnsiChar;
begin
  EnterCriticalSection(FCancelLock);
  try
    if FCancel <> nil then PQcancel(FCancel, @errbuf[0], SizeOf(errbuf));
  finally
    LeaveCriticalSection(FCancelLock);
  end;
end;

initialization
  InitCriticalSection(LoadLock);
  {$IFDEF WINDOWS}
  InitCriticalSection(FirstLock);
  {$ENDIF}
finalization
  {$IFDEF WINDOWS}
  DoneCriticalSection(FirstLock);
  {$ENDIF}
  DoneCriticalSection(LoadLock);
end.

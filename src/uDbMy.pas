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

{ MariaDB (and MySQL) through libmariadb, which is loaded when first used, once for all threads.

  Parameters are marked ?1, ?2 ... in the SQL.  The library's way of sending them apart needs its internal records,
  which differ between the libraries, so each value is written into the SQL in a form that cannot be anything but a
  value: a text as hexadecimal digits, a number as its own checked digits.

  Cancel is KILL QUERY over a connection of its own. }
unit uDbMy;
{$mode objfpc}{$H+}

interface

uses
  SysUtils, uDbTypes, uDbSession, uSqlText;

type
  TMySession = class(TDbSession)
  private
    FConn: Pointer;
    FServer: TDbConn;
    FPassword: string;
    FThread: PtrUInt;
    FCancelLock: TRTLCriticalSection;
    FRunning, FStopped: Boolean;
    function Open(const conn: TDbConn; const password: string): Pointer;
    function Failure(h: Pointer): EDbError;
    procedure Running(yes: Boolean);
  public
    constructor Create;
    destructor Destroy; override;
    procedure Connect(const conn: TDbConn; const password: string; reading: Boolean); override;
    procedure Disconnect; override;
    function Run(const sql: string; const params: TDbValues; each: TDbRowEvent; out cols: TDbResultColumns): Int64; override;
    procedure BeginRead; override;
    procedure BeginWrite; override;
    function LastInsertId: string; override;
    function ServerVersion: Integer; override;
    function Dialect: TSqlDialect; override;
    procedure Cancel; override;
  end;

{ the SQL as it is sent: the values written into the places of ?1, ?2 ... outside quotes and comments }
function MySql(const sql: string; const params: TDbValues): RawByteString;

implementation

uses
  ctypes, dynlibs, {$IFDEF UNIX}BaseUnix{$ELSE}Windows, WinSock{$ENDIF}{$IFDEF LINUX}, sockets{$ENDIF};

type
  PMysql = Pointer;
  PRes = Pointer;
  PRow = ^PAnsiChar;
  PLongs = ^culong;          { C's unsigned long: 32 bits on 64 bit Windows, 64 on Linux }
  {$PACKRECORDS C}
  { the start of MYSQL_FIELD, the same in both libraries }
  PField = ^TField;
  TField = record
    Name, OrgName, Table, OrgTable, Db, Catalog, Def: PAnsiChar;
    Length, MaxLength: culong;
    NameLength, OrgNameLength, TableLength, OrgTableLength, DbLength, CatalogLength, DefLength: LongWord;
    Flags, Decimals, Charset: LongWord;
    Kind: LongInt;
  end;
  {$PACKRECORDS DEFAULT}

var
  Lib: TLibHandle = NilHandle;
  LoadLock: TRTLCriticalSection;
  mysql_server_init: function(argc: LongInt; argv, groups: Pointer): LongInt; cdecl;
  mysql_init: function(h: PMysql): PMysql; cdecl;
  mysql_options: function(h: PMysql; option: LongInt; arg: Pointer): LongInt; cdecl;
  mysql_ssl_set: function(h: PMysql; key, cert, ca, capath, cipher: PAnsiChar): ByteBool; cdecl;
  mysql_get_ssl_cipher: function(h: PMysql): PAnsiChar; cdecl;
  mysql_real_connect: function(h: PMysql; host, user, password, db: PAnsiChar; port: LongWord; socket: PAnsiChar; flags: culong): PMysql; cdecl;
  mysql_errno: function(h: PMysql): LongWord; cdecl;
  mysql_error: function(h: PMysql): PAnsiChar; cdecl;
  mysql_close: procedure(h: PMysql); cdecl;
  mysql_real_query: function(h: PMysql; q: PAnsiChar; len: culong): LongInt; cdecl;
  mysql_get_socket: function(h: PMysql): PtrInt; cdecl;
  mysql_send_query: function(h: PMysql; q: PAnsiChar; len: culong): LongInt; cdecl;
  mysql_read_query_result: function(h: PMysql): ByteBool; cdecl;
  mysql_thread_id: function(h: PMysql): culong; cdecl;
  mysql_get_server_version: function(h: PMysql): culong; cdecl;
  mysql_insert_id: function(h: PMysql): QWord; cdecl;
  mysql_affected_rows: function(h: PMysql): QWord; cdecl;
  mysql_use_result: function(h: PMysql): PRes; cdecl;
  mysql_field_count: function(h: PMysql): LongWord; cdecl;
  mysql_fetch_row: function(r: PRes): PRow; cdecl;
  mysql_fetch_lengths: function(r: PRes): PLongs; cdecl;
  mysql_fetch_field_direct: function(r: PRes; i: LongWord): PField; cdecl;
  mysql_free_result: procedure(r: PRes); cdecl;

const
  OptConnectTimeout = 0;
  OptCharset = 7;
  OptLocalInfile = 8;
  OptVerifyServerCert = 21;
  OptPluginDir = 22;
  FoundRows = 2;              { an update counts the rows it matched, as the other databases do }
  FlagEnum = 256;
  FlagSet = 2048;
  BytesCharset = 63;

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
    h := LoadLibrary('libmariadb.dll');
    {$ELSE}{$IFDEF DARWIN}
    h := LoadLibrary('libmariadb.3.dylib');
    {$ELSE}
    h := LoadLibrary('libmariadb.so.3');      { also speaks to MySQL servers }
    {$ENDIF}{$ENDIF}
    missing := h = NilHandle;
    if not missing then
    begin
      Pointer(mysql_server_init) := P('mysql_server_init');
      Pointer(mysql_init) := P('mysql_init');
      Pointer(mysql_options) := P('mysql_options');
      Pointer(mysql_ssl_set) := P('mysql_ssl_set');
      Pointer(mysql_get_ssl_cipher) := P('mysql_get_ssl_cipher');
      Pointer(mysql_real_connect) := P('mysql_real_connect');
      Pointer(mysql_errno) := P('mysql_errno');
      Pointer(mysql_error) := P('mysql_error');
      Pointer(mysql_close) := P('mysql_close');
      Pointer(mysql_real_query) := P('mysql_real_query');
      Pointer(mysql_get_socket) := P('mysql_get_socket');
      Pointer(mysql_send_query) := P('mysql_send_query');
      Pointer(mysql_read_query_result) := P('mysql_read_query_result');
      Pointer(mysql_thread_id) := P('mysql_thread_id');
      Pointer(mysql_get_server_version) := P('mysql_get_server_version');
      Pointer(mysql_insert_id) := P('mysql_insert_id');
      Pointer(mysql_affected_rows) := P('mysql_affected_rows');
      Pointer(mysql_use_result) := P('mysql_use_result');
      Pointer(mysql_field_count) := P('mysql_field_count');
      Pointer(mysql_fetch_row) := P('mysql_fetch_row');
      Pointer(mysql_fetch_lengths) := P('mysql_fetch_lengths');
      Pointer(mysql_fetch_field_direct) := P('mysql_fetch_field_direct');
      Pointer(mysql_free_result) := P('mysql_free_result');
    end;
    if missing then
    begin
      if h <> NilHandle then UnloadLibrary(h);
      raise EDbError.CreateDb(ecOther, 'The MariaDB client library (libmariadb) is not installed.');
    end;
    mysql_server_init(0, nil, nil);            { once, before any thread connects }
    Lib := h;
  finally
    LeaveCriticalSection(LoadLock);
  end;
end;

{$IFDEF WINDOWS}
{ the login plugins shipped beside the program: newer ways of logging in are not inside libmariadb.dll }
function OwnPlugins: string;
begin
  Result := ExtractFilePath(ParamStr(0)) + 'plugin';
end;

{ a path as the C library opens it: in the system's own code page }
function SystemName(const path: string): AnsiString;
var
  wide: UnicodeString;
  n: Integer;
begin
  Result := '';
  wide := UTF8Decode(path);
  n := WideCharToMultiByte(CP_ACP, 0, PWideChar(wide), Length(wide), nil, 0, nil, nil);
  SetLength(Result, n);
  if n > 0 then WideCharToMultiByte(CP_ACP, 0, PWideChar(wide), Length(wide), PAnsiChar(Result), n, nil, nil);
end;
{$ENDIF}

{ something to read on the socket within a hundredth of a second }
function Readable(socket: PtrInt): Boolean;
var
{$IFDEF UNIX}
  p: tpollfd;
begin
  p.fd := socket;
  p.events := POLLIN;
  p.revents := 0;
  Result := FpPoll(@p, 1, 10) <> 0;
end;
{$ELSE}
  fds: TFDSet;
  t: TTimeVal;
begin
  FD_ZERO(fds);
  FD_SET(socket, fds);
  t.tv_sec := 0;
  t.tv_usec := 10000;
  Result := select(0, @fds, nil, nil, @t) <> 0;
end;
{$ENDIF}

function Str(p: PAnsiChar): string;
begin
  if p = nil then Result := '' else Result := Trim(StrPas(p));
end;

function Hex(const s: RawByteString): RawByteString;
const
  Digits: array[0..15] of AnsiChar = '0123456789ABCDEF';
var
  i: Integer;
begin
  SetLength(Result, Length(s) * 2);
  for i := 1 to Length(s) do
  begin
    Result[i * 2 - 1] := Digits[Ord(s[i]) shr 4];
    Result[i * 2] := Digits[Ord(s[i]) and 15];
  end;
end;

{ -12, 0.50, 1.5e-7: what may stand in SQL as it is }
function IsNumber(const s: string): Boolean;
var
  i, n: Integer;

  function Digits: Boolean;
  var
    from: Integer;
  begin
    from := i;
    while (i <= n) and (s[i] in ['0'..'9']) do Inc(i);
    Result := i > from;
  end;

begin
  n := Length(s);
  i := 1;
  if (i <= n) and (s[i] = '-') then Inc(i);
  if not Digits then exit(False);
  if (i <= n) and (s[i] = '.') then
  begin
    Inc(i);
    if not Digits then exit(False);
  end;
  if (i <= n) and (s[i] in ['e', 'E']) then
  begin
    Inc(i);
    if (i <= n) and (s[i] in ['+', '-']) then Inc(i);
    if not Digits then exit(False);
  end;
  Result := i > n;
end;

function Written(const v: TDbValue): RawByteString;
var
  i: Integer;
  bits: Boolean;
begin
  if v.State = dsNull then exit('NULL');
  if v.State <> dsFull then raise EDbError.CreateDb(ecBadValue, 'Only a whole, readable value can be written.');
  case v.Kind of
    dkInteger, dkDecimal, dkFloat:
      if IsNumber(v.Text) then exit(v.Text);
    dkBool:
      begin
        if (v.Text = '1') or (v.Text = 't') then exit('1');
        if (v.Text = '0') or (v.Text = 'f') then exit('0');
      end;
    dkBits:
      begin
        bits := v.Text <> '';
        for i := 1 to Length(v.Text) do
          if not (v.Text[i] in ['0', '1']) then bits := False;
        if bits then exit('b''' + v.Text + '''');
      end;
    dkBinary: exit('X''' + Hex(v.Text) + '''');
  end;
  Result := '_utf8mb4 X''' + Hex(v.Text) + '''';
end;

function MySql(const sql: string; const params: TDbValues): RawByteString;
var
  i, j, n, k, from: Integer;
  q: Char;

  procedure Keep(upto: Integer);        { what stands from "from" up to before upto goes over unchanged }
  begin
    Result := Result + Copy(sql, from, upto - from);
  end;

begin
  Result := '';
  n := Length(sql);
  i := 1;
  from := 1;
  while i <= n do
    if sql[i] in ['''', '"', '`'] then
    begin
      q := sql[i];
      Inc(i);
      while (i <= n) and (sql[i] <> q) do
        if (sql[i] = '\') and (q <> '`') then Inc(i, 2) else Inc(i);
      Inc(i);
    end
    else if (sql[i] = '#') or ((sql[i] = '-') and (Copy(sql, i, 3) = '-- ')) then
      while (i <= n) and (sql[i] <> #10) do Inc(i)
    else if Copy(sql, i, 2) = '/*' then
    begin
      j := Pos('*/', sql, i + 2);
      if j = 0 then i := n + 1 else i := j + 2;
    end
    else if (sql[i] = '?') and (i < n) and (sql[i + 1] in ['0'..'9']) then
    begin
      j := i + 1;
      while (j <= n) and (sql[j] in ['0'..'9']) do Inc(j);
      k := StrToInt(Copy(sql, i + 1, j - i - 1)) - 1;
      if (k < 0) or (k > High(params)) then raise EDbError.CreateDb(ecOther, 'A parameter has no value.');
      Keep(i);
      Result := Result + ' ' + Written(params[k]) + ' ';     { the spaces keep "a-?1" from turning into a comment }
      i := j;
      from := j;
    end
    else Inc(i);
  Keep(n + 1);
end;

{ 1317 and 1969: the statement was stopped; 2006, 2013, 1053, 1927: the line or the session is gone }
function ClassOf(code: LongWord): TDbErrorClass;
begin
  case code of
    1062, 1586: Result := ecUnique;
    1216, 1217, 1451, 1452: Result := ecForeignKey;
    1048, 1364: Result := ecNotNull;
    3819, 4025: Result := ecCheck;
    1406: Result := ecTooLong;
    1264, 1265, 1292, 1366: Result := ecBadValue;
    1044, 1045, 1142, 1143, 1227, 1290, 1698, 1792: Result := ecDenied;
    1205: Result := ecLocked;
    1213: Result := ecDeadlock;
    1317, 1969: Result := ecCancelled;
    1053, 1927, 2006, 2013, 2055: Result := ecLost;
  else
    Result := ecOther;
  end;
end;

{ what stands between a and b in the message }
function Between(const s, a, b: string): string;
var
  i, j: Integer;
begin
  Result := '';
  i := Pos(a, s);
  if i = 0 then exit;
  Inc(i, Length(a));
  j := Pos(b, s, i);
  if j > 0 then Result := Copy(s, i, j - i);
end;

constructor TMySession.Create;
begin
  inherited Create;
  InitCriticalSection(FCancelLock);
end;

destructor TMySession.Destroy;
begin
  Disconnect;
  DoneCriticalSection(FCancelLock);
  inherited Destroy;
end;

function TMySession.Failure(h: Pointer): EDbError;
var
  code: LongWord;
  msg: string;
begin
  code := mysql_errno(h);
  msg := Str(mysql_error(h));
  Result := EDbError.CreateDb(ClassOf(code), msg, IntToStr(code));
  case Result.ErrClass of
    ecUnique: Result.Constraint := Between(msg, 'for key ''', '''');
    ecNotNull:
      begin
        Result.Column := Between(msg, 'Column ''', '''');
        if Result.Column = '' then Result.Column := Between(msg, 'Field ''', '''');
      end;
    ecCheck: Result.Constraint := Between(msg, 'CONSTRAINT `', '`');
    ecTooLong: Result.Column := Between(msg, 'column ''', '''');
  end;
  if (h = FConn) and (Result.ErrClass = ecLost) then FConnected := False;
end;

{ a new connection, or an exception }
function TMySession.Open(const conn: TDbConn; const password: string): Pointer;
var
  timeout, off, verify: LongWord;
  err: EDbError;
  enforce: Boolean;

  function Z(const s: AnsiString): PAnsiChar;
  begin
    if s = '' then Result := nil else Result := PAnsiChar(s);
  end;

  {$IFDEF LINUX}
  { a dead line is noticed in about half a minute, while a slow statement may take as long as it likes }
  procedure KeepAlive(socket: PtrInt);

    procedure Put(level, name, value: LongInt);
    begin
      fpSetSockOpt(socket, level, name, @value, SizeOf(value));      { on a local socket these do nothing }
    end;

  begin
    Put(SOL_SOCKET, SO_KEEPALIVE, 1);
    Put(6, 4, 30);          { TCP_KEEPIDLE }
    Put(6, 5, 10);          { TCP_KEEPINTVL }
    Put(6, 6, 3);           { TCP_KEEPCNT }
    Put(6, 18, 30000);      { TCP_USER_TIMEOUT }
  end;
  {$ENDIF}

begin
  Result := mysql_init(nil);
  timeout := 10;
  off := 0;
  mysql_options(Result, OptConnectTimeout, @timeout);
  mysql_options(Result, OptCharset, PAnsiChar('utf8mb4'));
  mysql_options(Result, OptLocalInfile, @off);      { a server must not be able to ask for our files }
  {$IFDEF WINDOWS}
  if DirectoryExists(OwnPlugins) then mysql_options(Result, OptPluginDir, PAnsiChar(SystemName(OwnPlugins)));
  {$ENDIF}
  enforce := (conn.SslMode = 'require') or (conn.SslMode = 'verify-ca') or (conn.SslMode = 'verify-full');
  if enforce then mysql_ssl_set(Result, nil, nil, nil, nil, nil);
  if conn.SslMode <> '' then             { '': as the library does, which may check the certificate by itself }
  begin
    verify := Ord((conn.SslMode = 'verify-ca') or (conn.SslMode = 'verify-full'));
    mysql_options(Result, OptVerifyServerCert, @verify);
  end;
  if mysql_real_connect(Result, Z(conn.Host), Z(conn.User), Z(password), Z(conn.Database), conn.Port, nil, FoundRows) = nil then
  begin
    err := Failure(Result);
    err.NeedPassword := (err.ErrClass = ecDenied) and (password = '');
    mysql_close(Result);
    raise err;
  end;
  if enforce and (mysql_get_ssl_cipher(Result) = nil) then
  begin
    mysql_close(Result);
    raise EDbError.CreateDb(ecDenied, 'The connection asks for encryption, which this server does not give.');
  end;
  {$IFDEF LINUX}
  KeepAlive(mysql_get_socket(Result));
  {$ENDIF}
end;

procedure TMySession.Connect(const conn: TDbConn; const password: string; reading: Boolean);
var
  setup: string;
begin
  Disconnect;
  LoadLib;
  FServer := conn;
  FPassword := password;
  FConn := Open(conn, password);
  FThread := mysql_thread_id(FConn);
  FConnected := True;
  ReadOnlySession := reading;
  { the quoting rules the SQL is written for; on a writing session a value that does not fit is refused, not cut }
  setup := 'replace(replace(@@sql_mode, ''NO_BACKSLASH_ESCAPES'', ''''), ''ANSI_QUOTES'', '''')';
  if not reading then setup := 'concat(' + setup + ', '',STRICT_ALL_TABLES'')';
  setup := 'set session sql_mode = ' + setup;
  if not reading then setup := setup + ', innodb_lock_wait_timeout = 5, lock_wait_timeout = 5';
  try
    Simple(setup);
    if reading then Simple('set session transaction read only');
  except
    Disconnect;
    raise;
  end;
end;

procedure TMySession.Disconnect;
begin
  if FConn <> nil then mysql_close(FConn);
  FConn := nil;
  FConnected := False;
  FPassword := '';
end;

{ a cancel holds the lock until it has reached the server, so it can never hit the statement after the one it was
  meant for }
procedure TMySession.Running(yes: Boolean);
begin
  EnterCriticalSection(FCancelLock);
  FRunning := yes;
  if yes then FStopped := False;
  LeaveCriticalSection(FCancelLock);
end;

function TMySession.Run(const sql: string; const params: TDbValues; each: TDbRowEvent; out cols: TDbResultColumns): Int64;
var
  text: RawByteString;
  res: PRes;
  row: PRow;
  lens: PLongs;
  fields: array of PField;
  values: TDbRow;
  err: EDbError;
  i, n: Integer;
  stop, done: Boolean;
  f: PField;

  function KindOf(f: PField): TDbKind;
  begin
    if f^.Flags and FlagEnum <> 0 then exit(dkEnum);
    if f^.Flags and FlagSet <> 0 then exit(dkSet);
    case f^.Kind of
      1: if f^.Length = 1 then Result := dkBool else Result := dkInteger;     { BOOLEAN is TINYINT(1) }
      2, 3, 8, 9, 13: Result := dkInteger;
      0, 246: Result := dkDecimal;
      4, 5: Result := dkFloat;
      10, 14: Result := dkDate;
      11: Result := dkTime;
      12: Result := dkTimestamp;
      7: Result := dkTimestampTz;                  { kept as UTC, shown in the session's zone }
      16: if f^.Length = 1 then Result := dkBool else Result := dkBits;
      245: Result := dkJson;
      255: Result := dkBinary;                     { geometry }
      15, 249..254: if f^.Charset = BytesCharset then Result := dkBinary else Result := dkText;
    else
      Result := dkOther;
    end;
  end;

  function Value(c: Integer): TDbValue;
  var
    s: RawByteString;
    j, b: Integer;
  begin
    Result := Default(TDbValue);
    Result.Kind := cols[c].Kind;
    if row[c] = nil then exit;
    SetString(s, row[c], lens[c]);
    Result.State := dsFull;
    if fields[c]^.Kind = 16 then                   { bits come as bytes; shown as PostgreSQL shows them }
    begin
      Result.Text := '';
      for j := 1 to Length(s) do
        for b := 7 downto 0 do Result.Text := Result.Text + Chr(Ord('0') + (Ord(s[j]) shr b) and 1);
      j := Length(Result.Text) - Integer(fields[c]^.Length);
      if j > 0 then Delete(Result.Text, 1, j);
    end
    else if Result.Kind = dkBinary then Result.Text := s
    else
    begin
      SetCodePage(s, CP_UTF8, False);
      Result.Text := s;
      if not IsUtf8(s) then Result.State := dsBad;
    end;
  end;

begin
  Result := 0;
  cols := nil;
  NeedConnection;
  if Length(params) = 0 then text := sql          { nothing to write in: it goes as it is }
  else text := MySql(sql, params);
  res := nil;
  err := nil;
  Running(True);
  NewStatement;
  try
    if not Assigned(OnWait) then
    begin
      if mysql_real_query(FConn, PAnsiChar(text), Length(text)) <> 0 then raise Failure(FConn);
    end
    else
    begin
      if mysql_send_query(FConn, PAnsiChar(text), Length(text)) <> 0 then raise Failure(FConn);
      while not Readable(mysql_get_socket(FConn)) do Poll;
      if mysql_read_query_result(FConn) then raise Failure(FConn);
    end;
    n := mysql_field_count(FConn);
    if n = 0 then exit(Int64(mysql_affected_rows(FConn)));
    res := mysql_use_result(FConn);
    if res = nil then raise Failure(FConn);
    SetLength(cols, n);
    SetLength(fields, n);
    for i := 0 to n - 1 do
    begin
      f := mysql_fetch_field_direct(res, i);
      fields[i] := f;
      cols[i].Name := StrPas(f^.Name);
      cols[i].Kind := KindOf(f);
      cols[i].DeclType := '';
    end;
    stop := False;
    done := False;
    try
      repeat
        row := mysql_fetch_row(res);
        if row = nil then break;
        if stop then continue;            { the rest has to be read before the connection is free }
        Inc(Result);
        if Result mod 200 = 0 then Poll;
        if not Assigned(each) then continue;
        lens := mysql_fetch_lengths(res);
        SetLength(values, n);
        for i := 0 to n - 1 do values[i] := Value(i);
        each(values, stop);
      until False;
      done := True;
    finally
      { an exception out of "each": the session stays usable }
      if not done then
        while mysql_fetch_row(res) <> nil do ;
    end;
    if mysql_errno(FConn) <> 0 then err := Failure(FConn);
  finally
    if res <> nil then mysql_free_result(res);
    Running(False);
  end;
  { a stopped SLEEP, among others, ends as if nothing had happened }
  if FStopped then
  begin
    err.Free;
    raise EDbError.CreateDb(ecCancelled, 'The statement was stopped.', '1317');
  end;
  if err <> nil then raise err;
end;

procedure TMySession.BeginRead;
begin
  Simple('start transaction read only');
end;

procedure TMySession.BeginWrite;
begin
  inherited BeginWrite;
  Simple('start transaction');
end;

function TMySession.LastInsertId: string;
begin
  NeedConnection;
  Result := IntToStr(mysql_insert_id(FConn));
end;

function TMySession.ServerVersion: Integer;
begin
  NeedConnection;
  Result := mysql_get_server_version(FConn);
end;

function TMySession.Dialect: TSqlDialect;
begin
  Result := sdMysql;
end;

procedure TMySession.Cancel;
var
  other: Pointer;
  q: AnsiString;
begin
  EnterCriticalSection(FCancelLock);
  try
    if not FRunning or FStopped then exit;
    FStopped := True;
    try
      other := Open(FServer, FPassword);
    except
      on EDbError do exit;
    end;
    q := 'kill query ' + IntToStr(FThread);
    mysql_real_query(other, PAnsiChar(q), Length(q));
    mysql_close(other);
  finally
    LeaveCriticalSection(FCancelLock);
  end;
end;

initialization
  InitCriticalSection(LoadLock);
finalization
  DoneCriticalSection(LoadLock);
end.

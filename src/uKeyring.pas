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

unit uKeyring;
{$mode objfpc}{$H+}
{ Database passwords in the system's keyring: on Linux the Secret Service (through libsecret, which is loaded
  when first used), on Windows the Credential Manager.  A password belongs to an account "user@host:port/database", so it is only ever offered to
  the server it was given for.  This program writes it to no file.  On other systems there is no keyring here yet. }

interface

const
  { what the person knows it as }
  KeyringName = {$IFDEF WINDOWS}'Windows Credential Manager'{$ELSE}'the keyring'{$ENDIF};

var
  { the program's own name for its passwords, set before the first use }
  KeyringSchema: AnsiString = 'org.mythicalkingdom.mk.Database';      { one for the MK programs, as their list is }

function KeyringAvailable: Boolean;
{ '' when there is none, or no keyring }
function KeyringLookup(const account: string): string;
{ why: what the keyring said when it did not take it }
function KeyringStore(const account, labelText, password: string; out why: string): Boolean;
procedure KeyringForget(const account: string);
{ the same under another program's name: passwords kept before the programs shared one }
function KeyringLookupAs(const schemaName, account: string): string;
procedure KeyringForgetAs(const schemaName, account: string);

implementation

{$IFDEF LINUX}
uses SysUtils, dynlibs;

type
  {$PACKRECORDS C}
  TSchemaAttribute = record
    Name: PAnsiChar;
    Kind: LongInt;                  { 0: a text }
  end;
  TSchema = record
    Name: PAnsiChar;
    Flags: LongInt;
    Attributes: array[0..31] of TSchemaAttribute;
    Reserved: LongInt;
    Reserved1, Reserved2, Reserved3, Reserved4, Reserved5, Reserved6, Reserved7: Pointer;
  end;
  {$PACKRECORDS DEFAULT}

var
  Tried: Boolean = False;
  Ready: Boolean = False;
  Schema: TSchema;
  secret_store: function(schema, attributes: Pointer; collection, labelText, password: PAnsiChar; cancellable: Pointer; error: PPointer): LongInt; cdecl;
  secret_lookup: function(schema, attributes, cancellable: Pointer; error: PPointer): PAnsiChar; cdecl;
  secret_clear: function(schema, attributes, cancellable: Pointer; error: PPointer): LongInt; cdecl;
  secret_free: procedure(password: PAnsiChar); cdecl;
  g_hash_table_new: function(hash, equal: Pointer): Pointer; cdecl;
  g_hash_table_insert: function(table, key, value: Pointer): LongInt; cdecl;
  g_hash_table_unref: procedure(table: Pointer); cdecl;
  g_error_free: procedure(error: Pointer); cdecl;
  g_str_hash, g_str_equal: Pointer;

function KeyringAvailable: Boolean;
var
  s, g: TLibHandle;
  ok: Boolean;

  function P(lib: TLibHandle; const name: string): Pointer;
  begin
    Result := GetProcedureAddress(lib, name);
    if Result = nil then ok := False;
  end;

begin
  if not Tried then
  begin
    Tried := True;
    s := LoadLibrary('libsecret-1.so.0');
    g := LoadLibrary('libglib-2.0.so.0');
    ok := (s <> NilHandle) and (g <> NilHandle);
    if ok then
    begin
      Pointer(secret_store) := P(s, 'secret_password_storev_sync');
      Pointer(secret_lookup) := P(s, 'secret_password_lookupv_sync');
      Pointer(secret_clear) := P(s, 'secret_password_clearv_sync');
      Pointer(secret_free) := P(s, 'secret_password_free');
      Pointer(g_hash_table_new) := P(g, 'g_hash_table_new');
      Pointer(g_hash_table_insert) := P(g, 'g_hash_table_insert');
      Pointer(g_hash_table_unref) := P(g, 'g_hash_table_unref');
      Pointer(g_error_free) := P(g, 'g_error_free');
      g_str_hash := P(g, 'g_str_hash');
      g_str_equal := P(g, 'g_str_equal');
    end;
    if ok then
    begin
      FillChar(Schema, SizeOf(Schema), 0);
      Schema.Name := PAnsiChar(KeyringSchema);
      Schema.Attributes[0].Name := 'account';
    end;
    Ready := ok;
  end;
  Result := Ready;
end;

function Attributes(const account: AnsiString): Pointer;
begin
  Result := g_hash_table_new(g_str_hash, g_str_equal);
  g_hash_table_insert(Result, PAnsiChar('account'), PAnsiChar(account));      { account lives as long as the table }
end;

function KeyringLookupAs(const schemaName, account: string): string;
var
  t, err: Pointer;
  p: PAnsiChar;
  key, name: AnsiString;
  other: TSchema;
begin
  Result := '';
  if not KeyringAvailable then exit;
  key := account;
  name := schemaName;
  t := Attributes(key);
  err := nil;
  other := Schema;
  other.Name := PAnsiChar(name);
  p := secret_lookup(@other, t, nil, @err);
  if p <> nil then
  begin
    Result := StrPas(p);
    secret_free(p);
  end;
  if err <> nil then g_error_free(err);
  g_hash_table_unref(t);
end;

type
  PGError = ^TGError;
  TGError = record
    Domain: LongWord;
    Code: LongInt;
    Message: PAnsiChar;
  end;

function KeyringStore(const account, labelText, password: string; out why: string): Boolean;
var
  t, err: Pointer;
  key, name: AnsiString;
  own: TSchema;
begin
  Result := False;
  why := 'libsecret is not installed';
  if not KeyringAvailable then exit;
  why := '';
  key := account;
  t := Attributes(key);
  err := nil;
  name := KeyringSchema;
  own := Schema;
  own.Name := PAnsiChar(name);
  Result := (secret_store(@own, t, nil, PAnsiChar(AnsiString(labelText)), PAnsiChar(AnsiString(password)), nil, @err) <> 0) and (err = nil);
  if err <> nil then
  begin
    why := StrPas(PGError(err)^.Message);
    g_error_free(err);
  end;
  g_hash_table_unref(t);
end;

procedure KeyringForgetAs(const schemaName, account: string);
var
  t, err: Pointer;
  key, name: AnsiString;
  other: TSchema;
begin
  if not KeyringAvailable then exit;
  key := account;
  name := schemaName;
  t := Attributes(key);
  err := nil;
  other := Schema;
  other.Name := PAnsiChar(name);
  secret_clear(@other, t, nil, @err);
  if err <> nil then g_error_free(err);
  g_hash_table_unref(t);
end;

function KeyringLookup(const account: string): string;
begin
  Result := KeyringLookupAs(KeyringSchema, account);
end;

procedure KeyringForget(const account: string);
begin
  KeyringForgetAs(KeyringSchema, account);
end;

{$ELSE}
{$IFDEF WINDOWS}
uses Windows, SysUtils;

const
  CredGeneric = 1;
  KeptOnThisMachine = 2;          { for this user, not carried to other machines }
  MostBytes = 2560;

type
  {$PACKRECORDS C}
  TCredential = record
    Flags, Kind: DWORD;
    TargetName, Comment: PWideChar;
    LastWritten: TFileTime;
    BlobSize: DWORD;
    Blob: PByte;
    Persist, AttributeCount: DWORD;
    Attributes: Pointer;
    TargetAlias, UserName: PWideChar;
  end;
  PCredential = ^TCredential;
  {$PACKRECORDS DEFAULT}

function CredWriteW(credential: PCredential; flags: DWORD): BOOL; stdcall; external 'advapi32.dll';
function CredReadW(target: PWideChar; kind, flags: DWORD; out credential: PCredential): BOOL; stdcall; external 'advapi32.dll';
function CredDeleteW(target: PWideChar; kind, flags: DWORD): BOOL; stdcall; external 'advapi32.dll';
procedure CredFree(buffer: Pointer); stdcall; external 'advapi32.dll';

{ one list for every program's passwords, so the program's name goes in front }
function Target(const schemaName, account: string): UnicodeString;
begin
  Result := UTF8Decode(schemaName + ':' + account);
end;

function KeyringAvailable: Boolean;
begin
  Result := True;
end;

function KeyringLookupAs(const schemaName, account: string): string;
var
  c: PCredential;
  name: UnicodeString;
  bytes: AnsiString;
begin
  Result := '';
  name := Target(schemaName, account);
  c := nil;
  if not CredReadW(PWideChar(name), CredGeneric, 0, c) then exit;
  SetString(bytes, PAnsiChar(c^.Blob), c^.BlobSize);
  CredFree(c);
  Result := bytes;
end;

function KeyringStore(const account, labelText, password: string; out why: string): Boolean;
var
  c: TCredential;
  name, user, comment: UnicodeString;
  bytes: AnsiString;
begin
  Result := False;
  why := 'the password is too long for Windows Credential Manager';
  bytes := password;
  if Length(bytes) > MostBytes then exit;
  name := Target(KeyringSchema, account);
  user := UTF8Decode(account);
  comment := UTF8Decode(labelText);
  FillChar(c, SizeOf(c), 0);
  c.Kind := CredGeneric;
  c.TargetName := PWideChar(name);
  c.UserName := PWideChar(user);
  c.Comment := PWideChar(comment);
  c.BlobSize := Length(bytes);
  c.Blob := PByte(PAnsiChar(bytes));
  c.Persist := KeptOnThisMachine;
  Result := CredWriteW(@c, 0);
  if Result then why := '' else why := Trim(SysErrorMessage(GetLastError));
end;

procedure KeyringForgetAs(const schemaName, account: string);
var
  name: UnicodeString;
begin
  name := Target(schemaName, account);
  CredDeleteW(PWideChar(name), CredGeneric, 0);
end;

function KeyringLookup(const account: string): string;
begin
  Result := KeyringLookupAs(KeyringSchema, account);
end;

procedure KeyringForget(const account: string);
begin
  KeyringForgetAs(KeyringSchema, account);
end;

{$ELSE}

function KeyringAvailable: Boolean;
begin
  Result := False;
end;

function KeyringLookup(const account: string): string;
begin
  Result := '';
end;

function KeyringLookupAs(const schemaName, account: string): string;
begin
  Result := '';
end;

procedure KeyringForgetAs(const schemaName, account: string);
begin
end;

function KeyringStore(const account, labelText, password: string; out why: string): Boolean;
begin
  why := 'there is no keyring on this system yet';
  Result := False;
end;

procedure KeyringForget(const account: string);
begin
end;

{$ENDIF}
{$ENDIF}

end.

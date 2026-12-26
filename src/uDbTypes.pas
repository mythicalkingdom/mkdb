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

{ Values, columns and errors, the same for every database.  A value is kept as the text the server gave, never as a
  floating point number, so that what was not edited can never change. }
unit uDbTypes;
{$mode objfpc}{$H+}

interface

uses
  SysUtils;

type
  TDbKind = (dkText, dkInteger, dkDecimal, dkFloat, dkBool, dkDate, dkTime, dkTimestamp, dkTimestampTz,
    dkInterval, dkUuid, dkJson, dkEnum, dkSet, dkBits, dkBinary, dkOther);
  TDbState = (dsNull, dsFull, dsPreview, dsBad);  { dsPreview: only the start is here; dsBad: not valid text in its encoding }

  TDbValue = record
    State: TDbState;
    Kind: TDbKind;              { the column's; in SQLite the value's own }
    Text: RawByteString;        { UTF-8, in the database's own notation; the bytes themselves for dkBinary }
    FullSize: Int64;            { bytes of the whole value when State = dsPreview }
  end;
  TDbValues = array of TDbValue;
  TDbRow = TDbValues;

  TDbResultColumn = record
    Name: string;
    Kind: TDbKind;              { in SQLite by the declared type; each value says its own }
    DeclType: string;           { SQLite's declared type; '' elsewhere }
  end;
  TDbResultColumns = array of TDbResultColumn;

  TDbErrorClass = (ecUnique, ecForeignKey, ecNotNull, ecCheck, ecTooLong, ecBadValue, ecDenied, ecLocked, ecDeadlock,
    ecCancelled, ecLost, ecOther);

  EDbError = class(Exception)
  public
    ErrClass: TDbErrorClass;
    Code: string;               { the server's own: an SQLSTATE, or SQLite's extended result code }
    Full: string;               { PostgreSQL: the server's whole report, with the line and the hint; '' elsewhere }
    Constraint, Column: string; { where the server names them }
    NeedPassword: Boolean;      { connecting: the server asked for one and none was given }
    constructor CreateDb(cls: TDbErrorClass; const msg: string; const acode: string = '');
  end;

function DbNull: TDbValue;
function DbText(const s: RawByteString; kind: TDbKind = dkText): TDbValue;
function IsUtf8(const s: RawByteString): Boolean;

implementation

constructor EDbError.CreateDb(cls: TDbErrorClass; const msg: string; const acode: string);
begin
  inherited Create(msg);
  ErrClass := cls;
  Code := acode;
end;

function DbNull: TDbValue;
begin
  Result := Default(TDbValue);
end;

function DbText(const s: RawByteString; kind: TDbKind): TDbValue;
begin
  Result := Default(TDbValue);
  Result.State := dsFull;
  Result.Kind := kind;
  Result.Text := s;
  SetCodePage(Result.Text, CP_UTF8, False);
end;

function IsUtf8(const s: RawByteString): Boolean;
var
  i, n, k, extra: Integer;
  b: Byte;
  code, least: LongWord;
begin
  i := 1;
  n := Length(s);
  while i <= n do
  begin
    b := Ord(s[i]);
    if b < $80 then begin Inc(i); continue; end;
    if b and $E0 = $C0 then begin extra := 1; code := b and $1F; least := $80; end
    else if b and $F0 = $E0 then begin extra := 2; code := b and $0F; least := $800; end
    else if b and $F8 = $F0 then begin extra := 3; code := b and $07; least := $10000; end
    else exit(False);
    if i + extra > n then exit(False);
    for k := 1 to extra do
    begin
      if Ord(s[i + k]) and $C0 <> $80 then exit(False);
      code := (code shl 6) or (Ord(s[i + k]) and $3F);
    end;
    if (code < least) or (code > $10FFFF) or ((code >= $D800) and (code <= $DFFF)) then exit(False);
    Inc(i, extra + 1);
  end;
  Result := True;
end;

end.

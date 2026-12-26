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

{ SQL as text: the three dialects, one statement with :name parameters, and names written so that they can only be
  names.  PrepareSql, SqlName and the reserved words are mksheet's (uQuery, uCatalog), moved unchanged. }
unit uSqlText;
{$mode objfpc}{$H+}

interface

uses
  Classes, SysUtils;

const
  ParamMark = #1;

type
  TSqlDialect = (sdSqlite, sdPostgres, sdMysql);

{ The SQL with :name replaced by the database's numbered parameters; names lists them in number order.
  False (with err) when it is empty or holds more than one statement. }
function PrepareSql(const sql: string; dialect: TSqlDialect; out native: string; names: TStrings; out err: string): Boolean;
{ a name as it must be written in this dialect: quoted unless it can stand as it is }
function SqlName(dialect: TSqlDialect; const name: string): string;
{ a table, with its schema when that is needed (current: the schema is searched without being named) }
function TableRef(dialect: TSqlDialect; const schema, name: string; current: Boolean): string;

implementation

const
  { words that cannot be a name as they stand in at least one of the databases }
  Reserved = ' add all alter analyse analyze and any array as asc authorization between binary both by case cast check ' +
    'collate column condition constraint create cross current current_date current_time current_timestamp current_user ' +
    'database default deferrable delete desc describe distinct div do drop else end except exists explain false fetch ' +
    'filter for foreign freeze from full grant group having if ilike in index initially inner insert intersect interval ' +
    'into is isnull join key keys lateral leading left like limit localtime localtimestamp lock natural not notnull null ' +
    'offset on only or order outer over overlaps placing primary range rank read references returning right row rows ' +
    'schema select session_user set show similar some symmetric table tablesample then to trailing transaction trigger ' +
    'true union unique update usage user using values variadic verbose when where window with write ';
  { and those that MariaDB or MySQL keep besides }
  MyReserved = ' accessible asensitive before bigint blob call cascade change char character continue convert cursor ' +
    'databases day_hour day_microsecond day_minute day_second dec decimal declare delayed delete_domain_id deterministic ' +
    'distinctrow do_domain_ids double dual each elseif empty enclosed escaped exit float float4 float8 force fulltext ' +
    'function general groups high_priority hour_microsecond hour_minute hour_second ignore ignore_domain_ids ' +
    'ignore_server_ids infile inout insensitive int int1 int2 int3 int4 int8 integer iterate kill lag lead leave linear ' +
    'lines load long longblob longtext loop low_priority master_heartbeat_period master_ssl_verify_server_cert match ' +
    'maxvalue mediumblob mediumint mediumtext middleint minute_microsecond minute_second mod modifies ' +
    'no_write_to_binlog numeric of optimize option optionally out outfile page_checksum parse_vcol_expr partition ' +
    'position precision procedure purge reads read_write real recursive ref_system_id regexp release rename repeat ' +
    'replace require resignal restrict return revoke rlike row_number schemas second_microsecond sensitive separator ' +
    'signal slow smallint spatial specific sql sqlexception sqlstate sqlwarning sql_big_result sql_calc_found_rows ' +
    'sql_small_result ssl starting stats_auto_recalc stats_persistent stats_sample_pages straight_join system ' +
    'terminated tinyblob tinyint tinytext undo unlock unsigned use utc_date utc_time utc_timestamp varbinary varchar ' +
    'varcharacter varying while xor year_month zerofill ';

function IsNameStart(c: Char): Boolean; inline;
begin
  Result := c in ['A'..'Z', 'a'..'z', '_'];
end;

function IsNameChar(c: Char): Boolean; inline;
begin
  Result := c in ['A'..'Z', 'a'..'z', '0'..'9', '_'];
end;

function PrepareSql(const sql: string; dialect: TSqlDialect; out native: string; names: TStrings; out err: string): Boolean;
var
  i, n, j, k, depth: Integer;
  c, q: Char;
  ended, any, backslash: Boolean;
  tag, name: string;

  function At(p: Integer): Char;
  begin
    if p <= n then Result := sql[p] else Result := #0;
  end;

  { the text from i up to and including position last goes over unchanged }
  procedure Keep(last: Integer);
  begin
    if last > n then last := n;
    native := native + Copy(sql, i, last - i + 1);
    i := last + 1;
  end;

  function Token: Boolean;            { something other than space and comments: not allowed after ';' }
  begin
    Result := not ended;
    any := True;
  end;

begin
  Result := False;
  native := '';
  err := '';
  names.Clear;
  n := Length(sql);
  if Pos(ParamMark, sql) > 0 then begin err := 'The SQL holds a control character.'; exit; end;
  i := 1;
  ended := False;
  any := False;
  while i <= n do
  begin
    c := sql[i];
    { MySQL runs what is in /*! */ and /*M! */ although it looks like a comment }
    if (dialect = sdMysql) and (c = '/') and (At(i + 1) = '*') and ((At(i + 2) = '!') or ((UpCase(At(i + 2)) = 'M') and (At(i + 3) = '!'))) then
    begin
      err := 'Comments that MySQL runs (/*! ... */) are not allowed.';
      exit;
    end;
    { '--' starts a comment in MySQL only with a space behind it; '#' starts one too }
    if ((c = '-') and (At(i + 1) = '-') and ((dialect <> sdMysql) or (At(i + 2) <= ' '))) or ((dialect = sdMysql) and (c = '#')) then
    begin
      j := i;
      while (j <= n) and (sql[j] <> #10) do Inc(j);
      Keep(j);
    end
    else if (c = '/') and (At(i + 1) = '*') then
    begin
      { PostgreSQL comments nest }
      depth := 1;
      j := i + 2;
      while (j <= n) and (depth > 0) do
        if (sql[j] = '*') and (At(j + 1) = '/') then begin Dec(depth); Inc(j, 2); end
        else if (dialect = sdPostgres) and (sql[j] = '/') and (At(j + 1) = '*') then begin Inc(depth); Inc(j, 2); end
        else Inc(j);
      if depth > 0 then begin err := 'A comment is not closed.'; exit; end;
      Keep(j - 1);
    end
    else if c in [' ', #9, #10, #13] then Keep(i)
    else if c = ';' then
    begin
      ended := True;
      Inc(i);
    end
    else
    begin
      if not Token then
      begin
        err := 'Only one statement can be run.';
        exit;
      end;
      if (c in ['''', '"']) or ((dialect = sdSqlite) and (c in ['`', '['])) or ((dialect = sdMysql) and (c = '`')) then
      begin
        if c = '[' then q := ']' else q := c;
        { E'...' in PostgreSQL takes \' as a quote }
        backslash := ((dialect = sdPostgres) and (c = '''') and (i > 1) and (UpCase(sql[i - 1]) = 'E') and
                      ((i = 2) or not IsNameChar(sql[i - 2]))) or ((dialect = sdMysql) and (c <> '`'));
        j := i + 1;
        while j <= n do
          if backslash and (sql[j] = '\') then Inc(j, 2)
          else if sql[j] = q then
          begin
            if (At(j + 1) = q) and (q <> ']') then Inc(j, 2) else break;
          end
          else Inc(j);
        if j > n then begin err := 'A quote is not closed.'; exit; end;
        Keep(j);
      end
      else if (dialect = sdPostgres) and (c = '$') and ((i = 1) or not IsNameChar(sql[i - 1])) then
      begin
        { $tag$ ... $tag$ }
        j := i + 1;
        while (j <= n) and IsNameChar(sql[j]) do Inc(j);
        if (At(j) <> '$') or ((j > i + 1) and (sql[i + 1] in ['0'..'9'])) then
        begin
          err := 'Write parameters as :name, not as $1.';
          exit;
        end;
        tag := Copy(sql, i, j - i + 1);
        k := Pos(tag, sql, j + 1);
        if k = 0 then begin err := 'A ' + tag + ' quote is not closed.'; exit; end;
        Keep(k + Length(tag) - 1);
      end
      else if ((dialect = sdSqlite) and (c in ['?', '$', '@'])) or ((dialect = sdMysql) and (c = '?')) then
      begin
        err := 'Write parameters as :name.';
        exit;
      end
      else if (c = ':') and (At(i + 1) = ':') then Keep(i + 1)          { a cast }
      else if (c = ':') and IsNameStart(At(i + 1)) and ((i = 1) or not (IsNameChar(sql[i - 1]) or (sql[i - 1] in [']', ')']))) then
      begin
        j := i + 1;
        while (j <= n) and IsNameChar(sql[j]) do Inc(j);
        name := LowerCase(Copy(sql, i + 1, j - i - 1));
        k := names.IndexOf(name);
        if k < 0 then k := names.Add(name);
        case dialect of
          sdPostgres: native := native + '$' + IntToStr(k + 1);
          sdSqlite: native := native + '?' + IntToStr(k + 1);
          sdMysql: native := native + ParamMark + IntToStr(k + 1) + ParamMark;
        end;
        i := j;
      end
      else if IsNameChar(c) then
      begin
        j := i;
        while (j <= n) and IsNameChar(sql[j]) do Inc(j);
        Keep(j - 1);
      end
      else Keep(i);
    end;
  end;
  if not any then
  begin
    err := 'There is no SQL.';
    exit;
  end;
  Result := True;
end;

function SqlName(dialect: TSqlDialect; const name: string): string;
var
  i: Integer;
  plain: Boolean;
  q: Char;
begin
  plain := (name <> '') and not (name[1] in ['0'..'9']) and (Pos(' ' + LowerCase(name) + ' ', Reserved) = 0)
    and ((dialect <> sdMysql) or (Pos(' ' + LowerCase(name) + ' ', MyReserved) = 0));
  for i := 1 to Length(name) do
    { PostgreSQL reads a name without quotes as small letters }
    if not ((name[i] in ['a'..'z', '0'..'9', '_']) or ((dialect <> sdPostgres) and (name[i] in ['A'..'Z']))) then plain := False;
  if plain then exit(name);
  if dialect = sdMysql then q := '`' else q := '"';
  Result := q + StringReplace(name, q, q + q, [rfReplaceAll]) + q;
end;

function TableRef(dialect: TSqlDialect; const schema, name: string; current: Boolean): string;
begin
  Result := SqlName(dialect, name);
  if (schema <> '') and not current then Result := SqlName(dialect, schema) + '.' + Result;
end;

end.

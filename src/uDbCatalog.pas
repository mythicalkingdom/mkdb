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

{ What a database holds: tables and views, their columns, keys, indexes, and what a definition shows.  Read in a few
  statements, all of it at once. }
unit uDbCatalog;
{$mode objfpc}{$H+}

interface

uses
  Classes, SysUtils, contnrs, uDbTypes, uDbSession;

type
  TCatColumn = record
    Name, TypeName, DefaultText, Comment: string;
    Kind: TDbKind;
    NotNull, AutoNumber, Generated, Unique: Boolean;
    NumberOnly: Boolean;                 { PostgreSQL's GENERATED ALWAYS AS IDENTITY: not to be typed }
    OffsetOnly: Boolean;                 { its text does not compare as it sorts: no page may continue from a value of it }
  end;

  TCatTable = record
    Schema, Name, Comment: string;       { Schema '' in SQLite and MariaDB }
    Current: Boolean;                    { found without naming its schema }
    IsView: Boolean;
    Estimate: Int64;                     { rows, roughly; -1 unknown }
    Columns: array of TCatColumn;
    Key: array of Integer;               { columns of the primary key, in its order }
    Indexed: array of string;            { first columns of the other indexes }
    Checks, Triggers, ForeignKeys: array of string;
    IndexText: array of string;          { every index but the primary key's, in full }
    ViewText: string;
    Rowid: string;                       { SQLite: the hidden number of a row, when the table has one }
  end;
  TCatalog = array of TCatTable;

function ReadCatalog(s: TDbSession): TCatalog;

implementation

uses
  uDbPg, uDbLite, uDbMy;

type
  TGrid = class
    Rows: array of TDbRow;
    N: Integer;
    procedure Take(const row: TDbRow; var stop: Boolean);
    procedure Ask(s: TDbSession; const sql: string; const params: TDbValues = nil);
    function S(r, c: Integer): string;
    function B(r, c: Integer): Boolean;
  end;

procedure TGrid.Take(const row: TDbRow; var stop: Boolean);
begin
  if N = Length(Rows) then SetLength(Rows, N * 2 + 32);
  Rows[N] := Copy(row);
  Inc(N);
end;

procedure TGrid.Ask(s: TDbSession; const sql: string; const params: TDbValues);
var
  cols: TDbResultColumns;
begin
  N := 0;
  s.Run(sql, params, @Take, cols);
end;

function TGrid.S(r, c: Integer): string;
begin
  if Rows[r][c].State = dsNull then Result := '' else Result := Rows[r][c].Text;
end;

function TGrid.B(r, c: Integer): Boolean;
begin
  Result := (S(r, c) = 't') or (S(r, c) = '1');
end;

procedure ReadPg(s: TDbSession; g: TGrid; var cat: TCatalog);
const
  { the tables the user may see; used by every statement below }
  Seen = '(select c.oid from pg_catalog.pg_class c join pg_catalog.pg_namespace n on n.oid = c.relnamespace ' +
    'where c.relkind in (''r'', ''p'', ''v'', ''m'', ''f'') and not c.relispartition ' +
    'and n.nspname not in (''pg_catalog'', ''information_schema'') and n.nspname not like ''pg\_toast%'' ' +
    'and pg_catalog.has_schema_privilege(n.oid, ''usage'') and pg_catalog.has_any_column_privilege(c.oid, ''select''))';
var
  at: TFPHashList;
  i, t, c: Integer;
  generated, identity, always, text: string;

  function Table(const oid: string): Integer;
  begin
    Result := PtrInt(at.Find(oid)) - 1;
  end;

  function Column(ti: Integer; const name: string): Integer;
  var
    j: Integer;
  begin
    for j := 0 to High(cat[ti].Columns) do
      if cat[ti].Columns[j].Name = name then exit(j);
    Result := -1;
  end;

begin
  at := TFPHashList.Create;
  try
    g.Ask(s, 'select c.oid, n.nspname, c.relname, c.relkind, c.reltuples::bigint, pg_catalog.obj_description(c.oid, ''pg_class''), ' +
      'pg_catalog.pg_table_is_visible(c.oid), case when c.relkind in (''v'', ''m'') then pg_catalog.pg_get_viewdef(c.oid, true) end ' +
      'from pg_catalog.pg_class c join pg_catalog.pg_namespace n on n.oid = c.relnamespace ' +
      'where c.oid in ' + Seen + ' order by not pg_catalog.pg_table_is_visible(c.oid), n.nspname, c.relname');
    SetLength(cat, g.N);
    for i := 0 to g.N - 1 do
    begin
      cat[i].Schema := g.S(i, 1);
      cat[i].Name := g.S(i, 2);
      cat[i].IsView := (g.S(i, 3) = 'v') or (g.S(i, 3) = 'm');
      { a table never analysed says -1, or 0 before PostgreSQL 14 }
      cat[i].Estimate := StrToInt64Def(g.S(i, 4), -1);
      if cat[i].Estimate <= 0 then cat[i].Estimate := -1;
      cat[i].Comment := g.S(i, 5);
      cat[i].Current := g.B(i, 6);
      cat[i].ViewText := g.S(i, 7);
      at.Add(g.S(i, 0), Pointer(PtrInt(i + 1)));
    end;

    if s.ServerVersion >= 120000 then generated := 'a.attgenerated <> ''''' else generated := 'false';
    if s.ServerVersion >= 100000 then identity := 'a.attidentity <> ''''' else identity := 'false';
    if s.ServerVersion >= 100000 then always := 'a.attidentity = ''a''' else always := 'false';
    g.Ask(s, 'select a.attrelid, a.attname, pg_catalog.format_type(a.atttypid, a.atttypmod), a.attnotnull, ' +
      'pg_catalog.pg_get_expr(d.adbin, d.adrelid), pg_catalog.col_description(a.attrelid, a.attnum), ' + identity + ', ' + generated + ', ' +
      'a.atttypid, y.typtype, ' + always + ' from pg_catalog.pg_attribute a join pg_catalog.pg_type y on y.oid = a.atttypid ' +
      'left join pg_catalog.pg_attrdef d on d.adrelid = a.attrelid and d.adnum = a.attnum ' +
      'where a.attnum > 0 and not a.attisdropped and a.attrelid in ' + Seen +
      ' and pg_catalog.has_column_privilege(a.attrelid, a.attnum, ''select'') order by a.attrelid, a.attnum');
    for i := 0 to g.N - 1 do
    begin
      t := Table(g.S(i, 0));
      if t < 0 then continue;
      c := Length(cat[t].Columns);
      SetLength(cat[t].Columns, c + 1);
      with cat[t].Columns[c] do
      begin
        Name := g.S(i, 1);
        TypeName := g.S(i, 2);
        NotNull := g.B(i, 3);
        DefaultText := g.S(i, 4);
        Comment := g.S(i, 5);
        Generated := g.B(i, 7);
        AutoNumber := g.B(i, 6) or (Copy(DefaultText, 1, 8) = 'nextval(');
        NumberOnly := g.B(i, 10);
        if g.S(i, 9) = 'e' then Kind := dkEnum else Kind := PgKind(StrToInt64Def(g.S(i, 8), 0));
      end;
    end;

    g.Ask(s, 'select i.indrelid, i.indexrelid, i.indisprimary, i.indisunique and i.indpred is null, k.n, a.attname, i.indnkeyatts ' +
      'from pg_catalog.pg_index i cross join lateral unnest(i.indkey::int2[]) with ordinality k(attnum, n) ' +
      'join pg_catalog.pg_attribute a on a.attrelid = i.indrelid and a.attnum = k.attnum ' +
      'where i.indrelid in ' + Seen + ' order by i.indrelid, i.indexrelid, k.n');
    for i := 0 to g.N - 1 do
    begin
      t := Table(g.S(i, 0));
      if t < 0 then continue;
      if StrToIntDef(g.S(i, 4), 0) > StrToIntDef(g.S(i, 6), 0) then continue;     { only carried along }
      c := Column(t, g.S(i, 5));
      if c < 0 then continue;
      if g.B(i, 2) then Insert(c, cat[t].Key, Length(cat[t].Key))
      else if g.S(i, 4) = '1' then
      begin
        Insert(g.S(i, 5), cat[t].Indexed, Length(cat[t].Indexed));
        if g.B(i, 3) and (g.S(i, 6) = '1') then cat[t].Columns[c].Unique := True;
      end;
    end;

    g.Ask(s, 'select i.indrelid, x.relname, i.indisunique, pg_catalog.pg_get_indexdef(i.indexrelid) from pg_catalog.pg_index i ' +
      'join pg_catalog.pg_class x on x.oid = i.indexrelid where not i.indisprimary and i.indrelid in ' + Seen + ' order by i.indrelid, x.relname');
    for i := 0 to g.N - 1 do
    begin
      t := Table(g.S(i, 0));
      if t < 0 then continue;
      { "CREATE INDEX n ON t USING btree (a, b) WHERE ...": what follows USING says it all }
      text := g.S(i, 3);
      c := Pos(' USING ', text);
      if c > 0 then Delete(text, 1, c + 6);
      if g.B(i, 2) then text := 'unique ' + g.S(i, 1) + ': ' + text else text := 'index ' + g.S(i, 1) + ': ' + text;
      Insert(text, cat[t].IndexText, Length(cat[t].IndexText));
    end;

    g.Ask(s, 'select conrelid, contype, conname, pg_catalog.pg_get_constraintdef(oid, true) from pg_catalog.pg_constraint ' +
      'where contype in (''c'', ''f'') and conrelid in ' + Seen + ' order by conrelid, conname');
    for i := 0 to g.N - 1 do
    begin
      t := Table(g.S(i, 0));
      if t < 0 then continue;
      if g.S(i, 1) = 'c' then Insert(g.S(i, 2) + ': ' + g.S(i, 3), cat[t].Checks, Length(cat[t].Checks))
      else Insert(g.S(i, 3), cat[t].ForeignKeys, Length(cat[t].ForeignKeys));
    end;

    g.Ask(s, 'select tgrelid, pg_catalog.pg_get_triggerdef(oid, true) from pg_catalog.pg_trigger ' +
      'where not tgisinternal and tgrelid in ' + Seen + ' order by tgrelid, tgname');
    for i := 0 to g.N - 1 do
    begin
      t := Table(g.S(i, 0));
      if t >= 0 then Insert(g.S(i, 1), cat[t].Triggers, Length(cat[t].Triggers));
    end;
  finally
    at.Free;
  end;
end;

{ SQLite keeps checks only in the statement that made the table: each "check (...)" outside quotes, with its name }
procedure ReadChecks(const sql: string; var t: TCatTable);
var
  i, j, n, depth: Integer;
  word, last, name: string;

  function Quoted(p: Integer): Boolean;
  begin
    Result := (sql[p] in ['''', '"', '`', '[']) or (Copy(sql, p, 2) = '--') or (Copy(sql, p, 2) = '/*');
  end;

  procedure Skip(var p: Integer);      { a quoted text or a comment starting at p }
  var
    q: Char;
  begin
    if Copy(sql, p, 2) = '--' then
    begin
      while (p <= n) and (sql[p] <> #10) do Inc(p);
    end
    else if Copy(sql, p, 2) = '/*' then
    begin
      Inc(p, 2);
      while (p <= n) and (Copy(sql, p, 2) <> '*/') do Inc(p);
      Inc(p, 2);
    end
    else
    begin
      q := sql[p];
      if q = '[' then q := ']';
      Inc(p);
      while (p <= n) and (sql[p] <> q) do Inc(p);
      Inc(p);
    end;
  end;

begin
  n := Length(sql);
  i := 1;
  last := '';
  name := '';
  while i <= n do
    if Quoted(i) then Skip(i)
    else if sql[i] in ['A'..'Z', 'a'..'z', '_'] then
    begin
      j := i;
      while (j <= n) and (sql[j] in ['A'..'Z', 'a'..'z', '0'..'9', '_']) do Inc(j);
      word := Copy(sql, i, j - i);
      if SameText(last, 'constraint') then name := word;
      last := word;
      i := j;
      if not SameText(word, 'check') then continue;
      while (i <= n) and (sql[i] <= ' ') do Inc(i);
      if (i > n) or (sql[i] <> '(') then continue;
      j := i;
      depth := 0;
      repeat
        if Quoted(j) then
        begin
          Skip(j);
          continue;
        end;
        if sql[j] = '(' then Inc(depth)
        else if sql[j] = ')' then Dec(depth);
        Inc(j);
      until (depth = 0) or (j > n);
      word := 'check ' + Copy(sql, i, j - i);
      if name <> '' then word := name + ': ' + word;
      Insert(word, t.Checks, Length(t.Checks));
      name := '';
      i := j;
    end
    else
    begin
      if sql[i] = ',' then name := '';
      Inc(i);
    end;
end;

procedure ReadLite(s: TDbSession; g: TGrid; var cat: TCatalog);
var
  h, sub: TGrid;
  i, j, k, c, n: Integer;
  one: TDbValues;
  sql, fkId, from, target, dest, acts, alias: string;
  pk: array of Integer;
  rowidTable: Boolean;

  procedure ForeignKey;
  begin
    if fkId = '' then exit;
    if dest <> '' then dest := ' (' + dest + ')';
    Insert('FOREIGN KEY (' + from + ') REFERENCES ' + target + dest + acts, cat[n].ForeignKeys, Length(cat[n].ForeignKeys));
  end;

begin
  h := TGrid.Create;
  sub := TGrid.Create;
  try
    g.Ask(s, 'select name, type, sql from sqlite_master where type in (''table'', ''view'') and name not like ''sqlite\_%'' escape ''\'' order by name');
    for i := 0 to g.N - 1 do
    begin
      n := Length(cat);
      SetLength(cat, n + 1);
      cat[n].Name := g.S(i, 0);
      cat[n].Current := True;
      cat[n].IsView := g.S(i, 1) = 'view';
      cat[n].Estimate := -1;
      sql := g.S(i, 2);
      if cat[n].IsView then cat[n].ViewText := sql;
      one := nil;
      SetLength(one, 1);
      one[0] := DbText(cat[n].Name);
      try
        h.Ask(s, 'select name, type, "notnull", dflt_value, pk, hidden from pragma_table_xinfo(?1) order by cid', one);
      except
        on EDbError do
        begin
          SetLength(cat, n);                      { a view of a table that is gone }
          continue;
        end;
      end;
      pk := nil;
      for j := 0 to h.N - 1 do
      begin
        if h.S(j, 5) = '1' then continue;         { hidden column of a virtual table }
        c := Length(cat[n].Columns);
        SetLength(cat[n].Columns, c + 1);
        with cat[n].Columns[c] do
        begin
          Name := h.S(j, 0);
          TypeName := h.S(j, 1);
          Kind := KindOfDecl(TypeName);
          NotNull := h.B(j, 2);
          DefaultText := h.S(j, 3);
          Generated := h.S(j, 5) <> '0';
        end;
        k := StrToIntDef(h.S(j, 4), 0);
        if k > 0 then
        begin
          if k > Length(pk) then SetLength(pk, k);
          pk[k - 1] := c + 1;
        end;
      end;
      for k in pk do
        if k > 0 then Insert(k - 1, cat[n].Key, Length(cat[n].Key));
      if cat[n].IsView then continue;

      rowidTable := Pos('WITHOUT ROWID', UpperCase(sql)) = 0;
      if rowidTable then
        for alias in TStringArray.Create('rowid', '_rowid_', 'oid') do
        begin
          k := 0;
          for c := 0 to High(cat[n].Columns) do
            if SameText(cat[n].Columns[c].Name, alias) then k := 1;
          if k = 0 then
          begin
            cat[n].Rowid := alias;
            break;
          end;
        end;
      { INTEGER PRIMARY KEY is the rowid itself, and never NULL }
      if rowidTable and (Length(cat[n].Key) = 1) and SameText(cat[n].Columns[cat[n].Key[0]].TypeName, 'INTEGER') then
      begin
        cat[n].Columns[cat[n].Key[0]].NotNull := True;
        cat[n].Columns[cat[n].Key[0]].AutoNumber := True;
      end;
      ReadChecks(sql, cat[n]);

      h.Ask(s, 'select name, "unique", origin, partial from pragma_index_list(?1) order by seq', one);
      for j := 0 to h.N - 1 do
      begin
        if h.S(j, 2) = 'pk' then continue;
        one[0] := DbText(h.S(j, 0));
        sub.Ask(s, 'select name from pragma_index_info(?1) order by seqno', one);
        from := '';
        for k := 0 to sub.N - 1 do
        begin
          dest := sub.S(k, 0);
          if dest = '' then dest := '(expression)';
          if k > 0 then from := from + ', ';
          from := from + dest;
        end;
        if h.B(j, 1) then target := 'unique ' else target := 'index ';
        target := target + h.S(j, 0) + ': (' + from + ')';
        if h.B(j, 3) then target := target + ' where ...';
        Insert(target, cat[n].IndexText, Length(cat[n].IndexText));
        if (sub.N = 0) or (sub.S(0, 0) = '') then continue;
        Insert(sub.S(0, 0), cat[n].Indexed, Length(cat[n].Indexed));
        if (sub.N = 1) and h.B(j, 1) and not h.B(j, 3) then
          for c := 0 to High(cat[n].Columns) do
            if cat[n].Columns[c].Name = sub.S(0, 0) then cat[n].Columns[c].Unique := True;
      end;

      one[0] := DbText(cat[n].Name);
      h.Ask(s, 'select id, seq, "table", "from", "to", on_delete, on_update from pragma_foreign_key_list(?1) order by id, seq', one);
      fkId := '';
      from := '';
      dest := '';
      target := '';
      for j := 0 to h.N - 1 do
        if h.S(j, 0) <> fkId then
        begin
          ForeignKey;
          fkId := h.S(j, 0);
          target := h.S(j, 2);
          from := h.S(j, 3);
          dest := h.S(j, 4);
          { said as PostgreSQL and MariaDB say it: only what is not the default }
          acts := '';
          if (h.S(j, 5) <> 'RESTRICT') and (h.S(j, 5) <> 'NO ACTION') then acts := ' ON DELETE ' + h.S(j, 5);
          if (h.S(j, 6) <> 'RESTRICT') and (h.S(j, 6) <> 'NO ACTION') then acts := acts + ' ON UPDATE ' + h.S(j, 6);
        end
        else
        begin
          from := from + ', ' + h.S(j, 3);
          dest := dest + ', ' + h.S(j, 4);
        end;
      ForeignKey;

      h.Ask(s, 'select sql from sqlite_master where type = ''trigger'' and tbl_name = ?1 order by name', one);
      for j := 0 to h.N - 1 do Insert(h.S(j, 0), cat[n].Triggers, Length(cat[n].Triggers));
    end;
  finally
    h.Free;
    sub.Free;
  end;
end;

{ a name as MariaDB's own definitions write it }
function Ticked(const name: string): string;
begin
  Result := '`' + StringReplace(name, '`', '``', [rfReplaceAll]) + '`';
end;

{ the tables of the database that was connected to; MariaDB's other databases are not shown }
procedure ReadMy(s: TDbSession; g: TGrid; var cat: TCatalog);
var
  at: TFPHashList;
  i, t, c, j: Integer;
  data, full, extra, from, target, action: string;
  unique: Boolean;

  function Table(const name: string): Integer;
  begin
    Result := PtrInt(at.Find(name)) - 1;
  end;

  function Column(ti: Integer; const name: string): Integer;
  var
    k: Integer;
  begin
    for k := 0 to High(cat[ti].Columns) do
      if SameText(cat[ti].Columns[k].Name, name) then exit(k);
    Result := -1;
  end;

  function KindOf(const data, full: string): TDbKind;
  begin
    case data of
      'tinyint': if Pos('tinyint(1)', full) = 1 then Result := dkBool else Result := dkInteger;
      'smallint', 'mediumint', 'int', 'year': Result := dkInteger;
      { the larger half of unsigned bigint is beyond a signed 64-bit number: kept as digits }
      'bigint': if Pos('unsigned', full) > 0 then Result := dkDecimal else Result := dkInteger;
      'decimal': Result := dkDecimal;
      'float', 'double': Result := dkFloat;
      'bit': if full = 'bit(1)' then Result := dkBool else Result := dkBits;
      'date': Result := dkDate;
      'time': Result := dkTime;
      'datetime': Result := dkTimestamp;
      'timestamp': Result := dkTimestampTz;
      'enum': Result := dkEnum;
      'set': Result := dkSet;
      'char', 'varchar', 'tinytext', 'text', 'mediumtext', 'longtext': Result := dkText;
      'binary', 'varbinary', 'tinyblob', 'blob', 'mediumblob', 'longblob', 'geometry', 'point', 'linestring', 'polygon': Result := dkBinary;
      'uuid': Result := dkUuid;
    else
      Result := dkOther;
    end;
  end;

begin
  at := TFPHashList.Create;
  try
    g.Ask(s, 'select t.table_name, t.table_type, t.table_rows, t.table_comment, v.view_definition from information_schema.tables t ' +
      'left join information_schema.views v on v.table_schema = t.table_schema and v.table_name = t.table_name ' +
      'where t.table_schema = database() order by t.table_name');
    for i := 0 to g.N - 1 do
    begin
      t := Length(cat);
      SetLength(cat, t + 1);
      cat[t].Name := g.S(i, 0);
      cat[t].Current := True;
      cat[t].IsView := g.S(i, 1) = 'VIEW';
      cat[t].Estimate := StrToInt64Def(g.S(i, 2), -1);
      if cat[t].Estimate <= 0 then cat[t].Estimate := -1;
      if not cat[t].IsView then cat[t].Comment := g.S(i, 3);
      cat[t].ViewText := g.S(i, 4);
      at.Add(cat[t].Name, Pointer(PtrInt(t + 1)));
    end;

    g.Ask(s, 'select table_name, column_name, column_type, is_nullable, column_default, column_comment, extra, data_type ' +
      'from information_schema.columns where table_schema = database() order by table_name, ordinal_position');
    for i := 0 to g.N - 1 do
    begin
      t := Table(g.S(i, 0));
      if t < 0 then continue;
      c := Length(cat[t].Columns);
      SetLength(cat[t].Columns, c + 1);
      full := g.S(i, 2);
      data := LowerCase(g.S(i, 7));
      extra := LowerCase(g.S(i, 6));
      with cat[t].Columns[c] do
      begin
        Name := g.S(i, 1);
        TypeName := full;
        Kind := KindOf(data, LowerCase(full));
        { FLOAT prints fewer digits than it holds; ENUM and SET sort by their place in the list; a long text is sorted
          by its start only; a TIMESTAMP names two moments in the hour the clocks go back }
        OffsetOnly := (data = 'float') or (data = 'enum') or (data = 'set') or (data = 'timestamp') or
          (data = 'text') or (data = 'mediumtext') or (data = 'longtext');
        NotNull := g.S(i, 3) = 'NO';
        DefaultText := g.S(i, 4);
        if DefaultText = 'NULL' then DefaultText := '';      { MariaDB says so for a column that has none }
        Comment := g.S(i, 5);
        AutoNumber := Pos('auto_increment', extra) > 0;
        Generated := (Pos('virtual', extra) > 0) or (Pos('stored', extra) > 0) or (Pos('persistent', extra) > 0);
      end;
    end;

    g.Ask(s, 'select table_name, index_name, non_unique, seq_in_index, column_name, sub_part, index_type ' +
      'from information_schema.statistics where table_schema = database() order by table_name, index_name, seq_in_index');
    i := 0;
    while i < g.N do
    begin
      j := i + 1;
      while (j < g.N) and (g.S(j, 0) = g.S(i, 0)) and (g.S(j, 1) = g.S(i, 1)) do Inc(j);
      t := Table(g.S(i, 0));
      if t >= 0 then
      begin
        c := Column(t, g.S(i, 4));
        if g.S(i, 1) = 'PRIMARY' then
          for c := i to j - 1 do
          begin
            if Column(t, g.S(c, 4)) >= 0 then Insert(Column(t, g.S(c, 4)), cat[t].Key, Length(cat[t].Key));
          end
        else if c >= 0 then
        begin
          { a unique index over the start of a long text says nothing about the whole of it }
          unique := (g.S(i, 2) = '0') and (g.S(i, 5) = '');
          if (j - i = 1) and unique then cat[t].Columns[c].Unique := True;
          if g.S(i, 6) <> 'FULLTEXT' then Insert(g.S(i, 4), cat[t].Indexed, Length(cat[t].Indexed));
          from := g.S(i, 4);
          for c := i + 1 to j - 1 do from := from + ', ' + g.S(c, 4);
          if g.S(i, 2) = '0' then target := 'unique ' else target := 'index ';
          Insert(target + g.S(i, 1) + ': (' + from + ')', cat[t].IndexText, Length(cat[t].IndexText));
        end;
      end;
      i := j;
    end;

    { each foreign key as one sentence, as SQLite's are made }
    g.Ask(s, 'select k.table_name, k.constraint_name, k.column_name, k.referenced_table_schema, k.referenced_table_name, ' +
      'k.referenced_column_name, r.delete_rule, r.update_rule, database() from information_schema.key_column_usage k ' +
      'join information_schema.referential_constraints r on r.constraint_schema = k.constraint_schema ' +
      'and r.table_name = k.table_name and r.constraint_name = k.constraint_name ' +
      'where k.table_schema = database() and k.referenced_table_name is not null ' +
      'order by k.table_name, k.constraint_name, k.ordinal_position');
    i := 0;
    while i < g.N do
    begin
      from := Ticked(g.S(i, 2));
      target := Ticked(g.S(i, 5));
      j := i + 1;
      while (j < g.N) and (g.S(j, 0) = g.S(i, 0)) and (g.S(j, 1) = g.S(i, 1)) do
      begin
        from := from + ', ' + Ticked(g.S(j, 2));
        target := target + ', ' + Ticked(g.S(j, 5));
        Inc(j);
      end;
      t := Table(g.S(i, 0));
      if t >= 0 then
      begin
        action := '';
        if (g.S(i, 6) <> 'RESTRICT') and (g.S(i, 6) <> 'NO ACTION') then action := ' ON DELETE ' + g.S(i, 6);
        if (g.S(i, 7) <> 'RESTRICT') and (g.S(i, 7) <> 'NO ACTION') then action := action + ' ON UPDATE ' + g.S(i, 7);
        data := Ticked(g.S(i, 4));
        if g.S(i, 3) <> g.S(i, 8) then data := Ticked(g.S(i, 3)) + '.' + data;
        Insert('FOREIGN KEY (' + from + ') REFERENCES ' + data + ' (' + target + ')' + action,
          cat[t].ForeignKeys, Length(cat[t].ForeignKeys));
      end;
      i := j;
    end;

    g.Ask(s, 'select table_name, constraint_name, check_clause from information_schema.check_constraints ' +
      'where constraint_schema = database() order by table_name, constraint_name');
    for i := 0 to g.N - 1 do
    begin
      t := Table(g.S(i, 0));
      if t >= 0 then Insert(g.S(i, 1) + ': check (' + g.S(i, 2) + ')', cat[t].Checks, Length(cat[t].Checks));
    end;

    g.Ask(s, 'select event_object_table, trigger_name, action_timing, event_manipulation, action_statement ' +
      'from information_schema.triggers where trigger_schema = database() order by event_object_table, trigger_name');
    for i := 0 to g.N - 1 do
    begin
      t := Table(g.S(i, 0));
      if t >= 0 then Insert('trigger ' + g.S(i, 1) + ' ' + LowerCase(g.S(i, 2) + ' ' + g.S(i, 3)) + ': ' + g.S(i, 4),
        cat[t].Triggers, Length(cat[t].Triggers));
    end;
  finally
    at.Free;
  end;
end;

function ReadCatalog(s: TDbSession): TCatalog;
var
  g: TGrid;
begin
  Result := nil;
  g := TGrid.Create;
  try
    if s is TPgSession then ReadPg(s, g, Result)
    else if s is TMySession then ReadMy(s, g, Result)
    else ReadLite(s, g, Result);
  finally
    g.Free;
  end;
end;

end.

{ mkdb SQL text: one statement, parameters, names }
program sqltext_test;
{$mode objfpc}{$H+}

uses
  Classes, SysUtils, uSqlText;

var
  Checks, Passed: Integer;
  native, err: string;
  names: TStringList;

procedure Check(ok: Boolean; const what: string);
begin
  Inc(Checks);
  if ok then Inc(Passed) else WriteLn('FAILED: ', what);
end;

begin
  names := TStringList.Create;
  Check(PrepareSql('select * from t where a = :x and b = :y or c = :x;', sdPostgres, native, names, err), 'prepare');
  Check((Pos('$1', native) > 0) and (Pos('$2', native) > 0) and (names.Count = 2), 'numbered ' + native);
  Check(PrepareSql('select '':no'', "a:b", x::date, -- :no'#10' /* :no /* ; */ */ $t$ ; :no $t$, E''a\'' :no'', :yes', sdPostgres, native, names, err)
    and (names.Count = 1), 'quotes ' + err);
  Check(not PrepareSql('select 1; drop table t', sdPostgres, native, names, err), 'two statements');
  Check(not PrepareSql('commit; delete from t', sdSqlite, native, names, err), 'two statements sqlite');
  Check(PrepareSql('select 1; -- done', sdSqlite, native, names, err), 'comment after ;');
  Check(not PrepareSql('  -- nothing', sdSqlite, native, names, err), 'empty');
  Check(not PrepareSql('select $1', sdPostgres, native, names, err), 'native parameter refused');
  Check(not PrepareSql('select ''open', sdSqlite, native, names, err), 'open quote');
  Check(SqlName(sdPostgres, 'orders') = 'orders', 'plain');
  Check(SqlName(sdPostgres, 'Orders') = '"Orders"', 'capitals in postgres');
  Check(SqlName(sdSqlite, 'Orders') = 'Orders', 'capitals in sqlite');
  Check(SqlName(sdPostgres, 'select') = '"select"', 'a reserved word');
  Check(SqlName(sdPostgres, 'a"b') = '"a""b"', 'a quote');
  Check(SqlName(sdMysql, 'a`b') = '`a``b`', 'a backquote');
  Check((SqlName(sdMysql, 'lines') = '`lines`') and (SqlName(sdPostgres, 'lines') = 'lines'), 'a word MariaDB keeps for itself');
  Check(SqlName(sdSqlite, 'x; drop table y') = '"x; drop table y"', 'hostile');
  Check(TableRef(sdPostgres, 'public', 't', True) = 't', 'current schema');
  Check(TableRef(sdPostgres, 'Sales', 't', False) = '"Sales".t', 'another schema');
  names.Free;
  WriteLn('sqltext: ', Passed, '/', Checks, ' checks passed');
  if Passed <> Checks then Halt(1);
end.

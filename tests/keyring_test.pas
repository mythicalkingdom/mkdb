program keyring_test;
{ Windows only: keeps, reads and forgets a password under a name nothing else uses.  Elsewhere it does nothing,
  so that a test run never touches the person's own keyring. }
{$mode objfpc}{$H+}
uses
  SysUtils, uKeyring;

var
  Total: Integer = 0;
  Good: Integer = 0;

procedure Check(const name: string; ok: Boolean);
begin
  Inc(Total);
  if ok then Inc(Good) else WriteLn('FAIL: ', name);
end;

var
  account, why, secret: string;
begin
  {$IFNDEF WINDOWS}
  WriteLn('keyring: skipped (only on Windows)');
  {$ELSE}
  KeyringSchema := 'org.mythicalkingdom.mk.Test';
  account := 'test@nowhere.invalid:1/' + IntToStr(GetProcessID);
  secret := 'p'#$C3#$A4'ss word;=';
  Check('there is one', KeyringAvailable);
  Check('nothing at first', KeyringLookup(account) = '');
  Check('kept', KeyringStore(account, 'MK test', secret, why) and (why = ''));
  Check('read back, byte for byte', KeyringLookup(account) = secret);
  Check('not under another program''s name', KeyringLookupAs('org.mythicalkingdom.mk.Other', account) = '');
  Check('replaced', KeyringStore(account, 'MK test', 'second', why) and (KeyringLookup(account) = 'second'));
  Check('too long is said', not KeyringStore(account, 'MK test', StringOfChar('x', 3000), why) and (why <> ''));
  KeyringForget(account);
  Check('forgotten', KeyringLookup(account) = '');
  WriteLn('keyring: ', Good, '/', Total, ' checks passed');
  if Good <> Total then Halt(1);
  {$ENDIF}
end.

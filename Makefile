FPC ?= fpc
FLAGS = -v0 -l- -gl -FEbuild -FUbuild -Fusrc

.PHONY: test clean

# the server tests run on throwaway servers (tools/testdb.sh); without the programs they are skipped and say so
test:
	@mkdir -p build
	@$(FPC) $(FLAGS) tests/sqltext_test.pas >/dev/null && build/sqltext_test
	@$(FPC) $(FLAGS) tests/connlist_test.pas >/dev/null && build/connlist_test
	@$(FPC) $(FLAGS) tests/keyring_test.pas >/dev/null && build/keyring_test
	@$(FPC) $(FLAGS) tests/session_test.pas >/dev/null && tools/testdb.sh run build/session_test
	@tests/deadline.sh build/session_test
	@$(FPC) $(FLAGS) tests/catalog_test.pas >/dev/null && tools/testdb.sh run build/catalog_test

clean:
	rm -rf build

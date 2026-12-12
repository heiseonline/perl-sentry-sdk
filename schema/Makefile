# Regenerates the vendored schemas at the versions of versions.json and
# the table of xt/conformance/lib/Local/PayloadFields.pm from them; see
# .github/CONTRIBUTING.md. typescript needs Docker, conventions and relay git.
.PHONY: all typescript conventions relay perl

all: typescript conventions relay perl

typescript:
	./generate-typescript

conventions:
	perl generate-conventions.pl

relay:
	perl check-relay.pl

perl:
	perl generate-perl.pl

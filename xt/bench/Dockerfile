# Valgrind and what the bench cases load, from Debian's packages: the same
# environment for the CI job and for a local run on a machine without
# Valgrind (macOS). See README.md, "Counting instructions".
FROM debian:trixie

RUN apt-get update \
  && apt-get install -y --no-install-recommends \
    valgrind git ca-certificates perl \
    libmojolicious-perl libplack-perl libcgi-pm-perl \
    libcgi-application-perl libdbd-sqlite3-perl libpadwalker-perl \
    libio-socket-ssl-perl libnet-ssleay-perl libcpanel-json-xs-perl \
    libtemplate-perl \
  && rm -rf /var/lib/apt/lists/*

# Mounted from the host, whose owner differs
RUN git config --system --add safe.directory '*'
WORKDIR /src
ENTRYPOINT ["perl", "xt/bench/instructions.pl"]
